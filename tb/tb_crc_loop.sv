// ===========================================================================
// tb_crc_loop.sv -- Self-checking testbench for crc_loop_bench.
//
// Sends random multi-word "frames" through the parallel CRC and compares the
// result with a plain bit-at-a-time CRC written right here. Prints PASS/FAIL.
// Parameters (xelab -generic_top): W, DPIPE, NPARTS
// ===========================================================================
`timescale 1ns/1ps

module tb_crc_loop;
  parameter int W      = 8;
  parameter int DPIPE  = 1;
  parameter int NPARTS = 4;

  localparam int LAT = DPIPE + 2;  // input reg + DPIPE regs + crc register

  logic clk = 1'b0, rst = 1'b1;
  always #2 clk = ~clk;

  logic           in_valid = 1'b0, in_first = 1'b0;
  logic [8*W-1:0] in_data  = '0;
  logic [31:0]    crc_out;

  crc_loop_bench #(.W(W), .DPIPE(DPIPE), .NPARTS(NPARTS)) dut (
    .clk, .rst, .in_valid, .in_first, .in_data, .crc_out
  );

  function automatic logic [31:0] serial(input logic [31:0] c, input logic [8*W-1:0] d);
    for (int i = 0; i < W; i++) begin
      c = c ^ {24'h0, d[8*i +: 8]};
      for (int b = 0; b < 8; b++) c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
    end
    return c;
  endfunction

  function automatic logic [8*W-1:0] rand_word();
    logic [8*W-1:0] x;
    for (int i = 0; i < W; i++) x[8*i +: 8] = 8'($urandom);
    return x;
  endfunction

  int errors = 0;
  logic [31:0]    expect_crc;
  logic [8*W-1:0] d;

  initial begin
    repeat (4) @(posedge clk);
    rst <= 1'b0;
    for (int f = 0; f < 300; f++) begin
      int nw;
      nw = 1 + ($urandom % 24);
      expect_crc = 32'hFFFFFFFF;
      for (int k = 0; k < nw; k++) begin
        d = rand_word();
        expect_crc = serial(expect_crc, d);
        @(posedge clk);
        in_valid <= 1'b1;
        in_first <= (k == 0);
        in_data  <= d;
      end
      @(posedge clk);
      in_valid <= 1'b0;
      in_first <= 1'b0;
      repeat (LAT + 1) @(posedge clk);
      if (crc_out !== expect_crc) begin
        errors++;
        if (errors < 5) $display("MISMATCH frame %0d: got %h expected %h", f, crc_out, expect_crc);
      end
    end
    if (errors == 0) $display("TB_CRC PASS W=%0d DPIPE=%0d", W, DPIPE);
    else             $display("TB_CRC FAIL W=%0d DPIPE=%0d errors=%0d", W, DPIPE, errors);
    $finish;
  end
endmodule
