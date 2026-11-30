# Mutation results

Generated 2026-11-30 01:07. Each bug is compiled in with `-d BUG_...` and run on 2 seeds of 2000 TLPs each way. A bug is *killed* if the regression fails.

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

**8/8 injected bugs caught.**
