// pcie_types.svh - shared types: DLLP codes, the reference LCRC, sequence
// items, the observation record the monitor publishes, and the link-partner
// configuration object the tests use to steer error injection.

typedef enum bit [1:0] { DLLP_ACK = 2'd0, DLLP_NAK = 2'd1, DLLP_UPDFC = 2'd2 } dllp_e;
typedef enum int { RXE_NONE, RXE_CORRUPT, RXE_DROP, RXE_DUP } rx_err_e;
typedef enum int { STARVE_NONE, STARVE_HDR, STARVE_DATA, STARVE_OTHER } starve_e;

typedef enum int {
  OBS_REPLAY,          // DUT started a replay (cause, rollover, outstanding, starve)
  OBS_DLLP_ERR,        // DUT flagged an out-of-window ACK/NAK
  OBS_RX_BAD,          // DUT flagged a bad LCRC on receive
  OBS_DLLP_IN,         // partner -> DUT DLLP
  OBS_LINK_TLP,        // DUT -> partner TLP handshake
  OBS_DLLP_OUT,        // DUT -> TB transmitter ACK/NAK
  OBS_TL_RX,           // DUT delivered a TLP to the transaction layer
  OBS_TL_TX,           // transaction layer handed a TLP to the DUT
  OBS_LR_TLP,          // TB transmitter -> DUT TLP (as seen on the wire)
  OBS_PARTNER_DELIVER, // link partner accepted a TLP in order (end-to-end check)
  OBS_RX_NEW           // TB transmitter created a new RX TLP (with its injected error)
} obs_e;

// Reference LCRC: CRC-32, poly 0x04C11DB7, init all-ones, MSB first, inverted,
// over {4'b0, seq, hdr, data}. Table-driven, so it is a different
// implementation from both the RTL (bit-serial) and the SVA (byte loop).
class pcie_crc;
  static bit [31:0] tbl[256];
  static bit        ready = 0;

  static function void init();
    for (int i = 0; i < 256; i++) begin
      bit [31:0] c = i << 24;
      for (int j = 0; j < 8; j++) c = c[31] ? ((c << 1) ^ 32'h04C1_1DB7) : (c << 1);
      tbl[i] = c;
    end
    ready = 1;
  endfunction

  static function bit [31:0] lcrc(bit [11:0] seq, bit [31:0] hdr, bit [127:0] data);
    bit [175:0] v = {4'h0, seq, hdr, data};
    bit [31:0]  c = 32'hFFFF_FFFF;
    if (!ready) init();
    for (int k = 21; k >= 0; k--)
      c = (c << 8) ^ tbl[c[31:24] ^ v[k*8 +: 8]];
    return ~c;
  endfunction
endclass

function automatic int unsigned tlp_len(bit [31:0] hdr);
  return int'(hdr[1:0]) + 1;
endfunction

// ------------------------------------------------------------------ items
class pcie_tlp_item extends uvm_sequence_item;
  `uvm_object_utils(pcie_tlp_item)
  int unsigned      len_mode = 0;   // 0 any length, 1 short (1-2 DW), 2 long (3-4 DW)
  int unsigned      gap_mode = 0;   // 0 mostly back-to-back, 1 sparse (40-265 idle cycles)
  rand bit [1:0]    len_m1;
  rand bit [31:0]   hdr;
  rand bit [127:0]  data;
  rand int unsigned gap_sel;
  int unsigned      gap;

  constraint c_len {
    (len_mode == 1) -> len_m1 inside {[0:1]};
    (len_mode == 2) -> len_m1 inside {[2:3]};
  }
  constraint c_gap { gap_sel inside {[0:9]}; }

  function new(string name = "pcie_tlp_item");
    super.new(name);
  endfunction

  function void post_randomize();
    hdr[1:0] = len_m1;
    for (int i = len_m1 + 1; i < 4; i++) data[i*32 +: 32] = '0;
    // mostly back-to-back, sometimes 1-3 idle cycles
    if (gap_mode == 1)    gap = 40 + gap_sel * 25;
    else if (gap_sel < 6) gap = 0;
    else                  gap = gap_sel - 5;
  endfunction

  function string convert2string();
    return $sformatf("hdr=%08h len=%0d data=%032h", hdr, len_m1 + 1, data);
  endfunction
endclass

class pcie_rx_item extends uvm_sequence_item;
  `uvm_object_utils(pcie_rx_item)
  rand bit [1:0]    len_m1;
  rand bit [31:0]   hdr;
  rand bit [127:0]  data;
  rand int unsigned err_sel;
  rand int unsigned gap_sel;
  int unsigned      err_pct = 15;   // % of TLPs with an injected error
  rx_err_e          err;
  int unsigned      gap;

  constraint c_sel { err_sel inside {[0:999]}; gap_sel inside {[0:9]}; }

  function new(string name = "pcie_rx_item");
    super.new(name);
  endfunction

  function void post_randomize();
    int unsigned e = err_pct * 10;
    hdr[1:0] = len_m1;
    for (int i = len_m1 + 1; i < 4; i++) data[i*32 +: 32] = '0;
    if (err_sel >= e)              err = RXE_NONE;
    else if (err_sel < e * 4 / 10) err = RXE_CORRUPT;
    else if (err_sel < e * 7 / 10) err = RXE_DROP;
    else                           err = RXE_DUP;
    if (gap_sel < 7) gap = 0; else gap = gap_sel - 6;
  endfunction
endclass

// ------------------------------------------------------------------ observation
class pcie_obs extends uvm_object;
  `uvm_object_utils(pcie_obs)
  obs_e         ev;
  int unsigned  cyc;          // sample cycle (pcie_if.cyc)
  bit [11:0]    seq;
  bit [31:0]    hdr;
  bit [127:0]   data;
  bit [31:0]    lcrc;
  int unsigned  t_present;    // OBS_LINK_TLP: first cycle the beat was on the link
  dllp_e        dtype;
  bit [7:0]     hdr_fc;
  bit [11:0]    data_fc;
  bit           timeout;      // OBS_REPLAY: 1 = timer, 0 = NAK
  bit           rollover;     // OBS_REPLAY
  int unsigned  outstanding;  // OBS_REPLAY / OBS_DLLP_IN: TLPs not yet ACKed
  int unsigned  acked;        // OBS_DLLP_IN: TLPs this ACK/NAK acknowledged
  bit           in_window;    // OBS_DLLP_IN: AckNak_Seq_Num inside the window
  bit           during_replay;
  starve_e      starve;       // OBS_TL_TX: why the TLP waited; OBS_REPLAY: TL state
  int unsigned  wait_cycles;  // OBS_TL_TX
  bit           crc_ok;       // OBS_LR_TLP
  bit           is_new;       // OBS_LINK_TLP: first transmission
  rx_err_e      err;          // OBS_RX_NEW

  function new(string name = "pcie_obs");
    super.new(name);
  endfunction
endclass

// ------------------------------------------------------------------ partner config
// Probabilities are per mille. The test changes these between scenario phases.
class pcie_cfg extends uvm_object;
  `uvm_object_utils(pcie_cfg)
  string       scenario     = "nominal";
  int unsigned ready_pm     = 850;  // lt_ready high
  int unsigned ack_lat_max  = 12;   // partner ACK coalescing latency
  int unsigned nak_lat_max  = 0;    // partner NAK latency
  int unsigned corrupt_pm   = 20;   // partner treats a TLP as corrupted -> NAK
  int unsigned drop_pm      = 10;   // TLP lost on the wire
  int unsigned ack_drop_pm  = 20;   // ACK lost
  int unsigned nak_drop_pm  = 20;   // NAK lost
  int unsigned bad_ack_pm   = 0;    // send an ACK with an out-of-window seq
  int unsigned drain_min    = 0;    // partner RX buffer drain time (cycles)
  int unsigned drain_max    = 4;
  int unsigned len_mode     = 0;    // TL TX TLP lengths (see pcie_tlp_item)
  int unsigned gap_mode     = 0;    // TL TX idle gaps (see pcie_tlp_item)
  int unsigned h_cap        = 12;   // partner RX buffer: header credits
  int unsigned d_cap        = 32;   //                    data credits (DW)

  function new(string name = "pcie_cfg");
    super.new(name);
  endfunction

  function void set_nominal();
    scenario = "nominal"; ready_pm = 850; ack_lat_max = 12; corrupt_pm = 20; drop_pm = 10;
    ack_drop_pm = 20; nak_drop_pm = 20; bad_ack_pm = 0; drain_min = 0; drain_max = 4; len_mode = 0;
    gap_mode = 0; nak_lat_max = 0;
  endfunction
endclass
