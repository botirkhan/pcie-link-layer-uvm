// tb_smoke.sv - small non-UVM testbench for CI (Verilator --timing).
//
// Same DUT, same bound SVA checker. A compact link partner (LCRC/seq check,
// coalesced ACKs, NAKs, lost ACKs, finite receive buffer with UpdateFC) and a
// compact RX transmitter (go-back-N replay, corrupted / lost / duplicate
// TLPs) run in phases: nominal, NAK-heavy, ACK loss, credit starvation.
// The full UVM environment (scoreboard, coverage closure, 14 scenarios) runs
// on xsim; this keeps the RTL + assertions under regression on every push.
//
// Everything is driven and sampled on the falling edge: after the TB drives
// its inputs it waits #1 and reads valid && ready, which is exactly the
// handshake the DUT will see at the next rising edge.
//
// Prints "SMOKE_RESULT pass=<0|1> tlps=<n> rx=<n> checks=<n> errors=<n> sva_fail=<n> replays=<n>".
`timescale 1ns/1ps
module tb_smoke;
  localparam int H_CAP = 12, D_CAP = 32;

  logic clk = 1'b0, rst_n = 1'b0;
  always #5 clk = ~clk;

  logic         tl_tx_valid = 1'b0;
  wire          tl_tx_ready;
  logic [31:0]  tl_tx_hdr = '0;
  logic [127:0] tl_tx_data = '0;
  wire          lt_valid;
  logic         lt_ready = 1'b0;
  wire  [11:0]  lt_seq;
  wire  [31:0]  lt_hdr, lt_lcrc;
  wire  [127:0] lt_data;
  logic         di_valid = 1'b0;
  logic [1:0]   di_type = '0;
  logic [11:0]  di_seq = '0;
  logic [7:0]   di_hdr_fc = '0;
  logic [11:0]  di_data_fc = '0;
  logic         lr_valid = 1'b0;
  logic [11:0]  lr_seq = '0;
  logic [31:0]  lr_hdr = '0, lr_lcrc = '0;
  logic [127:0] lr_data = '0;
  wire          do_valid;
  wire  [1:0]   do_type;
  wire  [11:0]  do_seq;
  wire          tl_rx_valid;
  wire  [31:0]  tl_rx_hdr;
  wire  [127:0] tl_rx_data;
  wire          fc_init_done, stat_replay_start, stat_replay_timeout, stat_replay_rollover,
                stat_dllp_err, stat_rx_bad_lcrc;

  pcie_dll #(.RB_DEPTH(8), .REPLAY_TIMEOUT(128), .ACK_LATENCY(6)) dut (.*);

  bind pcie_dll pcie_dll_sva #(.RB_DEPTH(RB_DEPTH), .REPLAY_TIMEOUT(REPLAY_TIMEOUT), .PW(PW), .TW(TW)) u_sva (.*);

  // ---------------------------------------------------------------- reference CRC
  function automatic logic [31:0] crc(input logic [11:0] seq, input logic [31:0] hdr, input logic [127:0] data);
    logic [175:0] v;
    logic [31:0]  c;
    v = {4'h0, seq, hdr, data};
    c = 32'hFFFF_FFFF;
    for (int i = 175; i >= 0; i--) c = (c[31] ^ v[i]) ? ((c << 1) ^ 32'h04C1_1DB7) : (c << 1);
    return ~c;
  endfunction

  function automatic logic [127:0] rand_data(input int unsigned len);
    logic [127:0] d = '0;
    for (int i = 0; i < 4; i++) if (i < int'(len)) d[i*32 +: 32] = $urandom;
    return d;
  endfunction

  int unsigned checks = 0, errors = 0, replays = 0;
  task automatic check(input bit ok, input string what);
    checks++;
    if (!ok) begin
      errors++;
      if (errors <= 10) $display("SMOKE_ERROR t=%0t %s", $time, what);
    end
  endtask

  // ---------------------------------------------------------------- knobs (per phase)
  int unsigned corrupt_pm = 20, ack_drop_pm = 20, drain_max = 4, ready_pm = 850;
  int unsigned num_tlp = 3000;

  // ---------------------------------------------------------------- TL TX source
  logic [31:0]  tx_hdr_q[$];
  logic [127:0] tx_data_q[$];     // sent by TL, waiting for the partner, in order
  int unsigned  tl_sent = 0;
  bit           tl_hs_pred = 0;

  task automatic tl_drive();
    bit free = !tl_tx_valid || tl_hs_pred;
    if (tl_hs_pred) begin
      tl_tx_valid <= 1'b0;
      tl_hs_pred = 0;
    end
    if (free && tl_sent < num_tlp && ($urandom_range(9, 0) < 8)) begin
      logic [31:0] h = $urandom;
      h[1:0] = 2'($urandom_range(3, 0));
      tl_tx_hdr   <= h;
      tl_tx_data  <= rand_data(int'(h[1:0]) + 1);
      tl_tx_valid <= 1'b1;
    end
  endtask

  // ---------------------------------------------------------------- link partner
  logic [11:0] p_nrs = 12'd0;
  bit          p_nak_sched = 0, p_nak_pend = 0, p_ack_pend = 0;
  int unsigned p_ack_due = 0, cyc = 0;
  int unsigned p_rel_cyc[$], p_rel_len[$];
  logic [7:0]  p_cl_h = 8'(H_CAP);
  logic [11:0] p_cl_d = 12'(D_CAP);
  bit          p_fc_dirty = 1, p_fc_sent = 0;
  int unsigned p_occ_h = 0, p_occ_d = 0, p_accepted = 0;
  bit          lt_hs_pred = 0;
  logic [11:0] cap_seq;
  logic [31:0] cap_hdr, cap_lcrc;
  logic [127:0] cap_data;

  task automatic partner_receive();
    logic [11:0] dd;
    bit          bad;
    check(cap_lcrc == crc(cap_seq, cap_hdr, cap_data), $sformatf("link TLP seq %0d bad LCRC", cap_seq));
    bad = (cap_lcrc != crc(cap_seq, cap_hdr, cap_data)) || ($urandom_range(999, 0) < corrupt_pm);
    dd  = cap_seq - p_nrs;
    if (bad || (dd != 12'd0 && !dd[11])) begin
      if (!p_nak_sched) begin p_nak_pend = 1; p_nak_sched = 1; end
    end else if (dd == 12'd0) begin
      check(tx_hdr_q.size() > 0, "partner accepted a TLP nobody sent");
      if (tx_hdr_q.size() > 0) begin
        check(tx_hdr_q[0] == cap_hdr && tx_data_q[0] == cap_data,
              $sformatf("partner got seq %0d hdr %08h, expected %08h", cap_seq, cap_hdr, tx_hdr_q[0]));
        void'(tx_hdr_q.pop_front());
        void'(tx_data_q.pop_front());
      end
      p_accepted++;
      p_nrs++;
      p_nak_sched = 0;
      p_occ_h += 1;
      p_occ_d += int'(cap_hdr[1:0]) + 1;
      check(p_occ_h <= H_CAP && p_occ_d <= D_CAP, "partner receive buffer overflow (credits)");
      p_rel_cyc.push_back(cyc + $urandom_range(drain_max, 0));
      p_rel_len.push_back(int'(cap_hdr[1:0]) + 1);
      if (!p_ack_pend) begin p_ack_pend = 1; p_ack_due = cyc + $urandom_range(12, 0); end
    end else begin
      if (!p_ack_pend) begin p_ack_pend = 1; p_ack_due = cyc + $urandom_range(12, 0); end
    end
  endtask

  task automatic partner_drive();
    bit          send = 0;
    logic [1:0]  t = 2'd0;
    while (p_rel_cyc.size() > 0 && p_rel_cyc[0] <= cyc) begin
      int unsigned l = p_rel_len[0];
      void'(p_rel_cyc.pop_front());
      void'(p_rel_len.pop_front());
      p_cl_h  += 8'd1;
      p_cl_d  += l[11:0];
      p_occ_h -= 1;
      p_occ_d -= l;
      p_fc_dirty = 1;
    end
    if (p_nak_pend) begin
      p_nak_pend = 0;
      p_ack_pend = 0;
      if ($urandom_range(999, 0) >= ack_drop_pm) begin send = 1; t = 2'd1; end
    end else if (p_ack_pend && cyc >= p_ack_due) begin
      p_ack_pend = 0;
      if ($urandom_range(999, 0) >= ack_drop_pm) begin send = 1; t = 2'd0; end
    end else if (p_fc_dirty && (p_fc_sent || cyc > 10)) begin
      p_fc_dirty = 0;
      p_fc_sent  = 1;
      send = 1;
      t = 2'd2;
    end
    di_valid   <= send;
    di_type    <= t;
    di_seq     <= p_nrs - 12'd1;
    di_hdr_fc  <= p_cl_h;
    di_data_fc <= p_cl_d;
    lt_ready   <= ($urandom_range(999, 0) < ready_pm);
  endtask

  // ---------------------------------------------------------------- RX transmitter
  logic [11:0]  r_seq_q[$];
  logic [31:0]  r_hdr_q[$];
  logic [127:0] r_data_q[$];        // sent, not yet acknowledged
  logic [31:0]  rx_exp_hdr[$];
  logic [127:0] rx_exp_data[$];     // expected deliveries, in order
  int           r_rs = -1;
  logic [11:0]  r_nts = 12'd0;
  int unsigned  r_last_prog = 0, rx_new = 0, rx_delivered = 0;

  task automatic rx_dllp(input logic [1:0] t, input logic [11:0] s);
    bit more = 1;
    while (more && r_seq_q.size() > 0) begin
      logic [11:0] dd = s - r_seq_q[0];
      if (dd < 12'd2048) begin
        void'(r_seq_q.pop_front());
        void'(r_hdr_q.pop_front());
        void'(r_data_q.pop_front());
        if (r_rs > 0) r_rs--;
        r_last_prog = cyc;
      end else more = 0;
    end
    if (r_rs >= r_seq_q.size()) r_rs = -1;
    if (t == 2'd1 && r_seq_q.size() > 0) r_rs = 0;
  endtask

  task automatic rx_drive();
    lr_valid <= 1'b0;
    if (r_seq_q.size() > 0 && r_rs < 0 && cyc - r_last_prog > 300) begin
      r_rs = 0;
      r_last_prog = cyc;
    end
    if ($urandom_range(9, 0) < 2) return;          // idle cycle
    if (r_rs >= 0) begin
      lr_valid <= 1'b1;
      lr_seq   <= r_seq_q[r_rs];
      lr_hdr   <= r_hdr_q[r_rs];
      lr_data  <= r_data_q[r_rs];
      lr_lcrc  <= crc(r_seq_q[r_rs], r_hdr_q[r_rs], r_data_q[r_rs]);
      r_rs++;
      if (r_rs >= r_seq_q.size()) r_rs = -1;
    end else if (rx_new < num_tlp) begin
      logic [31:0]  h = $urandom;
      logic [127:0] d;
      int unsigned  e = $urandom_range(99, 0);
      h[1:0] = 2'($urandom_range(3, 0));
      d = rand_data(int'(h[1:0]) + 1);
      r_seq_q.push_back(r_nts);
      r_hdr_q.push_back(h);
      r_data_q.push_back(d);
      rx_exp_hdr.push_back(h);
      rx_exp_data.push_back(d);
      rx_new++;
      if (e < 4) begin
        // lost on the wire
      end else begin
        logic [127:0] dw = d;
        if (e < 8) dw[$urandom_range(127, 0)] ^= 1'b1;      // corrupted payload, original LCRC
        lr_valid <= 1'b1;
        lr_seq   <= r_nts;
        lr_hdr   <= h;
        lr_data  <= dw;
        lr_lcrc  <= crc(r_nts, h, d);
        if (e < 12) r_rs = r_seq_q.size() - 1;              // duplicate it next cycle
      end
      r_nts++;
    end
  endtask

  // ---------------------------------------------------------------- main loop
  bit tl_hs_now, lt_hs_now;
  initial begin
    void'($value$plusargs("NUM_TXN=%d", num_tlp));
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    while (cyc < 400000 && !(tl_sent >= num_tlp && tx_hdr_q.size() == 0 && rx_new >= num_tlp &&
                             rx_exp_hdr.size() == 0 && r_seq_q.size() == 0 && !tl_tx_valid && cyc > 100)) begin
      @(negedge clk);
      cyc++;
      // phases
      case ((cyc / 2000) % 4)
        0: begin corrupt_pm = 20;  ack_drop_pm = 20;  drain_max = 4;   ready_pm = 850; end
        1: begin corrupt_pm = 120; ack_drop_pm = 20;  drain_max = 4;   ready_pm = 700; end
        2: begin corrupt_pm = 10;  ack_drop_pm = 600; drain_max = 4;   ready_pm = 850; end
        default: begin corrupt_pm = 50; ack_drop_pm = 100; drain_max = 120; ready_pm = 850; end
      endcase
      if (tl_sent >= num_tlp && rx_new >= num_tlp) begin corrupt_pm = 0; ack_drop_pm = 0; drain_max = 4; end

      // results of the rising edge that just happened
      if (tl_hs_pred) begin
        tx_hdr_q.push_back(tl_tx_hdr);
        tx_data_q.push_back(tl_tx_data);
        tl_sent++;
      end
      if (lt_hs_pred) partner_receive();
      lt_hs_pred = 0;
      if (stat_replay_start) replays++;
      if (do_valid) rx_dllp(do_type, do_seq);
      if (tl_rx_valid) begin
        check(rx_exp_hdr.size() > 0, "DUT delivered an RX TLP nobody sent");
        if (rx_exp_hdr.size() > 0) begin
          check(tl_rx_hdr == rx_exp_hdr[0] && tl_rx_data == rx_exp_data[0],
                $sformatf("RX delivered hdr %08h, expected %08h", tl_rx_hdr, rx_exp_hdr[0]));
          void'(rx_exp_hdr.pop_front());
          void'(rx_exp_data.pop_front());
        end
        rx_delivered++;
      end

      // drive the next cycle
      tl_drive();
      partner_drive();
      rx_drive();
      #1;
      tl_hs_now = tl_tx_valid && tl_tx_ready;
      lt_hs_now = lt_valid && lt_ready;
      tl_hs_pred = tl_hs_now;
      lt_hs_pred = lt_hs_now;
      if (lt_hs_now) begin
        cap_seq = lt_seq; cap_hdr = lt_hdr; cap_data = lt_data; cap_lcrc = lt_lcrc;
      end
    end
    repeat (20) @(posedge clk);
    check(tx_hdr_q.size() == 0 && tl_sent >= num_tlp, $sformatf("%0d TX TLPs not delivered", tx_hdr_q.size()));
    check(rx_exp_hdr.size() == 0, $sformatf("%0d RX TLPs not delivered", rx_exp_hdr.size()));
    $display("SMOKE_RESULT pass=%0d tlps=%0d rx=%0d checks=%0d errors=%0d sva_fail=%0d replays=%0d cycles=%0d",
             (errors == 0 && pcie_sva_pkg::fail_count == 0) ? 1 : 0, p_accepted, rx_delivered, checks, errors,
             pcie_sva_pkg::fail_count, replays, cyc);
    $finish;
  end
endmodule
