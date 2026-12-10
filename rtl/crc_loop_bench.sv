// ===========================================================================
// crc_loop_bench.sv -- Just the CRC loop, for measuring how its speed changes
// with width. Goes up to W = 64 bytes (512 bits) per clock, which is wider
// than the full receiver supports, so the CRC effect can be seen on its own.
//
// Each clock with in_valid=1 adds one full W-byte word to the CRC. in_first
// restarts the CRC for a new frame. crc_out is the CRC register (no final
// inversion). DPIPE has the same meaning as in mac_rx.sv:
//   0 = data half and loop half in the same cycle (unsplit)
//   1 = data half registered one cycle early (split)
//   2 = data half cut into NPARTS pieces, pieces XORed one cycle later
// ===========================================================================
module crc_loop_bench
  import crc32_pkg::*;
#(
  parameter int W      = 8,     // 1, 2, 4, 8, 16, 32 or 64 bytes per clock
  parameter int DPIPE  = 1,
  parameter int NPARTS = 4
)(
  input  logic           clk,
  input  logic           rst,
  input  logic           in_valid,
  input  logic           in_first,
  input  logic [8*W-1:0] in_data,
  output logic [31:0]    crc_out
);
  localparam int MB  = CRC_MAXBYTES;
  localparam int NP  = (NPARTS < W) ? NPARTS : W;
  localparam int BPP = W / NP;

  function automatic logic [8*MB-1:0] zext(input logic [8*W-1:0] x);
    zext = '0;
    zext[8*W-1:0] = x;
  endfunction

  function automatic logic [8*MB-1:0] piece(input logic [8*W-1:0] x, input int j);
    piece = '0;
    piece[8*BPP*j +: 8*BPP] = x[8*BPP*j +: 8*BPP];
  endfunction

  // input register so every timing path starts at a flip-flop
  logic           r_valid, r_first;
  logic [8*W-1:0] r_data;
  always_ff @(posedge clk) begin
    if (rst) begin r_valid <= 1'b0; r_first <= 1'b0; end
    else     begin r_valid <= in_valid; r_first <= in_first; end
    r_data <= in_data;
  end

  logic        L_valid, L_first;
  logic [31:0] L_dterm;

  generate
    if (DPIPE == 0) begin : g_dp0
      assign L_valid = r_valid;
      assign L_first = r_first;
      assign L_dterm = crc_b(zext(r_data), W);
    end else if (DPIPE == 1) begin : g_dp1
      logic        p1_valid, p1_first;
      logic [31:0] p1_dterm;
      always_ff @(posedge clk) begin
        if (rst) begin p1_valid <= 1'b0; p1_first <= 1'b0; end
        else     begin p1_valid <= r_valid; p1_first <= r_first; end
        p1_dterm <= crc_b(zext(r_data), W);
      end
      assign L_valid = p1_valid;
      assign L_first = p1_first;
      assign L_dterm = p1_dterm;
    end else begin : g_dp2
      logic        p1_valid, p1_first, p2_valid, p2_first;
      logic [31:0] p1_part [NP];
      logic [31:0] p2_dterm, p2_dterm_n;
      always_ff @(posedge clk)
        for (int j = 0; j < NP; j++) p1_part[j] <= crc_b(piece(r_data, j), W);
      always_comb begin
        p2_dterm_n = '0;
        for (int j = 0; j < NP; j++) p2_dterm_n = p2_dterm_n ^ p1_part[j];
      end
      always_ff @(posedge clk) begin
        if (rst) begin
          p1_valid <= 1'b0; p1_first <= 1'b0; p2_valid <= 1'b0; p2_first <= 1'b0;
        end else begin
          p1_valid <= r_valid;  p1_first <= r_first;
          p2_valid <= p1_valid; p2_first <= p1_first;
        end
        p2_dterm <= p2_dterm_n;
      end
      assign L_valid = p2_valid;
      assign L_first = p2_first;
      assign L_dterm = p2_dterm;
    end
  endgenerate

  // the loop
  logic [31:0] crc_q;
  always_ff @(posedge clk) begin
    if (rst) crc_q <= CRC_INIT;
    else if (L_valid) crc_q <= (L_first ? crc_k(W) : crc_a(crc_q, W)) ^ L_dterm;
  end
  assign crc_out = crc_q;

endmodule
