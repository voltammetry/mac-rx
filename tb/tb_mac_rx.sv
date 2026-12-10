// ===========================================================================
// tb_mac_rx.sv -- Testbench for mac_rx.
//
// Reads the input words from a text file made by model/gen_vectors.py
// (one line per clock: "<rx_dv hex> <rx_data hex>"), drives them into the
// receiver one per clock, and writes every output word to another text file.
// model/check_sim.py then rebuilds the frames from that file and compares
// them bit for bit with what the reference model says should come out.
//
// Plusargs:  +STIM=<input file>   +OUT=<output file>
// Parameters (set with xelab -generic_top): W, DPIPE
// ===========================================================================
`timescale 1ns/1ps

module tb_mac_rx;
  parameter int W     = 8;
  parameter int DPIPE = 1;

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #2 clk = ~clk;          // 250 MHz in simulation (the number does not matter)

  logic [W-1:0]   rx_dv   = '0;
  logic [8*W-1:0] rx_data = '0;
  logic           m_valid, m_first, m_last, m_bad, m_crc_err, m_runt, m_long;
  logic [8*W-1:0] m_data;
  logic [W-1:0]   m_keep;

  mac_rx #(.W(W), .DPIPE(DPIPE)) dut (
    .clk, .rst, .rx_dv, .rx_data,
    .m_valid, .m_data, .m_keep, .m_first, .m_last,
    .m_bad, .m_crc_err, .m_runt, .m_long
  );

  string          stim_file, out_file;
  int             fin, fout, rc;
  int             n_in = 0, n_out = 0, n_frames = 0, n_bad = 0;
  logic [W-1:0]   dv_v;
  logic [8*W-1:0] d_v;

  initial begin
    if (!$value$plusargs("STIM=%s", stim_file)) stim_file = "stim.txt";
    if (!$value$plusargs("OUT=%s",  out_file))  out_file  = "out.txt";
    fin = $fopen(stim_file, "r");
    if (fin == 0) $fatal(1, "cannot open %s", stim_file);
    fout = $fopen(out_file, "w");
    if (fout == 0) $fatal(1, "cannot open %s", out_file);

    repeat (5) @(posedge clk);
    rst <= 1'b0;
    repeat (2) @(posedge clk);

    forever begin
      rc = $fscanf(fin, "%h %h\n", dv_v, d_v);
      if (rc != 2) break;
      @(posedge clk);
      rx_dv   <= dv_v;
      rx_data <= d_v;
      n_in++;
    end
    @(posedge clk);
    rx_dv <= '0;
    repeat (200) @(posedge clk);

    $fclose(fin);
    $fclose(fout);
    $display("TB_DONE W=%0d DPIPE=%0d words_in=%0d words_out=%0d frames=%0d bad=%0d",
             W, DPIPE, n_in, n_out, n_frames, n_bad);
    $finish;
  end

  // record every output word: first last keep data bad crc_err runt long
  always @(posedge clk) begin
    if (!rst && m_valid) begin
      $fwrite(fout, "%0d %0d %h %h %0d %0d %0d %0d\n",
              m_first, m_last, m_keep, m_data, m_bad, m_crc_err, m_runt, m_long);
      n_out++;
      if (m_last) begin
        n_frames++;
        if (m_bad) n_bad++;
      end
    end
  end

endmodule
