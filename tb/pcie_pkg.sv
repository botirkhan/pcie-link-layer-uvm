// pcie_pkg.sv - UVM environment for the PCIe-style data link layer.
`timescale 1ns/1ps
package pcie_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  `include "pcie_types.svh"
  `include "pcie_drivers.svh"
  `include "pcie_monitor.svh"
  `include "pcie_scoreboard.svh"
  `include "pcie_coverage.svh"
  `include "pcie_env.svh"
  `include "pcie_seqs.svh"
  `include "pcie_tests.svh"
endpackage
