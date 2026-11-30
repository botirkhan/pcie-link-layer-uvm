# Test plan

Each spec rule from [spec.md](spec.md) maps to the stimulus that exercises it, the checker that judges it, and the coverage that proves the stimulus happened. Checker IDs: `S*` = scoreboard (`tb/uvm/pcie_scoreboard.svh`), `L/B/R/T/X/D/N*` = SVA (`sva/pcie_dll_sva.sv`).

| Spec | Feature | Stimulus | Checker | Coverage |
|---|---|---|---|---|
| TX1 | sequence numbers, 12-bit wrap | 5,000 TLPs per seed (> 4,096) | S2, B4 | `cg_tlp.cp_wrap` |
| — | LCRC on every transmitted TLP | all traffic | S1, L3 | — |
| TX2 | replay buffer occupancy, full stall | ACK latency, ACK loss | B1, S3 | `cg_replay.cp_out` (full), `cg_tlp.cp_starve` (other) |
| TX3 | ACK/NAK purge, window check | coalesced ACKs, duplicate ACKs, `bad_ack` scenario | S3, S9, B1 | `cg_dllp` type × TLPs acked, out-of-window bin |
| TX4 | NAK → replay | partner-injected corruption and loss (`nak_storm`, `*_nak`, `slow_nak`) | S5, R1 | `cg_replay` cause = NAK |
| TX5 | replay order, purge/NAK during replay, no new TLP during replay | NAKs with a full buffer, ACKs during replays | S4, R2, B3 | `cg_dllp` type × during replay |
| TX6 | replay timer | ACK/NAK loss (`ack_loss`, `sparse_ackloss`, `*_ackloss`, `blackout`) | S6, T1, T2, T3 | `cg_replay` cause = timer × outstanding 1 / 2–3 / 4–7 / 8 |
| TX7 | REPLAY_NUM rollover | `blackout`: every ACK/NAK dropped for 750 cycles | S7 | `cg_replay.cp_rollover` |
| TX8 | credit gate, header vs data starvation | finite partner buffer (12 hdr / 32 DW), slow drain, short vs long TLPs | S8, B2, partner overflow check | `cg_tlp` starve reason × wait length, `cg_replay` cause × starvation |
| — | end-to-end delivery | all traffic | S10, final drain check | — |
| RX1–RX4 | receiver LCRC / seq rules | TB transmitter injects corrupted, lost and duplicate TLPs (15%) | S11, S13, S14, X1, X2 | `cg_rx` error × previous error |
| RX5 | ACK/NAK content | all RX traffic | S12, D1, D2 | `cg_rx_resp` ACK/NAK |
| — | handshake rules, no X | all traffic | L1, L2, N1 | — |

## Closure criteria

- Every clean seed passes, with 0 scoreboard mismatches and 0 assertion failures.
- Every covergroup (`cg_replay`, `cg_tlp`, `cg_dllp`, `cg_rx` + `cg_rx_resp`) reaches 100% on every seed. The test fails otherwise.
- Both directions drain completely after error injection stops (everything delivered and acknowledged).
- Every injected bug (`BUG_*` in `rtl/pcie_dll.sv`) makes the regression fail.

## Scenarios (`tb/uvm/pcie_tests.svh`)

Each seed runs all 14 scenarios once, in a seed-dependent order, and then picks scenarios at random until traffic ends. A scenario lasts 400 cycles, except `blackout` (750), the two `*_starve_ackloss` scenarios (1,200) and `sparse_ackloss` (1,600).

| Scenario | Partner behaviour |
|---|---|
| nominal | 2% "corrupted", 1% lost, 2% ACK/NAK lost, ACK latency 0–12 |
| nak_storm | 12% corrupted, 3% lost |
| ack_loss | 50% of ACKs/NAKs lost |
| hdr_starve / data_starve | short (1–2 DW) / long (3–4 DW) TLPs, receive buffer drains in 30–90 cycles |
| hdr/data_starve_nak | same, plus 12% corruption |
| hdr/data_starve_ackloss | short / long TLPs, drain 120–300 cycles, 60% ACK/NAK loss |
| blackout | every ACK and NAK lost (forces 4+ timer replays in a row) |
| bad_ack | out-of-window ACKs injected |
| backpressure | `lt_ready` 40%, ACK latency 0–30 |
| sparse_ackloss | 40–265 idle cycles between TLPs, 60% ACK/NAK loss |
| slow_nak | NAK latency 0–30, ACK latency 0–24, 8% corruption, short TLPs |
