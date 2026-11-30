# pcie_dll: mini-spec

This is a simplified data link layer modelled on PCIe. It has one lane, and each TLP moves in one beat on a wide bus. It is small enough to verify end to end, but it keeps the rules that make the real DLL hard to get right: sequence-number arithmetic modulo 4096, LCRC, ACK/NAK with a replay buffer, the replay timer, REPLAY_NUM, and credit-based flow control.

Parameters: `RB_DEPTH = 8` (replay buffer entries), `REPLAY_TIMEOUT = 128` cycles, `ACK_LATENCY = 6` cycles.

## 1. Interfaces

| Group | Signals | Direction | Notes |
|---|---|---|---|
| TL TX | `tl_tx_valid/ready`, `tl_tx_hdr[31:0]`, `tl_tx_data[127:0]` | TL → DLL | valid/ready. `hdr[1:0]` = LEN−1 (1–4 DW). DWs past LEN are 0 |
| Link TX | `lt_valid/ready`, `lt_seq[11:0]`, `lt_hdr`, `lt_data`, `lt_lcrc[31:0]` | DLL → link | valid/ready. The beat is held stable until `lt_ready` |
| DLLP in | `di_valid`, `di_type` (0 ACK, 1 NAK, 2 UpdateFC), `di_seq`, `di_hdr_fc[7:0]`, `di_data_fc[11:0]` | link → DLL | always accepted, one per cycle |
| Link RX | `lr_valid`, `lr_seq`, `lr_hdr`, `lr_data`, `lr_lcrc` | link → DLL | always accepted |
| DLLP out | `do_valid`, `do_type` (ACK/NAK), `do_seq` | DLL → link | one-cycle pulse |
| TL RX | `tl_rx_valid`, `tl_rx_hdr`, `tl_rx_data` | DLL → TL | one-cycle pulse, no back-pressure |
| Status | `fc_init_done`, `stat_replay_start`, `stat_replay_timeout`, `stat_replay_rollover`, `stat_dllp_err`, `stat_rx_bad_lcrc` | out | registered pulses |

**LCRC** is CRC-32 (polynomial 0x04C11DB7, initial value all ones, MSB first, output inverted) over the 176-bit vector `{4'b0, seq[11:0], hdr[31:0], data[127:0]}`.

## 2. Transmitter

- **TX1 Sequence numbers.** `NEXT_TRANSMIT_SEQ` (NTS) resets to 0. Each new TLP takes NTS, and NTS then increments modulo 4096. `ACKD_SEQ` resets to 4095.
- **TX2 Replay buffer.** Each new TLP is stored until it is acknowledged. The buffer holds `NTS − 1 − ACKD_SEQ` entries (mod 4096), at most `RB_DEPTH`. A new TLP is accepted only if the buffer is not full.
- **TX3 ACK/NAK.** A DLLP whose AckNak_Seq_Num `S` satisfies `(S − ACKD_SEQ) mod 4096 ≤ (NTS − 1 − ACKD_SEQ) mod 4096` is *in window*. It purges every entry up to `S` and sets `ACKD_SEQ = S`. An out-of-window ACK/NAK is ignored and pulses `stat_dllp_err`.
- **TX4 NAK replay.** If an in-window NAK leaves at least one entry in the buffer, a replay starts on the next cycle (`stat_replay_start`, `stat_replay_timeout = 0`).
- **TX5 Replay.** A replay re-sends every entry still in the buffer, oldest first, with its original sequence number. Entries purged by an ACK during the replay are skipped. A NAK during a replay restarts it from the oldest entry. No new TLP is accepted while a replay is in progress. A beat that was already on the link when the replay started finishes first.
- **TX6 Replay timer.** The timer counts while the buffer is non-empty and no replay is in progress. It resets to 0 when an ACK/NAK makes forward progress (purges at least one entry), when a replay starts, while a replay is in progress, and while the buffer is empty. When it reaches `REPLAY_TIMEOUT`, a replay starts (`stat_replay_timeout = 1`).
- **TX7 REPLAY_NUM.** This 2-bit counter resets on forward progress and increments on every replay start. The replay that wraps it from 3 to 0 also pulses `stat_replay_rollover` (a real port would retrain the link here).
- **TX8 Credits.** A TLP needs 1 header credit and LEN data credits (1 credit = 1 DW). UpdateFC carries the receiver's cumulative credit limits CL_H (8 bits) and CL_D (12 bits). The first UpdateFC is InitFC and sets `fc_init_done`. The transmitter keeps the consumed counts CC_H and CC_D, which are charged on **first** transmission only, never on a replay. A TLP may go out only if `(CL − (CC + need)) mod 2^N ≤ 2^(N−1)` holds for both header and data credits (the PCIe rule).

## 3. Receiver

- **RX1** A TLP whose LCRC does not match is dropped and pulses `stat_rx_bad_lcrc`.
- **RX2** A good TLP with `seq == NEXT_RCV_SEQ` (NRS) is delivered unchanged on TL RX the next cycle. NRS then increments, `NAK_SCHEDULED` clears, and an ACK is scheduled.
- **RX3** A good TLP with seq *behind* NRS (`(seq − NRS) mod 4096 ≥ 2048`) is a duplicate. It is dropped, and an ACK is scheduled.
- **RX4** A bad LCRC, or a seq *ahead* of NRS (a lost TLP), sends NAK(NRS−1), unless `NAK_SCHEDULED` is already set. Sending the NAK sets `NAK_SCHEDULED`.
- **RX5** ACKs are coalesced: ACK(NRS−1) goes out `ACK_LATENCY` cycles after the first TLP that needed one. A NAK takes priority on the DLLP port and also acknowledges NRS−1.
- **RX6** Receive credits are advertised as infinite, so the receiver sends no UpdateFC.

## 4. Out of scope

This model has no physical layer, framing or DLLP CRC16, and no LTSSM or link retraining (a rollover only raises a flag). It uses one credit class instead of P/NP/Cpl. The data-credit unit is 1 DW instead of 4 DW. There are no periodic UpdateFC or ACK timers on idle links.
