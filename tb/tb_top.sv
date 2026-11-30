// tb_top.sv - UVM top: clock, reset, DUT, SVA bind.
`timescale 1ns/1ps
module tb_top;
  import uvm_pkg::*;
  import pcie_pkg::*;
  `include "uvm_macros.svh"

  logic clk   = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;   // 100 MHz

  pcie_if bus (.clk(clk), .rst_n(rst_n));

  pcie_dll #(.RB_DEPTH(8), .REPLAY_TIMEOUT(128), .ACK_LATENCY(6)) dut (
    .clk                 (clk),
    .rst_n               (rst_n),
    .tl_tx_valid         (bus.tl_tx_valid),
    .tl_tx_ready         (bus.tl_tx_ready),
    .tl_tx_hdr           (bus.tl_tx_hdr),
    .tl_tx_data          (bus.tl_tx_data),
    .lt_valid            (bus.lt_valid),
    .lt_ready            (bus.lt_ready),
    .lt_seq              (bus.lt_seq),
    .lt_hdr              (bus.lt_hdr),
    .lt_data             (bus.lt_data),
    .lt_lcrc             (bus.lt_lcrc),
    .di_valid            (bus.di_valid),
    .di_type             (bus.di_type),
    .di_seq              (bus.di_seq),
    .di_hdr_fc           (bus.di_hdr_fc),
    .di_data_fc          (bus.di_data_fc),
    .lr_valid            (bus.lr_valid),
    .lr_seq              (bus.lr_seq),
    .lr_hdr              (bus.lr_hdr),
    .lr_data             (bus.lr_data),
    .lr_lcrc             (bus.lr_lcrc),
    .do_valid            (bus.do_valid),
    .do_type             (bus.do_type),
    .do_seq              (bus.do_seq),
    .tl_rx_valid         (bus.tl_rx_valid),
    .tl_rx_hdr           (bus.tl_rx_hdr),
    .tl_rx_data          (bus.tl_rx_data),
    .fc_init_done        (bus.fc_init_done),
    .stat_replay_start   (bus.stat_replay_start),
    .stat_replay_timeout (bus.stat_replay_timeout),
    .stat_replay_rollover(bus.stat_replay_rollover),
    .stat_dllp_err       (bus.stat_dllp_err),
    .stat_rx_bad_lcrc    (bus.stat_rx_bad_lcrc)
  );

  // assertions ride along with every instance of the DUT
  bind pcie_dll pcie_dll_sva #(.RB_DEPTH(RB_DEPTH), .REPLAY_TIMEOUT(REPLAY_TIMEOUT), .PW(PW), .TW(TW)) u_sva (.*);

  initial begin
    rst_n = 1'b0;
    repeat (5) @(posedge clk);
    rst_n <= 1'b1;
  end

  initial begin
    uvm_config_db#(virtual pcie_if)::set(null, "*", "vif", bus);
    run_test("pcie_full_test");
  end
endmodule
