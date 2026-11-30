// pcie_dll_sva.sv - protocol assertions for pcie_dll, bound into the DUT.
//
// The checker restates the link-layer rules from docs/spec.md with its own
// CRC function and its own arithmetic, so it does not reuse any DUT logic.
//
// Link / interface
//   L1  lt_valid held, beat stable, until lt_ready
//   L2  TL TX: tl_tx_valid held, TLP stable, until tl_tx_ready (checks the TB)
//   L3  every TLP on the link carries LCRC = CRC32({seq, hdr, data})
// Replay buffer
//   B1  occupancy == NEXT_TRANSMIT_SEQ - 1 - ACKD_SEQ (mod 4096), <= depth
//   B2  a new TLP is accepted only if header AND data credits allow it
//   B3  no new TLP accepted while a replay is in progress
//   B4  a new TLP on the link carries NEXT_TRANSMIT_SEQ
// Replay / timer
//   R1  a valid NAK that leaves TLPs in the buffer starts a replay next cycle
//   R2  a replay starts from the oldest unacknowledged entry
//   T1  an ACK/NAK that acknowledges something resets the replay timer
//   T2  a timer replay happens only when the timer has reached REPLAY_TIMEOUT
//   T3  the timer never exceeds REPLAY_TIMEOUT
// Receive side
//   X1  only a TLP with a good LCRC and seq == NEXT_RCV_SEQ is delivered, unchanged
//   X2  a bad LCRC is flagged on stat_rx_bad_lcrc next cycle
//   D1  every ACK/NAK sent carries NEXT_RCV_SEQ-1
//   D2  DLLP out is only ACK or NAK
// Misc
//   N1  no X/Z on DUT outputs out of reset
//
// Every failure increments pcie_sva_pkg::fail_count (and fail_by_rule). Under
// +define+PCIE_UVM failures are also UVM errors. Only the first 50 failures
// are printed; all are counted.
`timescale 1ns/1ps

package pcie_sva_pkg;
  int unsigned fail_count = 0;
  int unsigned fail_by_rule[string];
  function automatic void note_fail(string rule);
    fail_count++;
    if (fail_by_rule.exists(rule)) fail_by_rule[rule]++;
    else fail_by_rule[rule] = 1;
  endfunction
endpackage

module pcie_dll_sva #(
  parameter int RB_DEPTH       = 8,
  parameter int REPLAY_TIMEOUT = 128,
  parameter int PW             = 3,
  parameter int TW             = 8
) (
  input logic         clk,
  input logic         rst_n,
  input logic         tl_tx_valid,
  input logic         tl_tx_ready,
  input logic [31:0]  tl_tx_hdr,
  input logic [127:0] tl_tx_data,
  input logic         lt_valid,
  input logic         lt_ready,
  input logic [11:0]  lt_seq,
  input logic [31:0]  lt_hdr,
  input logic [127:0] lt_data,
  input logic [31:0]  lt_lcrc,
  input logic         di_valid,
  input logic [1:0]   di_type,
  input logic [11:0]  di_seq,
  input logic         lr_valid,
  input logic [11:0]  lr_seq,
  input logic [31:0]  lr_hdr,
  input logic [127:0] lr_data,
  input logic [31:0]  lr_lcrc,
  input logic         do_valid,
  input logic [1:0]   do_type,
  input logic [11:0]  do_seq,
  input logic         tl_rx_valid,
  input logic [31:0]  tl_rx_hdr,
  input logic [127:0] tl_rx_data,
  input logic         fc_init_done,
  input logic         stat_replay_start,
  input logic         stat_replay_timeout,
  input logic         stat_rx_bad_lcrc,
  // internal state
  input logic [PW:0]  rd_ptr,
  input logic [PW:0]  wr_ptr,
  input logic [PW:0]  rp_ptr,
  input logic [11:0]  nts,
  input logic [11:0]  ackd,
  input logic [11:0]  nrs,
  input logic         replaying,
  input logic [TW-1:0] timer,
  input logic [7:0]   cl_h,
  input logic [7:0]   cc_h,
  input logic [11:0]  cl_d,
  input logic [11:0]  cc_d
);
`ifdef PCIE_UVM
  import uvm_pkg::*;
  `include "uvm_macros.svh"
  `define SVA_FAIL(rule, msg) begin pcie_sva_pkg::note_fail(rule); if (pcie_sva_pkg::fail_count <= 50) `uvm_error("SVA", {rule, ": ", msg}) end
`else
  `define SVA_FAIL(rule, msg) begin pcie_sva_pkg::note_fail(rule); if (pcie_sva_pkg::fail_count <= 50) $error("SVA %s: %s", rule, msg); end
`endif

  // independent CRC-32 (byte at a time, MSB first) over {4'b0, seq, hdr, data}
  function automatic logic [31:0] crc_ref(input logic [11:0] seq, input logic [31:0] hdr,
                                          input logic [127:0] data);
    logic [175:0] v;
    logic [31:0]  c;
    logic [7:0]   b;
    v = {4'h0, seq, hdr, data};
    c = 32'hFFFF_FFFF;
    for (int k = 21; k >= 0; k--) begin
      b = v[k*8 +: 8];
      c = c ^ {b, 24'h0};
      for (int j = 0; j < 8; j++)
        c = c[31] ? ((c << 1) ^ 32'h04C1_1DB7) : (c << 1);
    end
    return ~c;
  endfunction

  // ---------------------------------------------------------------- helpers
  wire [PW:0]  occ        = wr_ptr - rd_ptr;
  wire [11:0]  occ_seq    = nts - 12'd1 - ackd;
  wire [11:0]  len        = {10'd0, tl_tx_hdr[1:0]} + 12'd1;
  wire [7:0]   h_left     = cl_h - (cc_h + 8'd1);
  wire [11:0]  d_left     = cl_d - (cc_d + len);
  wire         credit_rule = fc_init_done && (h_left <= 8'd128) && (d_left <= 12'd2048);
  wire         acknak     = di_valid && (di_type == 2'd0 || di_type == 2'd1);
  wire [11:0]  ack_dist   = di_seq - ackd;
  wire         ack_valid  = acknak && (ack_dist <= occ_seq);
  wire         ack_prog   = ack_valid && (ack_dist != 12'd0);
  wire [11:0]  left_after = nts - 12'd1 - di_seq;
  wire         nak_needs_replay = ack_valid && di_type == 2'd1 && (left_after != 12'd0);
  wire         rx_crc_ok  = (crc_ref(lr_seq, lr_hdr, lr_data) == lr_lcrc);
  wire         rx_expect  = lr_valid && rx_crc_ok && (lr_seq == nrs);

  // "new" link beat = first cycle a beat is presented and it is not a replay
  logic lt_hold_d;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) lt_hold_d <= 1'b0;
    else        lt_hold_d <= lt_valid && !lt_ready;

  `define CK @(posedge clk) disable iff (!rst_n)

  // ---------------------------------------------------------------- link
  L1_lt_hold: assert property (`CK lt_valid && !lt_ready |=>
                               lt_valid && $stable(lt_seq) && $stable(lt_hdr) && $stable(lt_data) && $stable(lt_lcrc))
    else `SVA_FAIL("L1_lt_hold", "link TLP dropped or changed before lt_ready")

  L2_tl_hold: assert property (`CK tl_tx_valid && !tl_tx_ready |=>
                               tl_tx_valid && $stable(tl_tx_hdr) && $stable(tl_tx_data))
    else `SVA_FAIL("L2_tl_hold", "TL TX valid dropped or TLP changed before ready")

  L3_lcrc: assert property (`CK lt_valid |-> lt_lcrc == crc_ref(lt_seq, lt_hdr, lt_data))
    else `SVA_FAIL("L3_lcrc", $sformatf("seq %0d: LCRC %08h, expected %08h", lt_seq, lt_lcrc,
                                         crc_ref(lt_seq, lt_hdr, lt_data)))

  // ---------------------------------------------------------------- buffer
  B1_occupancy: assert property (`CK (occ <= (PW+1)'(RB_DEPTH)) && ({{(11-PW){1'b0}}, occ} == occ_seq))
    else `SVA_FAIL("B1_occupancy", $sformatf("buffer holds %0d entries, NTS-1-ACKD = %0d", occ, occ_seq))

  B2_credits: assert property (`CK tl_tx_valid && tl_tx_ready |-> credit_rule)
    else `SVA_FAIL("B2_credits", $sformatf("TLP (len %0d) accepted with CL_H-CC_H=%0d CL_D-CC_D=%0d",
                                            len, 8'(cl_h - cc_h), 12'(cl_d - cc_d)))

  B3_no_new_in_replay: assert property (`CK replaying |-> !(tl_tx_valid && tl_tx_ready))
    else `SVA_FAIL("B3_no_new_in_replay", "new TLP accepted during a replay")

  B4_new_seq: assert property (`CK tl_tx_valid && tl_tx_ready |=> lt_valid && lt_seq == $past(nts))
    else `SVA_FAIL("B4_new_seq", "new TLP does not carry NEXT_TRANSMIT_SEQ")

  // ---------------------------------------------------------------- replay / timer
  R1_nak_replays: assert property (`CK nak_needs_replay |=> stat_replay_start && !stat_replay_timeout)
    else `SVA_FAIL("R1_nak_replays", "NAK with TLPs still in the buffer did not start a replay")

  R2_replay_oldest: assert property (`CK stat_replay_start |-> rp_ptr == rd_ptr)
    else `SVA_FAIL("R2_replay_oldest", "replay does not start at the oldest unacknowledged TLP")

  T1_timer_reset: assert property (`CK ack_prog |=> timer == '0)
    else `SVA_FAIL("T1_timer_reset", "replay timer not reset by an ACK/NAK that made progress")

  T2_timeout_only_when_expired: assert property (`CK stat_replay_start && stat_replay_timeout |->
                                                 $past(timer) == TW'(REPLAY_TIMEOUT))
    else `SVA_FAIL("T2_timeout_only_when_expired", "timer replay before REPLAY_TIMEOUT")

  T3_timer_bound: assert property (`CK timer <= TW'(REPLAY_TIMEOUT))
    else `SVA_FAIL("T3_timer_bound", "replay timer past REPLAY_TIMEOUT")

  // ---------------------------------------------------------------- receive
  X1_rx_only_good: assert property (`CK lr_valid && !rx_expect |=> !tl_rx_valid)
    else `SVA_FAIL("X1_rx_only_good", "delivered a TLP with a bad LCRC or an unexpected seq")

  X1_rx_delivered: assert property (`CK rx_expect |=> tl_rx_valid && tl_rx_hdr == $past(lr_hdr) && tl_rx_data == $past(lr_data))
    else `SVA_FAIL("X1_rx_delivered", "good in-order TLP not delivered unchanged")

  X2_bad_lcrc_flag: assert property (`CK lr_valid && !rx_crc_ok |=> stat_rx_bad_lcrc)
    else `SVA_FAIL("X2_bad_lcrc_flag", "bad LCRC not flagged")

  D1_acknak_seq: assert property (`CK do_valid |-> do_seq == $past(nrs) - 12'd1)
    else `SVA_FAIL("D1_acknak_seq", "ACK/NAK does not carry NEXT_RCV_SEQ-1")

  D2_dllp_type: assert property (`CK do_valid |-> do_type inside {2'd0, 2'd1})
    else `SVA_FAIL("D2_dllp_type", "illegal DLLP type sent")

  // ---------------------------------------------------------------- misc
  N1_no_x: assert property (`CK !$isunknown({tl_tx_ready, lt_valid, do_valid, tl_rx_valid, stat_replay_start,
                                             (lt_valid ? {lt_seq, lt_lcrc} : 44'h0),
                                             (do_valid ? {do_type, do_seq} : 14'h0)}))
    else `SVA_FAIL("N1_no_x", "X/Z on a DUT output")

  // ---------------------------------------------------------------- covers
`ifndef VERILATOR
  C1_nak_replay:      cover property (`CK nak_needs_replay ##1 stat_replay_start);
  C2_timeout_replay:  cover property (`CK stat_replay_start && stat_replay_timeout);
  C3_nak_mid_replay:  cover property (`CK replaying && nak_needs_replay);
  C4_credit_block:    cover property (`CK tl_tx_valid && !credit_rule [*8] ##1 tl_tx_ready);
  C5_buffer_full:     cover property (`CK occ == (PW+1)'(RB_DEPTH) && tl_tx_valid);
  C6_seq_wrap:        cover property (`CK tl_tx_valid && tl_tx_ready && nts == 12'hFFF);
`endif

  `undef SVA_FAIL
  `undef CK
endmodule
