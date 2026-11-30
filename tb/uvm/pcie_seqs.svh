// pcie_seqs.svh - constrained-random sequences.

class pcie_tl_seq extends uvm_sequence #(pcie_tlp_item);
  `uvm_object_utils(pcie_tl_seq)
  int unsigned n_items = 1000;
  pcie_cfg     cfg;          // TLP length mode follows the current scenario
  function new(string name = "pcie_tl_seq");
    super.new(name);
  endfunction
  task body();
    repeat (n_items) begin
      pcie_tlp_item it = pcie_tlp_item::type_id::create("tlp");
      start_item(it);
      it.len_mode = cfg.len_mode;
      it.gap_mode = cfg.gap_mode;
      if (!it.randomize()) `uvm_fatal("RAND", "TLP randomize failed")
      finish_item(it);
    end
  endtask
endclass

class pcie_rx_seq extends uvm_sequence #(pcie_rx_item);
  `uvm_object_utils(pcie_rx_seq)
  int unsigned n_items = 1000;
  int unsigned err_pct = 15;
  function new(string name = "pcie_rx_seq");
    super.new(name);
  endfunction
  task body();
    repeat (n_items) begin
      pcie_rx_item it = pcie_rx_item::type_id::create("rx");
      start_item(it);
      it.err_pct = err_pct;
      if (!it.randomize()) `uvm_fatal("RAND", "RX randomize failed")
      finish_item(it);
    end
  endtask
endclass
