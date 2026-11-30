// pcie_monitor.svh - passive monitor for every DUT port.
//
// Samples on each rising edge (pre-edge values, i.e. what the flops see) and
// publishes pcie_obs records in a fixed order per cycle:
//   status (replay start / DLLP error / bad LCRC), DLLP in, link TLP, DLLP out,
//   TL RX, TL TX, link RX TLP.
// It also keeps a small mirror of the transmitter state as the DUT sees it
// (TLPs presented on the link, ACKD_SEQ, credit limits / consumed) so it can
// say *why* a TL TX TLP waited (header or data credit starvation) and how
// many TLPs were outstanding when a replay started. This is used for
// coverage and for timing the scoreboard checks, not for pass/fail.

class pcie_monitor extends uvm_component;
  `uvm_component_utils(pcie_monitor)

  uvm_analysis_port #(pcie_obs) ap;
  virtual pcie_if vif;

  // mirror of transmitter state
  protected bit [11:0]   m_next_new;   // == DUT NEXT_TRANSMIT_SEQ
  protected bit [11:0]   m_ackd;       // == DUT ACKD_SEQ
  protected bit [7:0]    m_cl_h, m_cc_h;
  protected bit [11:0]   m_cl_d, m_cc_d;
  protected bit          m_fc_init;
  protected bit          lt_hold;      // beat on the link was stalled last cycle
  protected int unsigned cur_present;
  protected int unsigned rp_left;      // replay beats still expected
  // TL TX wait tracking
  protected bit          tl_busy;
  protected int unsigned tl_wait;
  protected starve_e     tl_reason;

  int unsigned n_cycles, n_tl_tx, n_link_tlps, n_link_new, n_replays, n_nak_replays,
               n_tmo_replays, n_rollovers, n_acks_in, n_naks_in, n_updfc_in, n_bad_dllp_in,
               n_rx_tlps, n_rx_delivered, n_acks_out, n_naks_out, n_rx_bad;
  int unsigned n_starve_hdr_cycles, n_starve_data_cycles;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    ap = new("ap", this);
  endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "pcie_if not set")
  endfunction

  protected function pcie_obs mk(obs_e ev);
    pcie_obs o = pcie_obs::type_id::create("o");
    o.ev  = ev;
    o.cyc = vif.cyc;
    return o;
  endfunction

  function int unsigned outstanding();
    bit [11:0] n;
    n = m_next_new - 12'd1 - m_ackd;
    return int'(n);
  endfunction

  // why would the TLP currently offered on TL TX be blocked by credits?
  protected function starve_e credit_state();
    bit [7:0]  h_left;
    bit [11:0] d_left;
    if (!m_fc_init) return STARVE_OTHER;
    h_left = m_cl_h - m_cc_h - 8'd1;
    d_left = m_cl_d - m_cc_d - {10'd0, vif.tl_tx_hdr[1:0]} - 12'd1;
    if (h_left > 8'd128)  return STARVE_HDR;
    if (d_left > 12'd2048) return STARVE_DATA;
    return STARVE_OTHER;
  endfunction

  task run_phase(uvm_phase phase);
    m_ackd = 12'hFFF;
    forever begin
      @(posedge vif.clk);
      if (vif.rst_n !== 1'b1) continue;
      n_cycles++;
      sample();
    end
  endtask

  protected function void sample();
    pcie_obs  o;
    starve_e  cs = STARVE_NONE;

    // ---- beat presented on the link this cycle (loaded at the previous edge)
    if (vif.lt_valid && !lt_hold) begin
      cur_present = vif.cyc;
      if (vif.lt_seq == m_next_new) begin
        m_next_new++;
        m_cc_h += 8'd1;
        m_cc_d += {10'd0, vif.lt_hdr[1:0]} + 12'd1;
        rp_left = 0;
      end else if (rp_left > 0) begin
        rp_left--;
      end
    end
    lt_hold = vif.lt_valid && !vif.lt_ready;

    // ---- TL TX credit classification (DUT sees limits from earlier cycles)
    if (vif.tl_tx_valid && !vif.tl_tx_ready) begin
      cs = credit_state();
      if (cs == STARVE_HDR)  n_starve_hdr_cycles++;
      if (cs == STARVE_DATA) n_starve_data_cycles++;
    end

    // ---- status pulses
    if (vif.stat_replay_start) begin
      o = mk(OBS_REPLAY);
      o.timeout     = vif.stat_replay_timeout;
      o.rollover    = vif.stat_replay_rollover;
      o.outstanding = outstanding();
      o.starve      = (cs == STARVE_HDR || cs == STARVE_DATA) ? cs : STARVE_NONE;
      rp_left       = o.outstanding;
      n_replays++;
      if (o.timeout) n_tmo_replays++; else n_nak_replays++;
      if (o.rollover) n_rollovers++;
      ap.write(o);
    end
    if (vif.stat_dllp_err)    ap.write(mk(OBS_DLLP_ERR));
    if (vif.stat_rx_bad_lcrc) ap.write(mk(OBS_RX_BAD));

    // ---- DLLP partner -> DUT
    if (vif.di_valid) begin
      o = mk(OBS_DLLP_IN);
      o.dtype   = dllp_e'(vif.di_type);
      o.seq     = vif.di_seq;
      o.hdr_fc  = vif.di_hdr_fc;
      o.data_fc = vif.di_data_fc;
      o.during_replay = (rp_left > 0);
      if (o.dtype == DLLP_UPDFC) begin
        m_cl_h = vif.di_hdr_fc;
        m_cl_d = vif.di_data_fc;
        m_fc_init = 1;
        n_updfc_in++;
      end else begin
        bit [11:0] sdist = vif.di_seq - m_ackd;
        o.in_window = (int'(sdist) <= outstanding());
        if (o.in_window) begin
          o.acked = int'(sdist);
          m_ackd  = vif.di_seq;
          if (rp_left > o.acked) rp_left -= o.acked; else rp_left = 0;
        end else begin
          n_bad_dllp_in++;
        end
        o.outstanding = outstanding();
        if (o.dtype == DLLP_ACK) n_acks_in++; else n_naks_in++;
      end
      ap.write(o);
    end

    // ---- TLP DUT -> partner
    if (vif.lt_valid && vif.lt_ready) begin
      o = mk(OBS_LINK_TLP);
      o.seq       = vif.lt_seq;
      o.hdr       = vif.lt_hdr;
      o.data      = vif.lt_data;
      o.lcrc      = vif.lt_lcrc;
      o.t_present = cur_present;
      n_link_tlps++;
      ap.write(o);
    end

    // ---- DLLP DUT -> TB transmitter
    if (vif.do_valid) begin
      o = mk(OBS_DLLP_OUT);
      o.dtype = dllp_e'(vif.do_type);
      o.seq   = vif.do_seq;
      if (o.dtype == DLLP_NAK) n_naks_out++; else n_acks_out++;
      ap.write(o);
    end

    // ---- TL RX delivery
    if (vif.tl_rx_valid) begin
      o = mk(OBS_TL_RX);
      o.hdr  = vif.tl_rx_hdr;
      o.data = vif.tl_rx_data;
      n_rx_delivered++;
      ap.write(o);
    end

    // ---- TL TX
    if (vif.tl_tx_valid) begin
      if (!tl_busy) begin
        tl_busy   = 1;
        tl_wait   = 0;
        tl_reason = STARVE_NONE;
      end
      if (vif.tl_tx_ready) begin
        o = mk(OBS_TL_TX);
        o.hdr         = vif.tl_tx_hdr;
        o.data        = vif.tl_tx_data;
        o.wait_cycles = tl_wait;
        o.starve      = tl_reason;
        n_tl_tx++;
        tl_busy = 0;
        ap.write(o);
      end else begin
        tl_wait++;
        // credit starvation wins over other reasons once seen
        if (cs == STARVE_HDR || cs == STARVE_DATA) tl_reason = cs;
        else if (tl_reason == STARVE_NONE)        tl_reason = STARVE_OTHER;
      end
    end

    // ---- TLP TB transmitter -> DUT
    if (vif.lr_valid) begin
      o = mk(OBS_LR_TLP);
      o.seq    = vif.lr_seq;
      o.hdr    = vif.lr_hdr;
      o.data   = vif.lr_data;
      o.lcrc   = vif.lr_lcrc;
      o.crc_ok = (pcie_crc::lcrc(vif.lr_seq, vif.lr_hdr, vif.lr_data) == vif.lr_lcrc);
      n_rx_tlps++;
      if (!o.crc_ok) n_rx_bad++;
      ap.write(o);
    end
  endfunction
endclass
