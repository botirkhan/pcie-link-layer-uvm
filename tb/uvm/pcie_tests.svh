// pcie_tests.svh - tests.
//
// pcie_full_test (default): TL TX traffic and RX traffic run at the same
//   time while a scenario thread switches the link partner between 14
//   scenarios (every scenario at least once, in a seed-dependent order, then
//   random picks): nominal, NAK storm, ACK loss, header / data credit
//   starvation (alone, with NAKs, with ACK loss), ACK/NAK blackout (forces
//   REPLAY_NUM rollover), out-of-window ACKs, heavy back-pressure, sparse
//   traffic with ACK loss, slow NAKs.
//   Then all error injection is switched off and the test waits for both
//   directions to drain.
//   Fails on any UVM error (scoreboard, SVA, partner overflow, timeouts), if
//   the link does not drain, or if any covergroup is below +COV_TARGET.
//
// Plusargs: +NUM_TLP=n (TL TX TLPs), +NUM_RX=n (RX TLPs), +COV_TARGET=pct,
//           +SEED=n (echoed), +SEG=cycles (scenario length)

class pcie_base_test extends uvm_test;
  `uvm_component_utils(pcie_base_test)

  pcie_env        env;
  pcie_cfg        cfg;
  virtual pcie_if vif;
  int unsigned    num_tlp    = 5000;
  int unsigned    num_rx     = 5000;
  real            cov_target = 100.0;
  int unsigned    seg        = 400;
  int unsigned    seed;
  int unsigned    scen_count[14];
  bit             drained, hung;
  int unsigned    hang_limit = 5000;
  string          scen_names[14] = '{"nominal", "nak_storm", "ack_loss", "hdr_starve", "data_starve",
                                     "hdr_starve_nak", "data_starve_nak", "hdr_starve_ackloss",
                                     "data_starve_ackloss", "blackout", "bad_ack", "backpressure",
                                     "sparse_ackloss", "slow_nak"};

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    void'($value$plusargs("NUM_TLP=%d", num_tlp));
    void'($value$plusargs("NUM_RX=%d", num_rx));
    void'($value$plusargs("COV_TARGET=%f", cov_target));
    void'($value$plusargs("SEED=%d", seed));
    void'($value$plusargs("SEG=%d", seg));
    cfg = pcie_cfg::type_id::create("cfg");
    uvm_config_db#(pcie_cfg)::set(this, "*", "cfg", cfg);
    env = pcie_env::type_id::create("env", this);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "pcie_if not set")
  endfunction

  // apply scenario k; returns its length in cycles
  function int unsigned apply_scenario(int unsigned k);
    cfg.set_nominal();
    cfg.scenario = scen_names[k];
    case (k)
      1:  begin cfg.corrupt_pm = 120; cfg.drop_pm = 30; end
      2:  begin cfg.ack_drop_pm = 500; cfg.nak_drop_pm = 500; end
      3:  begin cfg.len_mode = 1; cfg.drain_min = 30; cfg.drain_max = 90; end
      4:  begin cfg.len_mode = 2; cfg.drain_min = 30; cfg.drain_max = 90; end
      5:  begin cfg.len_mode = 1; cfg.drain_min = 30; cfg.drain_max = 90; cfg.corrupt_pm = 120; end
      6:  begin cfg.len_mode = 2; cfg.drain_min = 30; cfg.drain_max = 90; cfg.corrupt_pm = 120; end
      7:  begin cfg.len_mode = 1; cfg.drain_min = 120; cfg.drain_max = 300; cfg.ack_drop_pm = 600; cfg.nak_drop_pm = 600; end
      8:  begin cfg.len_mode = 2; cfg.drain_min = 120; cfg.drain_max = 300; cfg.ack_drop_pm = 600; cfg.nak_drop_pm = 600; end
      9:  begin cfg.ack_drop_pm = 1000; cfg.nak_drop_pm = 1000; cfg.corrupt_pm = 0; cfg.drop_pm = 0; end
      10: begin cfg.bad_ack_pm = 15; end
      11: begin cfg.ready_pm = 400; cfg.ack_lat_max = 30; end
      12: begin cfg.gap_mode = 1; cfg.ack_drop_pm = 600; cfg.nak_drop_pm = 600; end
      13: begin cfg.nak_lat_max = 30; cfg.ack_lat_max = 24; cfg.corrupt_pm = 80; cfg.ack_drop_pm = 200; cfg.len_mode = 1; end
      default: ;
    endcase
    scen_count[k]++;
    `uvm_info("SCEN", $sformatf("cycle %0d: scenario %s", vif.cyc, cfg.scenario), UVM_MEDIUM)
    if (k == 9)           return 750;       // blackout: long enough for 4+ timer replays
    if (k == 12)          return 4 * seg;   // sparse traffic
    if (k == 7 || k == 8) return 3 * seg;   // starvation + ACK loss: slow to build up
    return seg;
  endfunction

  task run_phase(uvm_phase phase);
    pcie_tl_seq tls;
    pcie_rx_seq rxs;
    bit         tl_done = 0, rx_done = 0;

    phase.raise_objection(this);
    wait (vif.rst_n === 1'b1);
    repeat (2) @(posedge vif.clk);

    tls = pcie_tl_seq::type_id::create("tls");
    tls.n_items = num_tlp;
    tls.cfg     = cfg;
    rxs = pcie_rx_seq::type_id::create("rxs");
    rxs.n_items = num_rx;

    fork
      begin : traffic
    fork
      begin tls.start(env.tl.sqr); tl_done = 1; end
      begin rxs.start(env.rx.sqr); rx_done = 1; end
      begin
        int unsigned order[14];
        int unsigned i = 0;
        foreach (order[k]) order[k] = k;
        order.shuffle();
        while (!(tl_done && rx_done)) begin
          int unsigned k   = (i < 14) ? order[i] : $urandom_range(13, 0);
          int unsigned len = apply_scenario(k);
          i++;
          for (int unsigned c = 0; c < len && !(tl_done && rx_done); c++) @(posedge vif.clk);
        end
      end
    join
      end
      // watchdog: a direction with work pending that makes no progress for
      // hang_limit cycles ends the test (a deadlocked DUT would otherwise run forever)
      begin : watchdog
        int unsigned tx_last = 0, rx_last = 0, tx_idle = 0, rx_idle = 0;
        while (!hung) begin
          @(posedge vif.clk);
          if (env.partner.n_accepted != tx_last || (env.sb.tx_quiet() && !vif.tl_tx_valid)) begin
            tx_last = env.partner.n_accepted; tx_idle = 0;
          end else tx_idle++;
          if (env.mon.n_rx_delivered != rx_last || env.sb.rx_quiet()) begin
            rx_last = env.mon.n_rx_delivered; rx_idle = 0;
          end else rx_idle++;
          if (tx_idle >= hang_limit || rx_idle >= hang_limit) hung = 1;
        end
        if (tx_idle >= hang_limit)
          `uvm_error("HANG", $sformatf("no TX progress for %0d cycles (cycle %0d)", hang_limit, vif.cyc))
        else
          `uvm_error("HANG", $sformatf("no RX progress for %0d cycles (cycle %0d)", hang_limit, vif.cyc))
      end
    join_any
    disable fork;
    if (hung) begin
      repeat (10) @(posedge vif.clk);
      phase.drop_objection(this);
      return;
    end

    // no more error injection: everything must drain
    cfg.set_nominal();
    cfg.scenario = "drain";
    cfg.corrupt_pm = 0; cfg.drop_pm = 0; cfg.ack_drop_pm = 0; cfg.nak_drop_pm = 0;
    begin
      int unsigned c = 0;
      while (!(env.sb.tx_quiet() && env.sb.rx_quiet() && env.rx.drv.idle()) && c < 8000) begin
        @(posedge vif.clk);
        c++;
      end
      drained = env.sb.tx_quiet() && env.sb.rx_quiet();
      if (!drained) `uvm_error("DRAIN", "link did not drain within 8000 cycles after traffic ended")
    end
    repeat (50) @(posedge vif.clk);
    phase.drop_objection(this);
  endtask

  function void report_phase(uvm_phase phase);
    uvm_report_server rs = uvm_report_server::get_server();
    int unsigned errs = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);
    real c_rp = env.cov.cov_replay();
    real c_tl = env.cov.cov_tlp();
    real c_dl = env.cov.cov_dllp();
    real c_rx = env.cov.cov_rx();
    real c_min = c_rp;
    int unsigned sva = pcie_sva_pkg::fail_count;
    string sva_rules = "", scen = "";
    bit pass;

    if (c_tl < c_min) c_min = c_tl;
    if (c_dl < c_min) c_min = c_dl;
    if (c_rx < c_min) c_min = c_rx;
    if (c_min < cov_target) begin
      `uvm_error("COV", $sformatf("coverage below %.1f%%: replay=%.2f tlp=%.2f dllp=%.2f rx=%.2f",
                                  cov_target, c_rp, c_tl, c_dl, c_rx))
      errs++;
    end
    foreach (pcie_sva_pkg::fail_by_rule[r])
      sva_rules = {sva_rules, $sformatf("%s:%0d ", r, pcie_sva_pkg::fail_by_rule[r])};
    foreach (scen_count[k]) scen = {scen, $sformatf("%s:%0d ", scen_names[k], scen_count[k])};

    pass = (errs == 0);
    $display("PCIE_RESULT test=%s seed=%0d cycles=%0d tlps=%0d link_tlps=%0d retx=%0d replays=%0d nak_replays=%0d tmo_replays=%0d rollovers=%0d acks_in=%0d naks_in=%0d bad_dllp=%0d updfc=%0d partner_ok=%0d partner_lost=%0d partner_nak_inj=%0d rx_tlps=%0d rx_sent=%0d rx_delivered=%0d rx_corrupt=%0d rx_drop=%0d rx_dup=%0d rx_acks=%0d rx_naks=%0d starve_hdr_cyc=%0d starve_data_cyc=%0d checks=%0d sb_mismatch=%0d credit_checks=%0d sva_fail=%0d timeouts=%0d uvm_errors=%0d cov_replay=%.2f cov_tlp=%.2f cov_dllp=%.2f cov_rx=%.2f wraps=%0d status=%s",
             get_type_name(), seed, env.mon.n_cycles, env.mon.n_tl_tx, env.mon.n_link_tlps, env.sb.n_retx,
             env.mon.n_replays, env.mon.n_nak_replays, env.mon.n_tmo_replays, env.mon.n_rollovers,
             env.mon.n_acks_in, env.mon.n_naks_in, env.mon.n_bad_dllp_in, env.mon.n_updfc_in,
             env.partner.n_accepted, env.partner.n_lost, env.partner.n_corrupt_inj,
             env.rx.drv.n_new, env.rx.drv.n_sent, env.mon.n_rx_delivered, env.rx.drv.n_corrupt,
             env.rx.drv.n_drop, env.rx.drv.n_dup, env.mon.n_acks_out, env.mon.n_naks_out,
             env.mon.n_starve_hdr_cycles, env.mon.n_starve_data_cycles,
             env.sb.n_checks, env.sb.n_mismatch, env.sb.n_credit_checks, sva, env.tl.drv.n_timeouts, errs,
             c_rp, c_tl, c_dl, c_rx, env.cov.n_wraps, pass ? "PASS" : "FAIL");
    if (sva_rules != "") $display("PCIE_SVA %s", sva_rules);
    $display("PCIE_SCEN %s", scen);
    if (pass) $display("*** TEST PASSED ***");
    else      $display("*** TEST FAILED ***");
  endfunction
endclass

class pcie_full_test extends pcie_base_test;
  `uvm_component_utils(pcie_full_test)
  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction
endclass
