# PCIe-Style Data Link Layer: UVM + SVA Verification

[![ci](https://github.com/botirkhan/pcie-link-layer-uvm/actions/workflows/ci.yml/badge.svg)](https://github.com/botirkhan/pcie-link-layer-uvm/actions/workflows/ci.yml)

This repo has a simplified **PCIe data link layer** (`rtl/pcie_dll.sv`) and a **UVM** environment that verifies it end to end. The DLL implements:

- TLP **sequence numbers** (12-bit, with wrap) and a 32-bit **LCRC**
- an 8-entry **replay buffer** purged by **ACK/NAK** DLLPs
- a **replay timer** and the **REPLAY_NUM** rollover
- **credit-based flow control** (header + data credits, InitFC/UpdateFC)
- a receiver that checks LCRC and sequence numbers and sends coalesced ACKs and NAKs

The testbench has a reactive **link partner** that injects errors (corrupted and lost TLPs, lost ACKs and NAKs, out-of-window ACKs, slow credit return, back-pressure) and a **TB transmitter** that injects corrupted, lost and duplicate TLPs into the DUT receiver. A black-box **scoreboard**, **SVA** checkers bound into the DUT, and **covergroups** crossing *replay cause × timeout × credit starvation* judge the result. Eight deliberately injected RTL bugs show that the checks catch real problems.

Start here: [mini-spec](docs/spec.md) · [test plan](docs/test_plan.md) · [per-seed results](docs/test_results.md) · [mutation results](docs/mutation_results.md)

## Results

Vivado xsim 2026.1, UVM 1.2. Each seed sends 5,000 TLPs through the transmitter and 5,000 TLPs into the receiver while the partner cycles through 14 error and back-pressure scenarios.

| | |
|---|---|
| Seeds passing | **12 / 12** |
| Scoreboard checks | **448,556**, 0 mismatches |
| Assertion failures | 0 |
| TX TLPs end to end | 60,000 (78,683 link transmissions incl. 18,683 retransmissions) |
| Replays | **4,875**: 2,879 NAK-triggered, 1,996 timer-triggered, 126 REPLAY_NUM rollovers |
| ACK/NAK DLLPs into the DUT | 16,179 ACKs, 2,942 NAKs, 374 out-of-window (all flagged and ignored) |
| RX TLPs delivered | **60,000** in order, from 69,788 transmissions (3,545 corrupted, 2,612 lost, 2,699 duplicated) |
| Credit-starved cycles | 98,142 header-starved, 129,868 data-starved |
| Functional coverage | **100%** on every seed, all four covergroups (cg_replay, cg_tlp, cg_dllp, cg_rx) |
| Injected bugs caught | **8 / 8**, each on 2/2 seeds |
| Simulation speed | 637,667 cycles simulated, 4,989–12,545 cycles/s per seed (xsim wall clock, including start-up) |

### Mutation testing

Each bug is compiled in with `-d BUG_...` and run on 2 seeds of 2,000 TLPs each way ([details](docs/mutation_results.md)).

| Injected bug | What it breaks | Killed | Caught by | Assertions that fired |
|---|---|:-:|---|---|
| `BUG_LCRC_NO_SEQ` | TX LCRC computed without the sequence number | 2/2 | scoreboard S1, SVA, hang/drain check | L3_lcrc |
| `BUG_REPLAY_SKIP` | replay starts one entry after the oldest unACKed TLP (seq off-by-one) | 2/2 | scoreboard S4, SVA, hang/drain check | R2_replay_oldest |
| `BUG_PURGE_OFF_BY_ONE` | an ACK purges one replay-buffer entry fewer than it acknowledges | 2/2 | scoreboard S3/S4/S5, SVA, hang/drain check | B1_occupancy |
| `BUG_TIMER_NO_RESET` | replay timer not reset by an ACK that makes forward progress | 2/2 | scoreboard S6, SVA | T1_timer_reset |
| `BUG_NAK_IGNORED` | NAK purges the buffer but never starts a replay | 2/2 | scoreboard S5, SVA | R1_nak_replays |
| `BUG_CREDIT_OFF_BY_ONE` | data-credit gate lets a TLP go out one DW over the limit | 2/2 | scoreboard S8, SVA, partner overflow | B2_credits |
| `BUG_RX_LCRC_IGNORED` | receiver does not check the LCRC (corrupted TLPs delivered) | 2/2 | scoreboard S11/S14, SVA | X1_rx_only_good, X2_bad_lcrc_flag |
| `BUG_RX_DUP_DELIVER` | receiver delivers duplicate (already received) TLPs | 2/2 | scoreboard S11/S12, SVA, hang/drain check | X1_rx_only_good |

Two of these bugs show why the end-to-end check alone is not enough. With `BUG_NAK_IGNORED`, every TLP still arrives, because the replay timer eventually recovers the link. With `BUG_TIMER_NO_RESET`, the link also keeps working; it only makes spurious replays. The scoreboard's NAK-to-replay latency check (S5) and timer-window check (S6), plus SVA R1 and T1, are what catch them.

## The design

See [docs/spec.md](docs/spec.md) for the full rules. Parameters: `RB_DEPTH=8`, `REPLAY_TIMEOUT=128` cycles, `ACK_LATENCY=6` cycles.

```
              transmit                                             receive
 TL TX ──► seq# + LCRC ──► replay buffer (8) ──► link TX   link RX ──► LCRC / seq check ──► TL RX
              ▲   credit gate      ▲  purge / replay                     │  NEXT_RCV_SEQ
              │   (CL vs CC)       │                                     ▼
          UpdateFC ◄───────── ACK / NAK DLLPs in            ACK / NAK DLLPs out (coalesced)
                                   │
                         replay timer, REPLAY_NUM
```

## The testbench

| Piece | File | What it does |
|---|---|---|
| TL driver | `tb/uvm/pcie_drivers.svh` | pushes constrained-random TLPs (1–4 DW, scenario-controlled length and gaps) into TL TX |
| Link partner | `tb/uvm/pcie_drivers.svh` | reactive PCIe-style receiver: LCRC and seq checks, coalesced ACKs, NAK_SCHEDULED rules, 12-header / 32-DW receive buffer that drains at a scenario-controlled rate and returns credits with UpdateFC; injects lost and corrupted TLPs, lost ACKs and NAKs, out-of-window ACKs, back-pressure |
| RX transmitter | `tb/uvm/pcie_drivers.svh` | drives the DUT receiver with its own seq numbers and LCRCs, a go-back-N replay queue, and 15% injected errors |
| Monitor | `tb/uvm/pcie_monitor.svh` | passive, every port; mirrors NTS, ACKD_SEQ and credits so it can record *why* a TLP waited (header vs data credits) |
| Scoreboard | `tb/uvm/pcie_scoreboard.svh` | 14 black-box rules (S1–S14): LCRC, new-TLP order, retransmission content, replay order, NAK→replay latency, timer window, rollover, credit limits, DLLP errors, end-to-end delivery both ways, ACK/NAK sequence numbers, spurious NAKs, bad-LCRC flag |
| Coverage | `tb/uvm/pcie_coverage.svh` | `cg_replay` (cause × credit starvation, cause × outstanding, rollover), `cg_tlp` (starvation reason × wait, length, seq wrap), `cg_dllp` (type × TLPs acked, type × during replay, out-of-window), `cg_rx` (error × previous error, ACK/NAK) |
| Tests | `tb/uvm/pcie_tests.svh` | 14 partner scenarios per seed, then a clean drain phase and a no-progress watchdog |
| Assertions | `sva/pcie_dll_sva.sv` | 18 assertions bound into the DUT, using their own CRC function: link and TL handshakes, LCRC, buffer occupancy vs sequence numbers, credit gate, replay start/order, timer reset/expiry, receiver delivery rules, ACK/NAK content, no X |

The reference LCRC is implemented three ways: bit-serial in the RTL, a byte loop in the SVA, and table-driven in the testbench.

## Running it

### Full UVM regression (Vivado xsim)
On Windows, double-click `run_sim.bat` (it finds Vivado), or run this after Vivado's `settings64`:
```
python scripts/run_regression.py --seeds 12 --tlps 5,000 --mutate
```
This writes `docs/test_results.md`, `docs/mutation_results.md`, `reports/junit.xml` and `reports/regression.json`. The exit code is non-zero if a seed fails, coverage misses 100%, or a mutant survives.

### CI (GitHub Actions, Verilator 5.020)
`.github/workflows/ci.yml` lints the RTL and runs `tb/smoke/tb_smoke.sv` on every push. The smoke test is a non-UVM test with its own partner and RX transmitter, and the same SVA bound in. It runs against the clean RTL and **all 8 bugs**. Each bug job must **fail** for CI to pass. The full UVM environment runs on xsim.

## Layout
```
rtl/pcie_dll.sv            DUT (+ `ifdef BUG_* mutants)
sva/pcie_dll_sva.sv        assertion checker (bound to the DUT)
tb/pcie_if.sv              interface
tb/pcie_pkg.sv             UVM package (includes tb/uvm/*.svh)
tb/tb_top.sv               UVM top
tb/smoke/tb_smoke.sv       Verilator smoke test for CI
scripts/run_regression.py  xsim regression + mutation runner, JUnit output
docs/spec.md, test_plan.md mini-spec and test plan
docs/*_results.md          generated results
```

## License
MIT
