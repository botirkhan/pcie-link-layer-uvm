// pcie_drivers.svh - the three active pieces of the testbench.
//
// pcie_tl_driver  : transaction layer, pushes TLPs into TL TX (valid/ready)
// pcie_partner    : reactive link partner (the "other end of the link"). It is
//                   a real PCIe-style receiver: checks LCRC + sequence numbers,
//                   coalesces ACKs, sends NAKs (NAK_SCHEDULED rules), owns a
//                   finite receive buffer and returns credits with UpdateFC.
//                   Error injection (all from pcie_cfg): lost TLPs, TLPs it
//                   pretends were corrupted, lost ACKs/NAKs, out-of-window
//                   ACKs, link back-pressure, slow buffer drain.
// pcie_rx_driver  : TB transmitter into the DUT receiver. Assigns sequence
//                   numbers and LCRCs, keeps its own replay queue (go-back-N on
//                   NAK or on its own timeout), and injects corrupted, lost and
//                   duplicate TLPs.

typedef uvm_sequencer #(pcie_tlp_item) pcie_tl_sequencer;
typedef uvm_sequencer #(pcie_rx_item)  pcie_rx_sequencer;

// =====================================================================
class pcie_tl_driver extends uvm_driver #(pcie_tlp_item);
  `uvm_component_utils(pcie_tl_driver)
  virtual pcie_if vif;
  int unsigned n_driven, n_timeouts;
  int unsigned stall_limit = 20000;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "pcie_if not set")
  endfunction

  task run_phase(uvm_phase phase);
    pcie_tlp_item it;
    wait (vif.rst_n === 1'b1);
    forever begin
      seq_item_port.get_next_item(it);
      if (it.gap > 0) begin
        vif.tl_tx_valid <= 1'b0;
        repeat (it.gap) @(posedge vif.clk);
      end
      vif.tl_tx_valid <= 1'b1;
      vif.tl_tx_hdr   <= it.hdr;
      vif.tl_tx_data  <= it.data;
      begin
        int unsigned w = 0;
        bit          done = 0;
        while (!done) begin
          @(posedge vif.clk);
          if (vif.tl_tx_ready === 1'b1) done = 1;
          else if (++w >= stall_limit) begin
            `uvm_error("TL_TIMEOUT", $sformatf("TL TX TLP not accepted after %0d cycles", w))
            n_timeouts++;
            done = 1;
          end
        end
      end
      n_driven++;
      vif.tl_tx_valid <= 1'b0;    // overridden in this time step if the next TLP is back-to-back
      seq_item_port.item_done();
    end
  endtask
endclass

// =====================================================================
class pcie_partner extends uvm_component;
  `uvm_component_utils(pcie_partner)
  uvm_analysis_port #(pcie_obs) ap;    // in-order accepted TLPs
  virtual pcie_if vif;
  pcie_cfg        cfg;

  typedef struct { int unsigned release_cyc; int unsigned len; } rxbuf_t;

  protected bit [11:0]  nrs;            // NEXT_RCV_SEQ
  protected bit         nak_sched, nak_pend, ack_pend;
  protected int unsigned ack_due, nak_due;
  protected rxbuf_t     rxbuf[$];
  protected bit [7:0]   cl_h;           // credit limits to advertise
  protected bit [11:0]  cl_d;
  protected bit         fc_dirty, fc_sent;
  protected int unsigned init_at;
  int unsigned          occ_h, occ_d, max_occ_h, max_occ_d;
  int unsigned n_accepted, n_dup, n_ahead, n_lost, n_corrupt_inj, n_bad_lcrc,
               n_acks, n_naks, n_acks_lost, n_naks_lost, n_updfc, n_bad_acks;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    ap = new("ap", this);
  endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "pcie_if not set")
    if (!uvm_config_db#(pcie_cfg)::get(this, "", "cfg", cfg))
      `uvm_fatal("NOCFG", "pcie_cfg not set")
  endfunction

  protected function bit chance(int unsigned pm);
    return ($urandom_range(999, 0) < pm);
  endfunction

  protected function void schedule_ack();
    if (!ack_pend) begin
      ack_pend = 1;
      ack_due  = vif.cyc + $urandom_range(cfg.ack_lat_max, 0);
    end
  endfunction

  protected function void receive(bit [11:0] seq, bit [31:0] hdr, bit [127:0] data, bit [31:0] lcrc);
    bit [11:0] sdist;
    if (chance(cfg.drop_pm)) begin n_lost++; return; end
    if (lcrc != pcie_crc::lcrc(seq, hdr, data)) n_bad_lcrc++;   // DUT bug; the scoreboard flags it
    if (lcrc != pcie_crc::lcrc(seq, hdr, data) || chance(cfg.corrupt_pm)) begin
      if (lcrc == pcie_crc::lcrc(seq, hdr, data)) n_corrupt_inj++;
      if (!nak_sched) begin nak_pend = 1; nak_sched = 1; nak_due = vif.cyc + $urandom_range(cfg.nak_lat_max, 0); end
      return;
    end
    sdist = seq - nrs;
    if (sdist == 0) begin
      pcie_obs o = pcie_obs::type_id::create("deliver");
      o.ev = OBS_PARTNER_DELIVER; o.cyc = vif.cyc; o.seq = seq; o.hdr = hdr; o.data = data;
      ap.write(o);
      n_accepted++;
      nrs++;
      nak_sched = 0;
      rxbuf.push_back('{release_cyc: vif.cyc + $urandom_range(cfg.drain_max, cfg.drain_min),
                        len: tlp_len(hdr)});
      occ_h += 1;
      occ_d += tlp_len(hdr);
      if (occ_h > max_occ_h) max_occ_h = occ_h;
      if (occ_d > max_occ_d) max_occ_d = occ_d;
      if (occ_h > cfg.h_cap || occ_d > cfg.d_cap)
        `uvm_error("RX_OVERFLOW", $sformatf("partner receive buffer overflow: %0d hdr / %0d DW (cap %0d / %0d)",
                                            occ_h, occ_d, cfg.h_cap, cfg.d_cap))
      schedule_ack();
    end else if (sdist[11]) begin
      n_dup++;
      schedule_ack();
    end else begin
      n_ahead++;
      if (!nak_sched) begin nak_pend = 1; nak_sched = 1; nak_due = vif.cyc + $urandom_range(cfg.nak_lat_max, 0); end
    end
  endfunction

  task run_phase(uvm_phase phase);
    cl_h = cfg.h_cap;
    cl_d = cfg.d_cap;
    wait (vif.rst_n === 1'b1);
    init_at = vif.cyc + $urandom_range(20, 5);
    forever begin
      bit        send = 0;
      dllp_e     t    = DLLP_ACK;
      bit [11:0] s    = '0;
      @(posedge vif.clk);

      if (vif.lt_valid && vif.lt_ready) receive(vif.lt_seq, vif.lt_hdr, vif.lt_data, vif.lt_lcrc);

      // the transaction layer drains the receive buffer; credits go back
      while (rxbuf.size() > 0 && rxbuf[0].release_cyc <= vif.cyc) begin
        rxbuf_t e = rxbuf.pop_front();
        cl_h  += 8'd1;
        cl_d  += e.len[11:0];
        occ_h -= 1;
        occ_d -= e.len;
        fc_dirty = 1;
      end

      // one DLLP per cycle: NAK > ACK > out-of-window ACK > UpdateFC
      if (nak_pend && vif.cyc >= nak_due) begin
        nak_pend = 0;
        ack_pend = 0;               // the NAK acknowledges NRS-1 as well
        if (chance(cfg.nak_drop_pm)) n_naks_lost++;
        else begin send = 1; t = DLLP_NAK; s = nrs - 12'd1; n_naks++; end
      end else if (ack_pend && vif.cyc >= ack_due) begin
        ack_pend = 0;
        if (chance(cfg.ack_drop_pm)) n_acks_lost++;
        else begin send = 1; t = DLLP_ACK; s = nrs - 12'd1; n_acks++; end
      end else if (fc_sent && cfg.bad_ack_pm > 0 && chance(cfg.bad_ack_pm)) begin
        send = 1; t = DLLP_ACK; s = $urandom_range(1500, 600); s = s + nrs; n_bad_acks++;
      end else if ((fc_dirty && fc_sent) || (!fc_sent && vif.cyc >= init_at)) begin
        send = 1; t = DLLP_UPDFC; fc_dirty = 0; fc_sent = 1; n_updfc++;
      end

      vif.di_valid   <= send;
      vif.di_type    <= t;
      vif.di_seq     <= s;
      vif.di_hdr_fc  <= cl_h;
      vif.di_data_fc <= cl_d;
      vif.lt_ready   <= chance(cfg.ready_pm);
    end
  endtask
endclass

// =====================================================================
class pcie_rx_driver extends uvm_driver #(pcie_rx_item);
  `uvm_component_utils(pcie_rx_driver)
  uvm_analysis_port #(pcie_obs) ap;    // new TLPs with their injected error
  virtual pcie_if vif;

  typedef struct { bit [11:0] seq; bit [31:0] hdr; bit [127:0] data; } ent_t;

  int unsigned  rx_timeout = 300;      // replay if no ACK progress for this long
  protected ent_t q[$];                // sent, not yet acknowledged (oldest first)
  protected int   rs_idx = -1;         // next entry to resend (go-back-N), -1 = none
  protected bit   dup_pend;
  protected ent_t dup_ent;
  protected bit [11:0] nts;
  protected int unsigned last_prog, gap_left;
  int unsigned  n_new, n_sent, n_resent, n_corrupt, n_drop, n_dup, n_tmo, n_nak_rx;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    ap = new("ap", this);
  endfunction

  function void build_phase(uvm_phase phase);
    if (!uvm_config_db#(virtual pcie_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "pcie_if not set")
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("RXDRV", $sformatf("q=%0d first=%0d rs_idx=%0d nts=%0d sent=%0d resent=%0d tmo=%0d naks=%0d",
              q.size(), q.size() ? q[0].seq : 0, rs_idx, nts, n_sent, n_resent, n_tmo, n_nak_rx), UVM_LOW)
  endfunction

  function bit idle();
    return q.size() == 0 && !dup_pend;
  endfunction

  // drop every queued TLP with seq <= s (mod 4096)
  protected function void purge(bit [11:0] s);
    bit more = 1;
    while (more && q.size() > 0) begin
      bit [11:0] head, dd;
      head = q[0].seq;
      dd   = s - head;
      if (dd < 12'd2048) begin
        void'(q.pop_front());
        if (rs_idx > 0) rs_idx--;
        last_prog = vif.cyc;
      end else begin
        more = 0;
      end
    end
  endfunction

  protected task drive(ent_t e, bit corrupt);
    bit [127:0] d = e.data;
    if (corrupt) d[$urandom_range(127, 0)] ^= 1'b1;   // payload flipped, LCRC of the original
    vif.lr_valid <= 1'b1;
    vif.lr_seq   <= e.seq;
    vif.lr_hdr   <= e.hdr;
    vif.lr_data  <= d;
    vif.lr_lcrc  <= pcie_crc::lcrc(e.seq, e.hdr, e.data);
    n_sent++;
  endtask

  task run_phase(uvm_phase phase);
    pcie_rx_item it;
    wait (vif.rst_n === 1'b1);
    last_prog = vif.cyc;
    forever begin
      @(posedge vif.clk);
      vif.lr_valid <= 1'b0;

      // ACK/NAK from the DUT receiver
      if (vif.do_valid) begin
        bit [11:0] s;
        s = vif.do_seq;
        purge(s);
        if (rs_idx >= q.size()) rs_idx = -1;
        if (vif.do_type == DLLP_NAK) begin
          n_nak_rx++;
          if (q.size() > 0) rs_idx = 0;
        end
      end
      if (q.size() > 0 && rs_idx < 0 && vif.cyc - last_prog > rx_timeout) begin
        rs_idx = 0;
        last_prog = vif.cyc;
        n_tmo++;
      end

      if (gap_left > 0) begin
        gap_left--;
      end else if (dup_pend) begin
        dup_pend = 0;
        drive(dup_ent, 0);
      end else if (rs_idx >= 0) begin
        drive(q[rs_idx], 0);
        n_resent++;
        rs_idx++;
        if (rs_idx >= q.size()) rs_idx = -1;
      end else begin
        seq_item_port.try_next_item(it);
        if (it != null) begin
          ent_t    e;
          pcie_obs o = pcie_obs::type_id::create("rxnew");
          e.seq = nts; e.hdr = it.hdr; e.data = it.data;
          nts++;
          q.push_back(e);
          n_new++;
          o.ev = OBS_RX_NEW; o.cyc = vif.cyc; o.seq = e.seq; o.hdr = e.hdr; o.data = e.data; o.err = it.err;
          ap.write(o);
          case (it.err)
            RXE_CORRUPT: begin drive(e, 1); n_corrupt++; end
            RXE_DROP:    n_drop++;
            RXE_DUP:     begin drive(e, 0); dup_pend = 1; dup_ent = e; n_dup++; end
            default:     drive(e, 0);
          endcase
          gap_left = it.gap;
          seq_item_port.item_done();
        end
      end
    end
  endtask
endclass
