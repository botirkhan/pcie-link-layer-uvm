// pcie_env.svh - agents and environment.
//
//   tl_agent  : TL TX sequencer + driver            (transaction layer, active)
//   rx_agent  : RX sequencer + TB transmitter       (drives the DUT receiver)
//   partner   : reactive link partner               (receives DUT TX, sends DLLPs)
//   monitor   : passive, every port
//   sb, cov   : scoreboard and coverage, fed by the monitor, the partner and
//               the TB transmitter

class pcie_tl_agent extends uvm_agent;
  `uvm_component_utils(pcie_tl_agent)
  pcie_tl_sequencer sqr;
  pcie_tl_driver    drv;
  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction
  function void build_phase(uvm_phase phase);
    sqr = pcie_tl_sequencer::type_id::create("sqr", this);
    drv = pcie_tl_driver::type_id::create("drv", this);
  endfunction
  function void connect_phase(uvm_phase phase);
    drv.seq_item_port.connect(sqr.seq_item_export);
  endfunction
endclass

class pcie_rx_agent extends uvm_agent;
  `uvm_component_utils(pcie_rx_agent)
  pcie_rx_sequencer sqr;
  pcie_rx_driver    drv;
  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction
  function void build_phase(uvm_phase phase);
    sqr = pcie_rx_sequencer::type_id::create("sqr", this);
    drv = pcie_rx_driver::type_id::create("drv", this);
  endfunction
  function void connect_phase(uvm_phase phase);
    drv.seq_item_port.connect(sqr.seq_item_export);
  endfunction
endclass

class pcie_env extends uvm_env;
  `uvm_component_utils(pcie_env)
  pcie_tl_agent   tl;
  pcie_rx_agent   rx;
  pcie_partner    partner;
  pcie_monitor    mon;
  pcie_scoreboard sb;
  pcie_coverage   cov;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    tl      = pcie_tl_agent::type_id::create("tl", this);
    rx      = pcie_rx_agent::type_id::create("rx", this);
    partner = pcie_partner::type_id::create("partner", this);
    mon     = pcie_monitor::type_id::create("mon", this);
    sb      = pcie_scoreboard::type_id::create("sb", this);
    cov     = pcie_coverage::type_id::create("cov", this);
  endfunction

  function void connect_phase(uvm_phase phase);
    mon.ap.connect(sb.imp);
    mon.ap.connect(cov.analysis_export);
    partner.ap.connect(sb.imp);
    rx.drv.ap.connect(sb.imp);
    rx.drv.ap.connect(cov.analysis_export);
  endfunction
endclass
