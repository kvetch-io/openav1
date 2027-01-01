# State registers that synthesis gives another code (K60-293)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

**The point.** yosys' `fsm` pass turns a state register's binary code into a one-hot one: a flip-flop per state. If such a register has no reset, the chip can power up with none of these flip-flops on, or with
several. The RTL has no such state, so no simulation of the RTL shows what happens then. Therefore, since batch 38:

- The two registers without a reset keep the RTL's codes: `blk_syntax.ws_ph` and `lf_filt.fmode_s` (`--keep-codes` of `bin/chip_synth.sh`, on by default, for the decoder and for blocks).
- The synthesis stops when any other register that is to be re-coded has no reset (`synth/chip/chip_fsm.cc`). It also stops when a register named in `--keep-codes` is no longer there. `fsm.tsv` in the run's folder lists them all.

**How "has a reset" is decided.** The module's `rst` is 1 (`aresetn` 0), all other inputs, registers and memories are unknown: what the register takes at the next clock must be known in every bit. So
each of them needs **one clock edge while reset is on**. A gated clock has to run during reset for that, and it does: with K60-289's gate all 16 clocks of the shortest reset get through, and 40 of 40 are in one of their codes after the first (`tools/gate_powerup_net.py`, on `netlist_rd.v` of 928c6df; `docs/chip-idle.md`).
**With the gate it is 40 and not 41**: `mf_project`'s `as` drives a new output, `busy`, and yosys keeps its code.

**Checked** (2026-12-30, RTL of ac61852):

- `chip_synth.sh decoder` as far as `chip_fsm`: ws_ph found in 4 modules, fmode_s in 12, "16 registers keep the RTL's codes, 41 are to be re-coded", all 41 with a reset. The run was stopped there on purpose.
- The same with a module that does not exist in `--keep-codes`: stops, "the design has no module no_such_module". lf_filt with a register that does not exist: stops, "module lf_filt has no register fmode_x".
- blk_syntax and lf_filt with `--keep-codes ''`: both stop for the register without a reset.

## The registers

57 registers, 17 different, the same in the netlists of batch 36 (0fa8791) and batch 37 (df569ef). The reset was checked on batch 36's netlist in words (`words.il`), one instance of each variant.

| module | register | instances | bits, RTL -> one-hot | codes in use | reset |
|---|---|---:|---|---:|---|
| blk_ctx | tst | 4 | 3 -> 4 | 4 | yes |
| blk_ctx | qst | 4 | 3 -> 6 | 6 | yes |
| **blk_syntax** | **ws_ph** | 4 | 3 -> 6 | 6 | **no**: keeps the RTL's codes |
| cfl | state | 1 | 2 -> 4 | 4 | yes |
| coef_rd | st | 4 | 5 -> 16 | 16 | yes |
| ipred | state | 1 | 4 -> 12 | 12 | yes |
| itx2d | state | 1 | 3 -> 5 | 5 | yes |
| **lf_filt** | **fmode_s** | 12 | 2 -> 4 | 4 | **no**: keeps the RTL's codes |
| lf_stream | bst | 3 | 3 -> 6 | 6 | yes |
| lr_stream | gst | 3 | 4 -> 12 | 12 | yes |
| lr_stream | ast | 3 | 2 -> 4 | 4 | yes |
| mf_project | as | 1 | 4 -> 10 | 10 | yes |
| pic_flush | ws | 1 | 2 -> 4 | 4 | yes (`aresetn`) |
| recon_top | lst | 1 | 2 -> 3 | 3 | yes |
| ref_fetch | ast | 2 | 3 -> 5 | 5 | yes |
| sr_stream | gst | 6 | 3 -> 5 | 5 | yes |
| sr_stream | pst | 6 | 3 -> 5 | 5 | yes |

Without that clock edge in reset nine of them do not get out by themselves: from "no flip-flop on" blk_ctx `tst` and `qst`, cfl `state`, coef_rd `st`, ipred `state`, itx2d `state`, lf_stream `bst`, mf_project `as` and
ref_fetch `ast` went to a code in use in none of 2,048 random states of everything else (simulated, not a proof).

## The two without a reset

Keeping the codes removes the states that the RTL does not have. It does not give the registers a start value: `ws_ph` has 3 bits and 6 codes in use, so it can still power up at 6 or 7, **as in the RTL itself**.
"Loaded before it is used" therefore stays on the list of what the chip rests on.

| | shown | how |
|---|---|---|
| `ws_ph`: outside `st` = S_WS and S_WS_P nothing in blk_syntax but `ws_ph` itself hangs on it | **proven** | ABC on batch 36's `words.il` with the one-hot register at any value |
| `ws_ph`: both ways into the scan load it in the same clock (rtl/blk_syntax.sv, the lines under `if (ov_hit)` and `if (ws_l)`) | **from reading** | a proof by induction did not close: it needs conditions on the state machine's return registers (`lit_ret` and others) too |
| `fmode_s`: takes a new value in every clock (`.ce(1'b1)` in rtl/lf_stream.sv), so a start value is gone after one clock | **from reading** | also `connect \ce 1'1` in `words.il` |
| `fmode_s`: what lf_filt gives in the first clock is not used (pass A takes it under `v2`) | **from reading** | |

## What it costs

Block alone on RTL of batch 38 (de73841 one-hot and kept codes; ac61852 kept codes: the same netlists byte for byte), Nangate45, before timing repair, with yosys' own numbering and from 10,000,000. Needed ns over all endpoints:

| block | one-hot | RTL's codes | NAND2-eq | flip-flops |
|---|---|---|---|---|
| blk_syntax | 2.017 / 2.004 | 1.969 / 2.009 | 148.0k, unchanged | 8,842 -> 8,840 |
| lf_filt, luma | 1.621 / 1.658 | 1.661 / 1.661 | 14.0k, unchanged | 155 -> 154 |
| lf_filt, chroma | 1.295 / 1.295 | 1.329 / 1.329 | 5.0k, unchanged | 133, unchanged |

`tools/chip_check.py`'s record holds figures of blk_syntax and lf_filt, and of blocks that contain them, from before this change. The whole decoder has not been synthesised with it yet.
