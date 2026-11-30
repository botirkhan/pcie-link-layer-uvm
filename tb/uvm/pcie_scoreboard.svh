// pcie_scoreboard.svh - black-box checker for both directions.
//
// Transmit path (DUT TX -> link partner)
//   S1  every link TLP has LCRC == reference CRC32({seq, hdr, data})
//   S2  first transmissions carry consecutive sequence numbers and exactly
//       the TLPs the transaction layer handed over, in order
//   S3  retransmissions are byte-identical copies of an unacknowledged TLP
//       (or of one acknowledged only after the beat was already on the link)
//   S4  a replay re-sends every outstanding TLP oldest first, with no gaps,
//       and no new TLP starts before the replay is finished
//   S5  a valid NAK that leaves TLPs outstanding starts a replay next cycle
//   S6  a timer replay happens only after REPLAY_TIMEOUT cycles with no
//       forward progress (no progress ACK, no earlier replay, buffer non-empty)
//   S7  REPLAY_NUM rollover is flagged on exactly the 4th replay in a row
//       without progress
//   S8  credits: cumulative header / data credits consumed by first
//       transmissions never exceed the limits advertised before the TLP
//       was put on the link
//   S9  an out-of-window ACK/NAK is flagged (stat_dllp_err) and ignored,
//       and nothing else is flagged
//   S10 end to end: the partner accepts every TLP exactly once, in order
// Receive path (TB transmitter -> DUT RX)
//   S11 the DUT delivers exactly the transmitted TLPs, in order, once each,
//       never a corrupted one
//   S12 every ACK/NAK carries the last delivered sequence number
//   S13 a NAK only follows an injected error (corrupt or lost TLP)
//   S14 every bad LCRC is flagged on stat_rx_bad_lcrc the next cycle
// check_phase: everything delivered and acknowledged, nothing pending.

class pcie_scoreboard extends uvm_component;
  `uvm_component_utils(pcie_scoreboard)
  uvm_analysis_imp #(pcie_obs, pcie_scoreboard) imp;

  int unsigned replay_timeout = 128;

  typedef struct { bit [31:0] hdr; bit [127:0] data; } tlp_t;
  typedef struct { bit [31:0] hdr; bit [127:0] data; bit acked; int unsigned ack_cyc; } hist_t;
  typedef struct { int unsigned cyc; longint unsigned h; longint unsigned d; } cl_t;
  typedef struct { bit [11:0] seq; bit [31:0] hdr; bit [127:0] data; } rx_exp_t;

  // ---- transmit model
  protected tlp_t     to_link_q[$];      // accepted by the DUT, not yet sent once
  protected tlp_t     to_partner_q[$];   // accepted by the DUT, not yet accepted by partner
  protected hist_t    hist[int];         // by seq: transmitted at least once
  protected bit [11:0] next_new;
  protected bit [11:0] ackd = 12'hFFF;
  protected int unsigned t_prog, t_rs, t_nonempty;
  protected bit        rp_active;
  protected int unsigned rp_cyc;
  protected bit [11:0] rp_exp, rp_end;
  protected int unsigned replay_num;
  protected bit        nak_wait;
  protected int unsigned nak_deadline;
  protected int unsigned dllp_err_exp[$];
  protected cl_t       cl_hist[$];
  protected longint unsigned cl_h_tot, cl_d_tot, cc_h_tot, cc_d_tot;
  protected bit [7:0]  cl_h_raw;
  protected bit [11:0] cl_d_raw;
  protected bit        fc_seen;

  // ---- receive model
  protected rx_exp_t   rx_q[$];
  protected bit [11:0] rx_last = 12'hFFF;
  protected bit        rx_err_flag;
  protected int unsigned rx_bad_exp[$];

  int unsigned n_checks, n_mismatch;
  int unsigned n_new_tx, n_retx, n_partner_ok, n_rx_ok, n_credit_checks;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    imp = new("imp", this);
  endfunction

  protected function void chk(bit ok, string id, string what);
    n_checks++;
    if (!ok) begin
      n_mismatch++;
      if (n_mismatch <= 50) `uvm_error(id, what)   // all counted, first 50 printed
    end
  endfunction

  // number of TLPs the scoreboard believes are not yet acknowledged
  function int unsigned outstanding();
    bit [11:0] n;
    n = next_new - 12'd1 - ackd;
    return int'(n);
  endfunction

  function bit tx_quiet();
    return to_link_q.size() == 0 && to_partner_q.size() == 0 && outstanding() == 0;
  endfunction

  function bit rx_quiet();
    return rx_q.size() == 0;
  endfunction

  function void write(pcie_obs o);
    // expectations whose cycle has passed
    if (nak_wait && o.cyc > nak_deadline) begin
      chk(0, "S5_NAK_NO_REPLAY", $sformatf("NAK at cycle %0d left TLPs outstanding but no replay started",
                                            nak_deadline - 1));
      nak_wait = 0;
    end
    while (dllp_err_exp.size() > 0 && dllp_err_exp[0] < o.cyc) begin
      chk(0, "S9_DLLP_ERR", $sformatf("out-of-window ACK at cycle %0d not flagged", dllp_err_exp[0] - 1));
      void'(dllp_err_exp.pop_front());
    end
    while (rx_bad_exp.size() > 0 && rx_bad_exp[0] < o.cyc) begin
      chk(0, "S14_BAD_LCRC_FLAG", $sformatf("bad LCRC at cycle %0d not flagged", rx_bad_exp[0] - 1));
      void'(rx_bad_exp.pop_front());
    end

    case (o.ev)
      OBS_TL_TX:           begin to_link_q.push_back('{o.hdr, o.data}); to_partner_q.push_back('{o.hdr, o.data}); end
      OBS_LINK_TLP:        link_tlp(o);
      OBS_DLLP_IN:         dllp_in(o);
      OBS_REPLAY:          replay(o);
      OBS_DLLP_ERR:        begin
                             chk(dllp_err_exp.size() > 0 && dllp_err_exp[0] == o.cyc, "S9_DLLP_ERR",
                                 "stat_dllp_err without an out-of-window ACK/NAK");
                             if (dllp_err_exp.size() > 0 && dllp_err_exp[0] == o.cyc) void'(dllp_err_exp.pop_front());
                           end
      OBS_PARTNER_DELIVER: partner_deliver(o);
      OBS_RX_NEW:          begin
                             rx_q.push_back('{o.seq, o.hdr, o.data});
                             if (o.err == RXE_CORRUPT || o.err == RXE_DROP) rx_err_flag = 1;
                           end
      OBS_LR_TLP:          if (!o.crc_ok) rx_bad_exp.push_back(o.cyc + 1);
      OBS_RX_BAD:          begin
                             chk(rx_bad_exp.size() > 0 && rx_bad_exp[0] == o.cyc, "S14_BAD_LCRC_FLAG",
                                 "stat_rx_bad_lcrc without a bad LCRC");
                             if (rx_bad_exp.size() > 0 && rx_bad_exp[0] == o.cyc) void'(rx_bad_exp.pop_front());
                           end
      OBS_TL_RX:           tl_rx(o);
      OBS_DLLP_OUT:        dllp_out(o);
      default: ;
    endcase
  endfunction

  // ------------------------------------------------------------------ TX
  protected function void link_tlp(pcie_obs o);
    bit [31:0] exp_crc = pcie_crc::lcrc(o.seq, o.hdr, o.data);
    chk(o.lcrc == exp_crc, "S1_LCRC", $sformatf("seq %0d: LCRC %08h, expected %08h", o.seq, o.lcrc, exp_crc));

    if (o.seq == next_new) begin
      tlp_t t;
      n_new_tx++;
      if (to_link_q.size() == 0) begin
        chk(0, "S2_NEW_TLP", $sformatf("seq %0d sent but no TLP is waiting", o.seq));
        t = '{o.hdr, o.data};
      end else begin
        t = to_link_q.pop_front();
        chk(t.hdr == o.hdr && t.data == o.data, "S2_NEW_TLP",
            $sformatf("seq %0d: sent hdr %08h, expected the next TL TLP hdr %08h", o.seq, o.hdr, t.hdr));
      end
      if (rp_active)
        chk(o.t_present <= rp_cyc, "S4_REPLAY_ORDER",
            $sformatf("new TLP seq %0d sent before the replay finished (expected seq %0d)", o.seq, rp_exp));
      if (outstanding() == 0 && o.t_present > t_nonempty) t_nonempty = o.t_present;
      hist[int'(o.seq)] = '{o.hdr, o.data, 0, 0};
      next_new++;
      credit_check(o);
    end else begin
      n_retx++;
      if (!hist.exists(int'(o.seq))) begin
        chk(0, "S3_RETX", $sformatf("seq %0d sent but was never transmitted before (next new seq %0d)",
                                    o.seq, next_new));
      end else begin
        hist_t h = hist[int'(o.seq)];
        chk(h.hdr == o.hdr && h.data == o.data, "S3_RETX",
            $sformatf("replayed seq %0d differs from the original", o.seq));
        if (h.acked)
          chk(o.t_present <= h.ack_cyc, "S3_RETX",
              $sformatf("replayed seq %0d after it was acknowledged at cycle %0d", o.seq, h.ack_cyc));
      end
      // a beat already on the link when its ACK arrived is just stale; skip the order check
      if (hist.exists(int'(o.seq)) && hist[int'(o.seq)].acked && o.t_present <= hist[int'(o.seq)].ack_cyc) begin
        // nothing more to check
      end else if (o.t_present > rp_cyc || !rp_active) begin
        if (!rp_active) begin
          chk(o.t_present <= rp_cyc, "S4_REPLAY_ORDER",
              $sformatf("seq %0d retransmitted with no replay in progress", o.seq));
        end else begin
          chk(o.seq == rp_exp, "S4_REPLAY_ORDER",
              $sformatf("replay sent seq %0d, expected seq %0d (oldest first, no gaps)", o.seq, rp_exp));
          rp_exp = o.seq + 12'd1;
          if (rp_exp == rp_end) rp_active = 0;
        end
      end
    end
  endfunction

  protected function void credit_check(pcie_obs o);
    longint unsigned lh = 0, ld = 0;
    cc_h_tot += 1;
    cc_d_tot += tlp_len(o.hdr);
    foreach (cl_hist[i]) if (cl_hist[i].cyc < o.t_present) begin lh = cl_hist[i].h; ld = cl_hist[i].d; end
    n_credit_checks++;
    chk(fc_seen && cc_h_tot <= lh, "S8_CREDIT",
        $sformatf("seq %0d: %0d header credits consumed, limit %0d", o.seq, cc_h_tot, lh));
    chk(fc_seen && cc_d_tot <= ld, "S8_CREDIT",
        $sformatf("seq %0d (len %0d): %0d data credits consumed, limit %0d", o.seq, tlp_len(o.hdr), cc_d_tot, ld));
  endfunction

  protected function void dllp_in(pcie_obs o);
    bit [11:0] ahead, left, old;
    if (o.dtype == DLLP_UPDFC) begin
      cl_t c;
      if (!fc_seen) begin
        cl_h_tot = o.hdr_fc;
        cl_d_tot = o.data_fc;
        fc_seen  = 1;
      end else begin
        bit [7:0]  dh;
        bit [11:0] dd;
        dh = o.hdr_fc - cl_h_raw;
        dd = o.data_fc - cl_d_raw;
        cl_h_tot += dh;
        cl_d_tot += dd;
      end
      cl_h_raw = o.hdr_fc;
      cl_d_raw = o.data_fc;
      c = '{o.cyc, cl_h_tot, cl_d_tot};
      cl_hist.push_back(c);
      if (cl_hist.size() > 64) void'(cl_hist.pop_front());
      return;
    end
    if (!o.in_window) begin
      dllp_err_exp.push_back(o.cyc + 1);
      return;
    end
    // purge
    left = o.seq + 12'd1;
    for (bit [11:0] s = ackd + 12'd1; s != left; s++) begin
      if (hist.exists(int'(s))) begin
        hist[int'(s)].acked   = 1;
        hist[int'(s)].ack_cyc = o.cyc;
      end
      old = s - 12'd64;
      if (hist.exists(int'(old))) hist.delete(int'(old));
    end
    if (o.acked > 0) begin
      ackd       = o.seq;
      t_prog     = o.cyc;
      replay_num = 0;
      ahead = ackd + 12'd1 - rp_exp;
      if (rp_active && ahead < 12'd2048) rp_exp = ackd + 12'd1;
      left = rp_end - rp_exp;
      if (rp_active && left >= 12'd2048) rp_active = 0;
      if (rp_active && rp_exp == rp_end) rp_active = 0;
    end
    if (o.dtype == DLLP_NAK && o.outstanding > 0) begin
      nak_wait     = 1;
      nak_deadline = o.cyc + 1;
    end
  endfunction

  protected function void replay(pcie_obs o);
    if (!o.timeout) begin
      chk(nak_wait, "S5_NAK_NO_REPLAY", "NAK-caused replay with no NAK");
    end else begin
      int unsigned ref_t = t_prog;
      if (t_rs > ref_t) ref_t = t_rs;
      if (t_nonempty > ref_t) ref_t = t_nonempty;
      chk(o.cyc - ref_t >= replay_timeout, "S6_REPLAY_TIMER",
          $sformatf("timer replay %0d cycles after the last progress/replay/first TLP (timeout %0d)",
                    o.cyc - ref_t, replay_timeout));
    end
    nak_wait = 0;
    chk(o.rollover == (replay_num == 3), "S7_ROLLOVER",
        $sformatf("replay #%0d without progress: rollover flag %0d", replay_num + 1, o.rollover));
    replay_num = (replay_num + 1) % 4;
    t_rs      = o.cyc;
    rp_cyc    = o.cyc;
    rp_exp    = ackd + 12'd1;
    rp_end    = ackd + 12'd1 + 12'(o.outstanding);
    rp_active = (o.outstanding > 0);
  endfunction

  protected function void partner_deliver(pcie_obs o);
    tlp_t t;
    if (to_partner_q.size() == 0) begin
      chk(0, "S10_END_TO_END", $sformatf("partner accepted seq %0d but nothing is expected", o.seq));
      return;
    end
    t = to_partner_q.pop_front();
    n_partner_ok++;
    chk(t.hdr == o.hdr && t.data == o.data, "S10_END_TO_END",
        $sformatf("partner accepted seq %0d hdr %08h, expected hdr %08h", o.seq, o.hdr, t.hdr));
  endfunction

  // ------------------------------------------------------------------ RX
  protected function void tl_rx(pcie_obs o);
    rx_exp_t e;
    if (rx_q.size() == 0) begin
      chk(0, "S11_RX_DELIVERY", "DUT delivered a TLP but none is expected");
      return;
    end
    e = rx_q.pop_front();
    n_rx_ok++;
    chk(e.hdr == o.hdr && e.data == o.data, "S11_RX_DELIVERY",
        $sformatf("delivered hdr %08h data %032h, expected seq %0d hdr %08h data %032h",
                  o.hdr, o.data, e.seq, e.hdr, e.data));
    rx_last = e.seq;
  endfunction

  protected function void dllp_out(pcie_obs o);
    chk(o.seq == rx_last, "S12_ACKNAK_SEQ",
        $sformatf("%s seq %0d, last delivered seq %0d", o.dtype.name(), o.seq, rx_last));
    if (o.dtype == DLLP_NAK) begin
      chk(rx_err_flag, "S13_SPURIOUS_NAK", $sformatf("NAK %0d with no corrupted or lost TLP", o.seq));
      rx_err_flag = 0;
    end
  endfunction

  function void check_phase(uvm_phase phase);
    if (to_link_q.size())    `uvm_error("SB_END", $sformatf("%0d TLPs never sent", to_link_q.size()))
    if (to_partner_q.size()) `uvm_error("SB_END", $sformatf("%0d TLPs never accepted by the partner", to_partner_q.size()))
    if (outstanding())       `uvm_error("SB_END", $sformatf("%0d TLPs never acknowledged", outstanding()))
    if (rx_q.size())         `uvm_error("SB_END", $sformatf("%0d RX TLPs never delivered", rx_q.size()))
    if (nak_wait)            `uvm_error("SB_END", "NAK still waiting for a replay")
    if (dllp_err_exp.size()) `uvm_error("SB_END", "out-of-window ACK never flagged")
    if (rx_bad_exp.size())   `uvm_error("SB_END", "bad LCRC never flagged")
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("SB", $sformatf("checks=%0d mismatches=%0d new=%0d retx=%0d partner_ok=%0d rx_ok=%0d credit_checks=%0d",
                              n_checks, n_mismatch, n_new_tx, n_retx, n_partner_ok, n_rx_ok, n_credit_checks), UVM_LOW)
  endfunction
endclass
