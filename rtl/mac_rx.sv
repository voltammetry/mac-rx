// ===========================================================================
// mac_rx.sv -- Ethernet MAC receiver (receive side), W bytes per clock.
//
// One parameterized design covers every version in the proposal:
//
//   V1 : W=1,  DPIPE=0   one byte per cycle, whole CRC update in one cycle
//   V2 : W=8,  DPIPE=0   8 bytes per cycle, CRC not split
//   V3 : W=8,  DPIPE=1   8 bytes per cycle, data half of CRC computed a cycle
//                        early and registered (only the loop half is in the loop)
//   V4 : W=16, DPIPE=2   16 bytes per cycle, data half spread over two cycles
//
// Input  (from the PHY, GMII/XGMII-like): every clock, W bytes on rx_data
//        (byte 0 = bits [7:0] = first on the wire) and one valid bit per
//        byte on rx_dv. A frame is: optional 0x55 preamble bytes, one 0xD5
//        (SFD), then the frame bytes, then rx_dv goes low.
// Output (to the rest of the NIC): frames with byte 0 always in lane 0,
//        m_keep marks valid bytes (all ones except maybe the last word),
//        m_first / m_last mark the first and last word of each frame, and on
//        the last word m_bad says whether the frame should be thrown away
//        (m_crc_err / m_runt / m_long say why). The 4 FCS bytes are kept.
//
// Assumption: between the last byte of one frame and the 0xD5 of the next
//        there are at least W idle (rx_dv=0) bytes. Normal Ethernet has at
//        least 12 bytes of gap plus the preamble, so W <= 16 is always fine.
//
// Pipeline (every arrow is a register):
//   r0 -> [S1 find SFD] -> s1 -> s2 -> [ALIGN] -> a -> [CRC data half,
//   DPIPE regs] -> [CRC loop] -> t[0] -> [tail stages] -> t[NT] -> v
//   a -> delay line (D regs) -> out      (data waits here for the verdict)
//
// This file is a line-by-line translation of model/mac_model.py (RxModel).
// ===========================================================================
module mac_rx
  import crc32_pkg::*;
#(
  parameter int W      = 8,     // bytes per clock: 1, 2, 4, 8 or 16
  parameter int DPIPE  = 1,     // 0: CRC unsplit, 1: split, 2: data half over 2 cycles
  parameter int NPARTS = 4,     // for DPIPE=2: how many pieces the data half is cut into
  parameter int MINLEN = 64,    // shorter frames are runts (length includes FCS)
  parameter int MAXLEN = 1518   // longer frames are too long
)(
  input  logic             clk,
  input  logic             rst,        // synchronous, active high

  input  logic [W-1:0]     rx_dv,
  input  logic [8*W-1:0]   rx_data,

  output logic             m_valid,
  output logic [8*W-1:0]   m_data,
  output logic [W-1:0]     m_keep,
  output logic             m_first,
  output logic             m_last,
  output logic             m_bad,
  output logic             m_crc_err,
  output logic             m_runt,
  output logic             m_long
);

  // ---------------------------------------------------------------- sizes
  localparam int OW  = (W > 1) ? $clog2(W) : 1;   // bits for a lane number
  localparam int NW  = $clog2(W + 1);             // bits for a byte count 0..W
  localparam int NT  = $clog2(W) + 1;             // tail stages: W, W/2, ..., 1
  localparam int D   = DPIPE + NT + 2;            // delay-line depth
  localparam int NP  = (NPARTS < W) ? NPARTS : W; // data-half pieces (DPIPE=2)
  localparam int BPP = W / NP;                    // bytes per piece
  localparam int MB  = CRC_MAXBYTES;              // width of crc_b() input, bytes

  // synthesis translate_off
  initial begin
    assert (W == 1 || W == 2 || W == 4 || W == 8 || W == 16)
      else $fatal(1, "mac_rx: W must be 1, 2, 4, 8 or 16");
    assert (DPIPE >= 0 && DPIPE <= 2) else $fatal(1, "mac_rx: DPIPE must be 0..2");
  end
  // synthesis translate_on

  typedef enum logic [1:0] {S_IDLE = 2'd0, S_PRE = 2'd1, S_FRAME = 2'd2, S_DROP = 2'd3} st_t;

  // One word of an aligned frame, as it moves down the pipeline
  typedef struct packed {
    logic             valid;
    logic             first;
    logic             last;
    logic [W-1:0]     keep;
    logic [8*W-1:0]   data;
  } word_t;

  // One frame's last word moving through the tail stages
  typedef struct packed {
    logic             valid;
    logic [31:0]      crc;
    logic [8*W-1:0]   data;
    logic [NW-1:0]    n;      // number of valid bytes in the last word, 1..W
    logic [15:0]      len;    // whole frame length in bytes (saturates)
  } tail_t;

  // put a W-byte word in the low bytes of the wide crc_b() input
  function automatic logic [8*MB-1:0] zext(input logic [8*W-1:0] x);
    zext = '0;
    zext[8*W-1:0] = x;
  endfunction

  // keep only bytes [j*BPP, (j+1)*BPP) of a word, zero everything else
  function automatic logic [8*MB-1:0] piece(input logic [8*W-1:0] x, input int j);
    piece = '0;
    piece[8*BPP*j +: 8*BPP] = x[8*BPP*j +: 8*BPP];
  endfunction

  // one tail stage: if bit k of n is set, fold the next k bytes into the CRC
  function automatic tail_t tail_step(input tail_t t, input int k);
    tail_t           r;
    logic [8*MB-1:0] blk;
    r   = t;
    blk = '0;
    for (int b = 0; b < W; b++) if (b < k) blk[8*b +: 8] = t.data[8*b +: 8];
    if ((t.n & NW'(k)) != '0) begin
      r.crc  = crc_a(t.crc, k) ^ crc_b(blk, k);
      r.data = t.data >> (8*k);
    end
    return r;
  endfunction

  // ======================================================== r0: input register
  logic [W-1:0]   r0_dv;
  logic [8*W-1:0] r0_data;

  always_ff @(posedge clk) begin
    if (rst) r0_dv <= '0;
    else     r0_dv <= rx_dv;
    r0_data <= rx_data;
  end

  // ======================================== S1: preamble / SFD state machine
  // Walks the W lanes in order, exactly like a byte-at-a-time receiver would.
  // fm[i] = 1 if lane i is a frame byte. If an SFD is seen in this word,
  // sfd=1 and off = the lane where the frame's first byte sits (mod W).
  st_t            st_q, st_v;
  logic [W-1:0]   fm_v;
  logic           sfd_v;
  logic [OW-1:0]  off_v;

  always_comb begin
    st_v  = st_q;
    fm_v  = '0;
    sfd_v = 1'b0;
    off_v = '0;
    for (int i = 0; i < W; i++) begin
      if (!r0_dv[i])            st_v = S_IDLE;
      else if (st_v == S_FRAME) fm_v[i] = 1'b1;
      else if (st_v != S_DROP) begin
        if (r0_data[8*i +: 8] == 8'h55)      st_v = S_PRE;
        else if (r0_data[8*i +: 8] == 8'hD5) begin
          st_v  = S_FRAME;
          sfd_v = 1'b1;
          off_v = OW'((i + 1) % W);
        end
        else                                 st_v = S_DROP;
      end
    end
  end

  logic [8*W-1:0] s1_data, s2_data;
  logic [W-1:0]   s1_fm,   s2_fm;
  logic           s1_sfd,  s2_sfd;
  logic [OW-1:0]  s1_off,  s2_off;

  always_ff @(posedge clk) begin
    if (rst) begin
      st_q   <= S_IDLE;
      s1_fm  <= '0;  s1_sfd <= 1'b0;  s1_off <= '0;
      s2_fm  <= '0;  s2_sfd <= 1'b0;  s2_off <= '0;
    end else begin
      st_q   <= st_v;
      s1_fm  <= fm_v;   s1_sfd <= sfd_v;   s1_off <= off_v;
      s2_fm  <= s1_fm;  s2_sfd <= s1_sfd;  s2_off <= s1_off;
    end
    s1_data <= r0_data;
    s2_data <= s1_data;
  end

  // ================================================ ALIGN: shift frame to lane 0
  // Looks at two words at once: prev = s2 (older), cur = s1 (newer). The
  // aligned word is the W bytes starting at lane o of prev. The offset only
  // changes once the word holding the SFD has moved into prev, so the last
  // word of the previous frame is still shifted by the old offset.
  logic [OW-1:0]    o_q, o_eff;
  logic             mid_q, mid_n;
  logic [16*W-1:0]  comb_d;
  logic [2*W-1:0]   comb_f;
  word_t            a_n, a_q;
  logic             emit, nxt;

  always_comb begin
    o_eff  = s2_sfd ? s2_off : o_q;
    comb_d = {s1_data, s2_data};
    comb_f = {s1_fm,   s2_fm};
    a_n.data  = comb_d[8*o_eff +: 8*W];
    a_n.keep  = comb_f[o_eff +: W];
    emit      = a_n.keep[0];
    nxt       = s1_fm[o_eff];            // does the frame go on past this word?
    a_n.valid = emit;
    a_n.last  = emit & ~nxt;
    a_n.first = emit & ~mid_q;
    mid_n     = emit ? ~a_n.last : mid_q;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      o_q   <= '0;
      mid_q <= 1'b0;
      a_q   <= '0;
    end else begin
      o_q   <= o_eff;
      mid_q <= mid_n;
      a_q   <= a_n;
    end
  end

  // ============================ CRC, data half: B_W * data (DPIPE regs deep)
  // L / L_dterm = the word and its data term as seen by the CRC loop.
  word_t       L;
  logic [31:0] L_dterm;

  generate
    if (DPIPE == 0) begin : g_dp0
      // V1/V2: data half is computed in the same cycle as the loop
      assign L       = a_q;
      assign L_dterm = crc_b(zext(a_q.data), W);

    end else if (DPIPE == 1) begin : g_dp1
      // V3: data half computed one cycle early and registered
      word_t       p1_q;
      logic [31:0] p1_dterm;
      always_ff @(posedge clk) begin
        if (rst) p1_q <= '0;
        else     p1_q <= a_q;
        p1_dterm <= crc_b(zext(a_q.data), W);
      end
      assign L       = p1_q;
      assign L_dterm = p1_dterm;

    end else begin : g_dp2
      // V4: data half split into NP pieces (cycle 1), pieces XORed (cycle 2)
      word_t       p1_q, p2_q;
      logic [31:0] p1_part [NP];
      logic [31:0] p2_dterm, p2_dterm_n;
      always_ff @(posedge clk)
        for (int j = 0; j < NP; j++) p1_part[j] <= crc_b(piece(a_q.data, j), W);
      always_comb begin
        p2_dterm_n = '0;
        for (int j = 0; j < NP; j++) p2_dterm_n = p2_dterm_n ^ p1_part[j];
      end
      always_ff @(posedge clk) begin
        if (rst) begin
          p1_q <= '0;
          p2_q <= '0;
        end else begin
          p1_q <= a_q;
          p2_q <= p1_q;
        end
        p2_dterm <= p2_dterm_n;
      end
      assign L       = p2_q;
      assign L_dterm = p2_dterm;
    end
  endgenerate

  // ===================================================== CRC, loop half
  // crc_q holds the CRC of every full word of the current frame so far.
  // This is the only feedback loop in the design:
  //     crc_q <= (first ? A_W*INIT : A_W*crc_q) ^ L_dterm
  logic [31:0]   crc_q;
  logic [15:0]   cnt_q, tot;
  logic [NW-1:0] n;
  logic [16:0]   sum;

  always_comb begin
    n = '0;
    for (int i = 0; i < W; i++) if (L.keep[i]) n = NW'(i + 1);
    sum = (L.first ? 17'd0 : {1'b0, cnt_q}) + 17'(n);
    tot = sum[16] ? 16'hFFFF : sum[15:0];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      crc_q <= '0;
      cnt_q <= '0;
    end else begin
      if (L.valid && !L.last)
        crc_q <= (L.first ? crc_k(W) : crc_a(crc_q, W)) ^ L_dterm;
      if (L.valid)
        cnt_q <= tot;
    end
  end

  // ===================================================== tail: the last word
  // The last word has n = 1..W valid bytes. Write n in binary and add them
  // one power of two at a time: stage s handles a block of W>>s bytes if that
  // bit of n is set. This happens once per frame, outside the loop.
  tail_t t_q [NT+1];

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int s = 0; s <= NT; s++) t_q[s] <= '0;
    end else begin
      t_q[0].valid <= L.valid & L.last;
      t_q[0].crc   <= L.first ? CRC_INIT : crc_q;
      t_q[0].data  <= L.data;
      t_q[0].n     <= n;
      t_q[0].len   <= tot;
      for (int s = 0; s < NT; s++) t_q[s+1] <= tail_step(t_q[s], W >> s);
    end
  end

  // ===================================================== verdict
  logic v_valid, v_crc_err, v_runt, v_long;

  always_ff @(posedge clk) begin
    if (rst) begin
      v_valid <= 1'b0; v_crc_err <= 1'b0; v_runt <= 1'b0; v_long <= 1'b0;
    end else begin
      v_valid   <= t_q[NT].valid;
      v_crc_err <= (t_q[NT].crc != CRC_RESIDUE);
      v_runt    <= (t_q[NT].len < 16'(MINLEN));
      v_long    <= (t_q[NT].len > 16'(MAXLEN));
    end
  end

  // ============================================ delay line + output register
  // The data waits D cycles so its last word comes out together with the
  // verdict. No frame buffer is needed.
  word_t dl_q [D];
  word_t y;
  logic  y_end;

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < D; i++) dl_q[i] <= '0;
    end else begin
      dl_q[0] <= a_q;
      for (int i = 1; i < D; i++) dl_q[i] <= dl_q[i-1];
    end
  end

  assign y     = dl_q[D-1];
  assign y_end = y.valid & y.last;

  // synthesis translate_off
  always @(posedge clk) if (!rst && y_end && !v_valid)
    $error("mac_rx: verdict is not lined up with the last word");
  // synthesis translate_on

  always_ff @(posedge clk) begin
    if (rst) begin
      m_valid <= 1'b0; m_first <= 1'b0; m_last <= 1'b0;
      m_bad <= 1'b0; m_crc_err <= 1'b0; m_runt <= 1'b0; m_long <= 1'b0;
    end else begin
      m_valid   <= y.valid;
      m_first   <= y.first;
      m_last    <= y.last;
      m_crc_err <= y_end & v_crc_err;
      m_runt    <= y_end & v_runt;
      m_long    <= y_end & v_long;
      m_bad     <= y_end & (v_crc_err | v_runt | v_long);
    end
    m_data <= y.data;
    m_keep <= y.keep;
  end

endmodule
