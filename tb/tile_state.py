"""What a tile engine (rtl/tile_syntax.sv) holds when it switches from one tile to another (TPE = 2, K60-179), and the
test that the list is complete. docs/eight-columns.md has the same list in words.

A switch comes at the end of a superblock row. With the engine held there (sb_hold) until it is still, every register
of the hierarchy is in one of three classes:
  IDLE   control that is at rest, value 0 (state machines, pulses, valid bits): checked, not touched
  KEPT   must survive the switch: per tile (doubled or saved), addressed by the position in the frame, or a queue
  the rest is left over from the finished superblock row. scrub() overwrites it with random bits at every switch; the
         decode must not notice.
The registers are read from the RTL source (every target of a non-blocking assignment outside `ifndef SYNTHESIS), so one
that is added later is scrubbed until somebody lists it here."""
import random
import re
from pathlib import Path

from cocotb.triggers import ClockCycles, RisingEdge, Timer

RTL = Path(__file__).resolve().parent.parent / "rtl"
# instance path below tile_syntax -> module
INST = {"": "tile_syntax", "u_msac": "msac", "u_cdf": "cdf_store", "u_sq_c": "sym_seq", "u_sq_k": "sym_seq", "u_coef": "coef_rd",
        "u_coef.u_cq": "sram_1r1w", "u_coef.u_stk": "sram_1r1w", "u_coef.u_scan": "scan_rom", "u_ctx": "blk_ctx", "u_mvm": "mv_mem",
        "u_mvm.u_wl": "sram_1r1w", "u_mvm.u_wm": "sram_1r1w", "u_blk": "blk_syntax", "u_blk.u_mvs": "mv_stack", "u_blk.u_pal": "pal_syntax",
        "u_lr": "lr_syntax"}
# the bands of the previous frame (mf_band, seg_band): frame-wide data written from outside, one set for every tile, and
# their read / write pipeline registers, which this test leaves alone
NOT_WALKED = {"g_bands.u_mf": "mf_band", "g_bands.u_sp": "seg_band"}
IDLE = {
    "": "tile_done msac_init cdf_init clear_above clear_left sbrow_end mvm_clr sb_start nb_req_p p_go_sym p_go_peek p_go_bool "
        "b_start lr_start swap_r first_r blk_active lr_active",
    "u_msac": "s1_v resp_valid resp_wb_valid",
    "u_cdf": "cp_run cp_wr fwd_next",
    "u_sq_c": "st wb_pend first_req", "u_sq_k": "st wb_pend first_req",
    "u_coef": "st done_a done_b nonconformant",
    "u_ctx": "qst wst tst rstt nb_valid tx_valid t_pend t_we_pend rbc_pend sbrow_pend "
             "sg1_v sg2_v ar1_v ar2_v lr_v pl_v",                  # the block-end writes, side by side (K60-211)
    "u_mvm": "c_busy w_busy",
    "u_blk": "st blk_done nb_req ctx_we tx_req tx_we rbc_we cf_start_a cf_start_b pal_clr pal_start_mi pal_start_tok blk_info "
             "mvs_start mvm_we ls_go tx_done unsupported nx_v",
    "u_blk.u_mvs": "st done sg_v v1 v2 qv tg_v x1_v x2_v x3_v", "u_blk.u_pal": "st done_mi done_tok", "u_lr": "st done lr_done",
}
KEPT = {
    # which tile, and where in it (its column bounds, g_two.cs_q / ce_q, are reloaded in every clock)
    "": "st tile_r two_r sb_r sb_c",
    # the arithmetic decoder: this tile's, and the waiting one's (_w)
    "u_msac": "state rng val win wcnt eos rng_w val_w win_w wcnt_w eos_w",
    "u_cdf": "mem def_mem",                                     # two working sets, and the frame's defaults
    "u_blk": "cur_qidx dlf cur_qidx_w dlf_w "                   # CurrentQIndex, DeltaLF
             "last_v last_ent last_r last_c last_bw4 last_bh4",  # the last block written into mv_mem, by its position in the frame (K60-211)
    "u_lr": "ref_w ref_x ref_w_w ref_x_w",                      # RefLrWiener, RefSgrXqd
    "u_ctx": "al_ok a_lvl above_rec seg_prev seg_strip l_lvl",  # by the column in the frame; l_lvl: cleared as the row starts
    "u_mvm": "mem", "u_mvm.u_wl": "mem", "u_mvm.u_wm": "mem",   # by the position in the frame
    "u_coef": "cq_wp cq_rp cq_free", "u_coef.u_cq": "mem",      # the coefficient queue, in record order
    "u_blk.u_pal": "mslot cmap",                                # the colour-map slots, used in turn by both tiles
}


def registers(module):
    src = (RTL / f"{module}.sv").read_text()
    src = re.sub(r"`ifndef SYNTHESIS.*?`(?:else|endif)", "", src, flags=re.S)
    src = re.sub(r"//[^\n]*", "", src)
    src = src[re.search(r"\bmodule\s+" + module + r"\b", src).end():]
    names = set(re.findall(r"(?:^|;|\bbegin\b|\)|\belse\b|:)\s*([A-Za-z_]\w*)(?:\s*\[[^;=<]*\])*(?:\.\w+)?\s*<=", src, re.M))
    # a loop index inside the brackets may hold a comparison-free expression with '<<' or nested brackets: second form
    names |= set(re.findall(r"^\s*([A-Za-z_]\w*)\[[^;\n]*?\]\s*<=", src, re.M))
    names |= set(re.findall(r"\{\s*([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)\s*\}\s*<=", src) and
                 [n.strip() for g in re.findall(r"\{\s*([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)\s*\}\s*<=", src) for n in g.split(",")])
    return sorted(n for n in names if not n.startswith("perf_") and n not in ("begin", "end", "else"))


def handles(dut):
    """[(path.name, handle)] of what is scrubbed, [..] of what must be 0, and the names the simulator does not have."""
    scr, idle, missing = [], [], []
    for path, module in INST.items():
        inst = dut
        for p in [p for p in path.split(".") if p]:
            inst = getattr(inst, p)
        kept, rest = set(KEPT.get(path, "").split()), set(IDLE.get(path, "").split())
        regs = set(registers(module))
        assert kept <= regs and rest <= regs, f"{path or 'tile_syntax'}: not registers of {module}.sv: {sorted((kept | rest) - regs)}"
        for n in sorted(rest):
            idle.append((f"{path}.{n}", getattr(inst, n)))
        for n in sorted(regs - kept - rest):
            if path == "" and n in ("cs_q", "ce_q"):
                continue
            h = getattr(inst, n, None)
            if h is None:
                missing.append(f"{path}.{n}")
            else:
                scr.append((f"{path}.{n}", h))
    return scr, idle, missing


def leaves(h):
    """The packed values of a register, however many unpacked dimensions it has."""
    v = getattr(h, "value", None)
    if isinstance(v, (list, tuple)) or type(v).__name__ == "Array":
        for i in h.range:
            yield from leaves(h[i])
    else:
        yield h


async def scrub(dut, seed):
    rng = random.Random(seed)
    scr, idle, missing = handles(dut)
    flat = [(n, x) for n, h in scr for x in leaves(h)]
    bits = sum(len(x) for _, x in flat)
    dut._log.info(f"scrub: {len(scr)} registers, {bits} bits, overwritten at every switch; {len(idle)} checked at rest; not in the simulator: {missing}")
    n = 0
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        if not int(dut.tile_swap.value):
            continue
        dut.sb_hold.value = 1
        for _ in range(3000):                                   # writes of the finished row (motion info, contexts) run out
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            busy = [k for k, h in idle if int(h.value)]
            if not busy:
                break
        assert not busy, f"scrub: not at rest 3000 clocks after a switch: {busy}"
        await ClockCycles(dut.clk, 4)
        await Timer(1, "ns")
        for _, h in flat:
            h.value = rng.getrandbits(len(h))
        await Timer(1, "ns")
        if n == 0:
            same = [k for k, h in flat if len(h) > 24 and int(h.value) == 0]
            assert not same, f"scrub: did not take: {same}"
        n += 1
        await ClockCycles(dut.clk, 4)
        busy = [k for k, h in idle if int(h.value)]
        assert not busy, f"scrub: random leftovers set something off: {busy}"
        await Timer(1, "ns")
        dut.sb_hold.value = 0


if __name__ == "__main__":
    for path, module in INST.items():
        print(path or "tile_syntax", ":", " ".join(registers(module)))
