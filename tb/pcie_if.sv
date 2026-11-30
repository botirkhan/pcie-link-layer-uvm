// pcie_if.sv - every DUT port, plus a free-running cycle counter used to
// time-stamp observations.
`timescale 1ns/1ps
interface pcie_if (input logic clk, input logic rst_n);
  // TL TX
  logic         tl_tx_valid = 1'b0;
  logic         tl_tx_ready;
  logic [31:0]  tl_tx_hdr   = '0;
  logic [127:0] tl_tx_data  = '0;
  // link TX (DUT -> partner)
  logic         lt_valid;
  logic         lt_ready    = 1'b0;
  logic [11:0]  lt_seq;
  logic [31:0]  lt_hdr;
  logic [127:0] lt_data;
  logic [31:0]  lt_lcrc;
  // DLLP in (partner -> DUT)
  logic         di_valid    = 1'b0;
  logic [1:0]   di_type     = '0;
  logic [11:0]  di_seq      = '0;
  logic [7:0]   di_hdr_fc   = '0;
  logic [11:0]  di_data_fc  = '0;
  // link RX (TB transmitter -> DUT)
  logic         lr_valid    = 1'b0;
  logic [11:0]  lr_seq      = '0;
  logic [31:0]  lr_hdr      = '0;
  logic [127:0] lr_data     = '0;
  logic [31:0]  lr_lcrc     = '0;
  // DLLP out (DUT -> TB transmitter)
  logic         do_valid;
  logic [1:0]   do_type;
  logic [11:0]  do_seq;
  // TL RX
  logic         tl_rx_valid;
  logic [31:0]  tl_rx_hdr;
  logic [127:0] tl_rx_data;
  // status
  logic         fc_init_done;
  logic         stat_replay_start;
  logic         stat_replay_timeout;
  logic         stat_replay_rollover;
  logic         stat_dllp_err;
  logic         stat_rx_bad_lcrc;

  int unsigned  cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;
endinterface
