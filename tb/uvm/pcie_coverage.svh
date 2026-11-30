// pcie_coverage.svh - functional coverage (closure target: 100% on every group).
//
// cg_replay : sampled at every replay start
//             cause (NAK / timer) x TL credit starvation at that moment
//             (none / header / data)    <- the "replay x timeout x credit" cross
//             cause x outstanding TLPs (1 / 2-3 / 4-7 / buffer full)
//             REPLAY_NUM rollover
// cg_tlp    : sampled at every TL TX handshake
//             why it waited (no wait / header credits / data credits / other)
//             x how long (0 / 1-3 / 4-15 / 16+ cycles), TLP length (1-4 DW),
//             12-bit sequence number wrap
// cg_dllp   : sampled at every ACK/NAK into the DUT
//             type x TLPs acknowledged (0 / 1 / 2-3 / 4-8), type x during a
//             replay, out-of-window ACK
// cg_rx     : sampled at every TLP the TB transmitter creates
//             injected error x previous injected error, and the DUT's
//             response type (ACK / NAK)

class pcie_coverage extends uvm_subscriber #(pcie_obs);
  `uvm_component_utils(pcie_coverage)

  // sampled fields
  bit          r_timeout, r_rollover;
  int unsigned r_out;
  starve_e     r_starve;
  int unsigned t_len, t_wait;
  starve_e     t_starve;
  bit          t_wrap;
  dllp_e       d_type;
  int unsigned d_acked;
  bit          d_replay, d_window;
  rx_err_e     x_err, x_prev;
  dllp_e       o_type;

  protected bit [11:0] last_new_seq = 12'hFFF;
  protected bit        seen_top;
  protected bit [11:0] tl_seq;           // seq the DUT will give the next TL TLP
  int unsigned n_wraps;
  int unsigned n_cause_starve[2][3];   // replays by cause x starvation state
  int unsigned n_cause_out[2][4];      // replays by cause x outstanding bin

  covergroup cg_replay;
    option.per_instance = 1;
    cp_cause: coverpoint r_timeout { bins nak = {0}; bins timer = {1}; }
    cp_starve: coverpoint r_starve {
      bins not_starved   = {STARVE_NONE};
      bins hdr_starved   = {STARVE_HDR};
      bins data_starved  = {STARVE_DATA};
    }
    cp_out: coverpoint r_out {
      bins one     = {1};
      bins two_3   = {[2:3]};
      bins four_7  = {[4:7]};
      bins full    = {8};
    }
    cp_rollover: coverpoint r_rollover { bins rolled = {1}; }
    x_cause_starve: cross cp_cause, cp_starve;
    x_cause_out:    cross cp_cause, cp_out;
  endgroup

  covergroup cg_tlp;
    option.per_instance = 1;
    cp_len: coverpoint t_len { bins dw1 = {1}; bins dw2 = {2}; bins dw3 = {3}; bins dw4 = {4}; }
    cp_starve: coverpoint t_starve {
      bins no_wait      = {STARVE_NONE};
      bins hdr_credits  = {STARVE_HDR};
      bins data_credits = {STARVE_DATA};
      bins other        = {STARVE_OTHER};    // replay in progress / buffer full / link busy
    }
    cp_wait: coverpoint t_wait {
      bins w0      = {0};
      bins w1_3    = {[1:3]};
      bins w4_15   = {[4:15]};
      bins w16_up  = {[16:$]};
    }
    cp_wrap: coverpoint t_wrap { bins seq_wrapped = {1}; }
    x_starve_wait: cross cp_starve, cp_wait {
      ignore_bins nowait_waited = binsof(cp_starve) intersect {STARVE_NONE} && binsof(cp_wait) intersect {[1:$]};
      ignore_bins waited_zero   = binsof(cp_starve) intersect {STARVE_HDR, STARVE_DATA, STARVE_OTHER} &&
                                  binsof(cp_wait) intersect {0};
    }
  endgroup

  covergroup cg_dllp;
    option.per_instance = 1;
    cp_type: coverpoint d_type { bins ack = {DLLP_ACK}; bins nak = {DLLP_NAK}; }
    cp_acked: coverpoint d_acked {
      bins none   = {0};
      bins one    = {1};
      bins two_3  = {[2:3]};
      bins four_8 = {[4:8]};
    }
    cp_replay: coverpoint d_replay { bins idle = {0}; bins replaying = {1}; }
    cp_window: coverpoint d_window { bins in_window = {1}; bins out_of_window = {0}; }
    x_type_acked:  cross cp_type, cp_acked;
    x_type_replay: cross cp_type, cp_replay;
  endgroup

  covergroup cg_rx;
    option.per_instance = 1;
    cp_err: coverpoint x_err {
      bins good = {RXE_NONE}; bins corrupt = {RXE_CORRUPT}; bins lost = {RXE_DROP}; bins dup = {RXE_DUP};
    }
    cp_prev: coverpoint x_prev {
      bins good = {RXE_NONE}; bins corrupt = {RXE_CORRUPT}; bins lost = {RXE_DROP}; bins dup = {RXE_DUP};
    }
    x_err_prev: cross cp_err, cp_prev;
  endgroup

  covergroup cg_rx_resp;
    option.per_instance = 1;
    cp_type: coverpoint o_type { bins ack = {DLLP_ACK}; bins nak = {DLLP_NAK}; }
  endgroup

  function new(string name, uvm_component parent);
    super.new(name, parent);
    cg_replay  = new();
    cg_tlp     = new();
    cg_dllp    = new();
    cg_rx      = new();
    cg_rx_resp = new();
    x_prev     = RXE_NONE;
  endfunction

  function void write(pcie_obs t);
    case (t.ev)
      OBS_REPLAY: begin
        r_timeout  = t.timeout;
        r_rollover = t.rollover;
        r_out      = t.outstanding;
        r_starve   = t.starve;
        cg_replay.sample();
        n_cause_starve[r_timeout][int'(r_starve) > 2 ? 0 : int'(r_starve)]++;
        n_cause_out[r_timeout][r_out <= 1 ? 0 : r_out <= 3 ? 1 : r_out <= 7 ? 2 : 3]++;
      end
      OBS_TL_TX: begin
        t_len    = tlp_len(t.hdr);
        t_wait   = t.wait_cycles;
        t_starve = t.starve;
        // the DUT numbers TLPs in TL order, so the TL TLP that gets seq 0 after 4095 is the wrap
        t_wrap   = seen_top && (tl_seq == 12'd0);
        if (tl_seq == 12'hFFF) seen_top = 1;
        if (t_wrap) begin n_wraps++; seen_top = 0; end
        tl_seq++;
        cg_tlp.sample();
      end
      OBS_DLLP_IN: if (t.dtype != DLLP_UPDFC) begin
        d_type   = t.dtype;
        d_acked  = t.acked;
        d_replay = t.during_replay;
        d_window = t.in_window;
        if (t.in_window) cg_dllp.sample();
        else begin
          // only the window coverpoint is meaningful for an out-of-window ACK
          d_acked = 0;
          cg_dllp.sample();
        end
      end
      OBS_RX_NEW: begin
        x_err = t.err;
        cg_rx.sample();
        x_prev = t.err;
      end
      OBS_DLLP_OUT: begin
        o_type = t.dtype;
        cg_rx_resp.sample();
      end
      default: ;
    endcase
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("COV", $sformatf("replay: cause %.1f starve %.1f out %.1f roll %.1f x_cause_starve %.1f x_cause_out %.1f",
              cg_replay.cp_cause.get_inst_coverage(), cg_replay.cp_starve.get_inst_coverage(),
              cg_replay.cp_out.get_inst_coverage(), cg_replay.cp_rollover.get_inst_coverage(),
              cg_replay.x_cause_starve.get_inst_coverage(), cg_replay.x_cause_out.get_inst_coverage()), UVM_LOW)
    `uvm_info("COV", $sformatf("replays nak: none/hdr/data %0d/%0d/%0d out 1/2-3/4-7/8 %0d/%0d/%0d/%0d | timer: none/hdr/data %0d/%0d/%0d out %0d/%0d/%0d/%0d",
              n_cause_starve[0][0], n_cause_starve[0][1], n_cause_starve[0][2],
              n_cause_out[0][0], n_cause_out[0][1], n_cause_out[0][2], n_cause_out[0][3],
              n_cause_starve[1][0], n_cause_starve[1][1], n_cause_starve[1][2],
              n_cause_out[1][0], n_cause_out[1][1], n_cause_out[1][2], n_cause_out[1][3]), UVM_LOW)
    `uvm_info("COV", $sformatf("tlp: len %.1f starve %.1f wait %.1f wrap %.1f x_starve_wait %.1f | dllp: type %.1f acked %.1f replay %.1f window %.1f x_acked %.1f x_replay %.1f",
              cg_tlp.cp_len.get_inst_coverage(), cg_tlp.cp_starve.get_inst_coverage(), cg_tlp.cp_wait.get_inst_coverage(),
              cg_tlp.cp_wrap.get_inst_coverage(), cg_tlp.x_starve_wait.get_inst_coverage(),
              cg_dllp.cp_type.get_inst_coverage(), cg_dllp.cp_acked.get_inst_coverage(), cg_dllp.cp_replay.get_inst_coverage(),
              cg_dllp.cp_window.get_inst_coverage(), cg_dllp.x_type_acked.get_inst_coverage(), cg_dllp.x_type_replay.get_inst_coverage()), UVM_LOW)
  endfunction

  function real cov_replay(); return cg_replay.get_inst_coverage(); endfunction
  function real cov_tlp();    return cg_tlp.get_inst_coverage();    endfunction
  function real cov_dllp();   return cg_dllp.get_inst_coverage();   endfunction
  function real cov_rx();
    return (cg_rx.get_inst_coverage() + cg_rx_resp.get_inst_coverage()) / 2.0;
  endfunction
endclass
