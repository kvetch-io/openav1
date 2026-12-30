#!/usr/bin/env python3
"""Prove that a block whose words were narrowed still gives the same result for every legal input (K60-247).

    python tools/equiv_width.py --list
    python tools/equiv_width.py --old b4efc7a lf_filt cdef_row        # the cases by name, "all", or a prefix
    python tools/equiv_width.py --old b4efc7a --plant lf_filt         # and once with the case's planted error, which must be found

The module as it was at the commit --old and as it is in the work tree get the same inputs, the old one's widened. A solver
(bitwuzla) looks for a legal input for which an output or a register differs. Registers of one name are compared too, so each
pipeline stage is proven from the one before. What is legal is written in the case below, from the specification or from the place
that drives the port. A wrong rule makes the proof worth nothing: read it first, and see that --plant finds its error.
How it fits in, and what it cannot do: docs/fault-runs.md, "Narrowed arithmetic". tools/equiv_rtl.sh does the same for a change that
keeps every width.

A case: mod, src (files of rtl/ without .sv), par (parameters of both), and
  join   a register of the new module that holds the upper bits of another: a function from its name to the other's
  gone   registers only the old module has, and their value from the new one's (Verilog with @name@): proven like the others
  made   registers only the new module has, in the same way from its other registers
  legal  Verilog over the new module's inputs; `bd` is the bit depth, 8 or 10, constant over a run
  lat    clocks from an input to the last output. From zeroed registers every clock up to lat + 1 is proven: all there is in a pipeline
         without feedback
  cut    instead of lat: both copies are cut open at their registers. The new one's registers hold any value, the old one's the same value
         widened, and one clock later they must be the same again. It proves blocks of any length with a state machine, a stage at a
         time, and is quick. The registers may hold values here that they never have, so a difference may be a false one: `inv`
  ext    how a word of another width is widened: "s" signed, "u" unsigned, a number: so many samples or words side by side, "Ns" signed
         words, "ones": the bits above are 1, "low": the bits below are 0, "1/1 3x12/10 4x23/18": fields from bit 0 up, so many times old/new bits (with s: signed).
         Default: samples when it is n x 12 against n x 10 bits, else as declared
  const  inputs that do not change during a run. In a pipeline without feedback also the data: every output comes from one input word, and
         a stage that has settled costs the solver nothing in the clocks after
  inv    with cut: what is known of the registers and assumed, Verilog with @name@ for a register of the new module. It is not proven: say
         in the case why it holds
  hold   the same, but proven: assumed before the clock, and one of the questions after it
  dead   registers that are not read under a condition: a list and the condition, or a dictionary with one for each. Under it the two copies hold values of their own there and
         need not agree. That nobody reads them is thereby proven: everything else must still be equal
  only   the registers, outputs and memories ("memory <name>") to prove (a regular expression); all are still taken as equal before
  mem    memories and tables of more words than this stay memories. Large tables need it. A memory both copies have
         in the same shape holds the same in both to start with, and that it still does a clock later is asked like the rest. What is read from
         one of another width cannot be proven without `tie`
  tie    memories of another width: name and read address (a register or a wire). For any one address, and for the one that is read, the old
         one holds the new one's word widened (`ext`); that it still does a clock later is asked
  wires  with cut: names of internal wires (a regular expression) both copies have. Each is proven equal and then taken as equal by what comes after
         it, so sums that are put together in another way are asked about one at a time. Needs `names`
  form   with cut: a register written with fewer free bits, name: (bits, expression of @@). For products, where a solver needs the sign bits to be one bit;
         that the register has this form must be the `hold` of this case or of another
  split  with cut: {registers (a regular expression): bits, or a list of bits from the lowest up}: one question for each piece
  by     with cut: (registers, conditions over the registers): what is not answered at once is asked under each condition by itself, and that one
         of them always holds. For a product with a narrow factor, whose values are the conditions
  quick  seconds for a question among the others, before it is asked alone (--each otherwise): for a case whose sums are mostly decided alone
  names  1: every name of a net is kept. A register that is an output port is known by its port alone otherwise, and not compared as a register
  same   (file, text, other text) put into both copies: for a table read past its end, which is any value and another one in each
  plant  for --plant, pairs of a text of the new module and what to put in its place: the first in the arithmetic, the second far from it (a
         valid, a select, a reset), so that it is the breadth of the question that is tested and not only its centre
A result line says for registers, outputs and memories how many there are and how many of them were asked about; "left out" are the ones `only`
passes over and those the two copies do not have in common. "equal" is said only when nothing is left out, otherwise "equal where asked".
"""
import argparse, json, os, pathlib, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
ROOT = pathlib.Path(__file__).resolve().parent.parent
BIN = ROOT / "toolchain" / "oss-cad-suite" / "bin"


def samples(port, n):                                   # n samples: at 8 bits a sample the upper two are 0
    return " && ".join(f"(bd == 10 || {port}[{10 * i + 9}:{10 * i + 8}] == 0)" for i in range(n))


def signed_in(port, n, w, bits):                        # n words of w bits, each a signed value of `bits` bits (an expression)
    return " && ".join(f"($signed({port}[{w * i + w - 1}:{w * i}]) >>> ({bits} - 1) == 0 || $signed({port}[{w * i + w - 1}:{w * i}]) >>> ({bits} - 1) == -1)" for i in range(n))


# 7.14.3 / 7.14.4: the filter's size, limit, blimit and thresh
LF = f"(filter_size == 4 || filter_size == 8 || filter_size == 16) && limit <= 63 && blimit <= 193 && thresh <= 3 && {samples('pix', 14)}"
# 5.11.58: what read_lr_unit can give
COEF = "$signed(coef[6:0]) >= -5 && $signed(coef[6:0]) <= 10 && $signed(coef[13:7]) >= -23 && $signed(coef[13:7]) <= 8 && $signed(coef[20:14]) >= -17 && $signed(coef[20:14]) <= 46"
# 7.15.2, as rtl/cdef_str.sv gives them: primary 0 .. 15, secondary 0, 1, 2, 4, both times 4 at 10 bits; luma's primary after the
# variance is any value up to that; damping 3 .. 6 (+ 2 at 10 bits, - 1 for chroma), so a shift is at most 8
CDEF = ("(bd == 10 ? pri <= 60 : pri <= 15) && (bd == 10 ? sec[1:0] == 0 && sec <= 16 : sec <= 4) && (sec & (sec - 6'd1)) == 0 && adjp <= 8 && adjs <= 8")
# ipred's DC (7.11.2.5): w and h are 4 .. 64 with a ratio of 4 at most; the sum is that of the samples on the sides the block has
DC_SIZE = ("@w@ == (1 << @l_log2w@) && @h@ == (1 << @l_log2h@) && @wh@ == @w@ + @h@ && @l_log2w@ >= 2 && @l_log2w@ <= 6 && @l_log2h@ >= 2 && @l_log2h@ <= 6 && "
           "@l_log2w@ <= @l_log2h@ + 4'd2 && @l_log2h@ <= @l_log2w@ + 4'd2 && (@l_bd@ == 8 || @l_bd@ == 10)")            # all loaded with the block: proven
DC = "@dc_sum@ <= ((@l_ha@ ? 20'd1023 << @l_log2w@ : 20'd0) + (@l_hl@ ? 20'd1023 << @l_log2h@ : 20'd0))"
CASES = {}
for luma in (1, 0):
    for pipe in (0, 1):
        CASES[f"lf_filt_{'luma' if luma else 'chroma'}_pipe{pipe}"] = dict(mod="lf_filt", src=["px_pkg", "lf_filt"], par=f"-G PIPE={pipe} -G LUMA={luma}", cut=1, names=1, quick=3, legal=LF + " && ce", wires="w16|w8|w6",
            hold="1" + (f" && {samples('@pix_s@', 14)} && (bd == 10 || ($signed(@filt_a_s@) >= -128 && $signed(@filt_a_s@) < 128))" if pipe else ""),
            ext=dict.fromkeys(("filt_a_s", "filt_a", "filter1", "filter2"), "s"), plant=[("(PW+3)'(filt_a_s) + (PW+3)'(3)", "(PW+3)'(filt_a_s) + (PW+3)'(2)"), ('mod[k + 6] = v;', 'mod[k + 6] = v && k != -2;')])
CASES["cdef_row"] = dict(mod="cdef_row", src=["px_pkg", "cdef_pkg", "cdef_row"], par="-G N=1", lat=4, ext={"termC": "12s", "partD": "3s"}, legal=f"{CDEF} && {samples('nb', 25)}", plant=[("~7'(v)", "~7'(v >> 1)"), ('v_out <= vD &&', 'v_out <= vC &&')])
CASES["lr_wiener_h"] = dict(mod="lr_wiener_h", src=["px_pkg", "lr_wiener_pkg", "lr_wiener_h"], par="-G N=1", lat=2, legal=f"{COEF} && {samples('px', 7)}", plant=[("(PW+11)'(4)", "(PW+11)'(3)"), ('v_out <= v1 && !rst', 'v_out <= v1')])
CASES["lr_wiener_v"] = dict(mod="lr_wiener_v", src=["px_pkg", "lr_wiener_pkg", "lr_wiener_v"], par="-G N=1", lat=2, plant=[("24'sd1024", "24'sd1023"), ('v_out <= v1 && !rst', 'v_out <= v1')],
    legal=COEF + " && " + " && ".join(f"$signed(hv[{16 * i + 15}:{16 * i}]) >= (bd == 10 ? -8192 : -2048) && $signed(hv[{16 * i + 15}:{16 * i}]) <= (bd == 10 ? 24575 : 6143)" for i in range(7)))
# every element is within the clamp range r: BitDepth + 8 for rows, 16 for columns (rtl/itx2d.sv)
# UNR_HOLD: the registers that follow the program agree, and for a DCT the 19th bit beside a register (an ADST's negated value needs it, a DCT
# does not read it) repeats the sign. The program stands while a vector is in the pipeline (itx2d), so the next one is the one registered
UNR_DT = "2_1 4_16 4_31 5_0 5_1 5_16 5_31 5_63 6_39 6_63 7_0 7_39 7_63 9_0".split()
UNR_HOLD = "@prog_q@ <= 6 && @adst@ == (@prog_q@ >= 5) && @adst8@ == (@prog_q@ == 5)" + "".join(f" && (@adst@ || @dt{k}@ == @dn{k}@[17])" for k in UNR_DT)
# the clamp's three registers come from the same r
UNR_HOLD += "".join(f" && {x}" for x in ["(@ovm@ == 15 ? @clip_hi@ == 32767 && @clip_lo@ == 18'h38000 : @ovm@ == 12 && @clip_hi@ == 131071 && @clip_lo@ == 18'h20000)"])
# the registers behind a rotation: other adders than before, and the solver does not get through the products in useful time. Apart
UNR_ROT = "|".join(re.findall(r"\b(dn\d+_\d+) <= [^;]*\br\d+_\d+_\d+_[xy]\b", (ROOT / "rtl" / "itx_unr.sv").read_text()))


def unread_by_adst(text):                               # of rtl/itx_unr.sv: the level registers no ADST output comes from, by following the assignments back
    src = {}
    for m in re.finditer(r"(?:\{\w+, (dn\w+)\}|\b(dn\w+)) <= ([^;]*);|assign (\w+) = ([^;]*);", re.sub(r"//[^\n]*", "", text)):
        x = re.sub(r"!adst \? [^:;]* : ", "", m[3] or m[5]); x = re.sub(r"\badst \? ([^:;]*) : .*", r"\1", x, flags=re.S)
        src.setdefault(m[1] or m[2] or m[4], set()).update(re.findall(r"\b(?:dn|m|r)\d+_\w+", x))
    todo = re.findall(r"\bdn\w+", text[text.rindex("3'd5: begin"):]); live = set()
    while todo:
        x = todo.pop()
        if x not in live:
            live.add(x); todo += src.get(x, ())
    return [x for x in src if x.startswith("dn") and x not in live]


CASES["itx_unr"] = dict(mod="itx_unr", src=["itx_unr"], par="", cut=1, ext={"ovm": "ones"}, join=lambda r: "dn" + r[2:] if r.startswith("dt") else None, dead=(unread_by_adst((ROOT / "rtl" / "itx_unr.sv").read_text()), "@adst@"),
    # a rotation of two 18-bit values is below 1.42 x 2^17: never -2^18, whose negative does not fit
    inv="@dn3_11@ != 19'h40000 && @dn0_0@ != 19'h40000", hold=UNR_HOLD, only=f"^(?!({UNR_ROT})$)", legal="(r == 16 || r == 18) && prog == @prog_q@ && " + signed_in("in_vec", 32, 20, "18"), plant=[("(~v[HW-1:15] & ovm) != '0", "(~v[HW-1:16] & ovm[HW-1:16]) != '0"), ("3'd2, 3'd5, 3'd6: dx1 <= in_e[8];", "3'd2, 3'd6: dx1 <= in_e[8];")])
CASES["itx_unr_rot"] = dict(CASES["itx_unr"], only=f"^({UNR_ROT})$", plant=[("[12 +: W19]", "[11 +: W19]")])
CASES["itx_row"] = dict(mod="itx_row", src=["itx_row"], par="", lat=0, legal=f"kind <= 2 && n >= 2 && n <= 5 && {signed_in('in_vec', 32, 20, '(bd + 8)')}", plant=[("PW'(2048)", "PW'(2047)"), ('for (int i = 16; i < 32; i++) T_ident[i] = T[i] <<< 2;', 'for (int i = 16; i < 32; i++) T_ident[i] = T[i == 31 ? 30 : i] <<< 2;')])
# s_prep: {p0, p1, p2, p3, a0, l0, a1, inr}; the two weights of a product pair add up to 256 or 32 (7.11.2.4, 7.11.2.6), so a pair is
# at most 256 samples
CASES["ipred"] = dict(mod="ipred", src=["px_pkg", "ipred_sel", "ipred"], par="", cut=1, legal="log2w >= 2 && log2w <= 6 && log2h >= 2 && log2h <= 6 && log2w <= log2h + 4'd2 && log2h <= log2w + 4'd2", hold=DC_SIZE, ext={"s_prep": "1/1 3x12/10 4x23/18", "fi_m_r": "28s"},
    # set 1 is written up to entry 33: by the port, and by the upsampler (use_upsample: blocks of w + h <= 16), step k writes 2 k - 2. ipred.sv checks both
    inv=DC + " && (!@edge_set_q@ || @edge_idx_q@ + (@edge_we4_q@ ? 9'd3 : 9'd0) <= 33) && ((@state@ != 5 && @state@ != 6) || !@pset@ || @k@ <= 17)"        # sum_a, sum_l, one of each a set of edges: 64 samples at most, and in the set the port writes those before edge_idx_q
        + "".join(f" && @{x}[{k}]@ <= 1023 * 64 && (@edge_set_q@ != {k} || @edge_idx_q@ == 0 || @{x}[{k}]@ <= 1023 * (@edge_idx_q@ > 64 ? 64 : @edge_idx_q@))" for x in ("sum_a", "sum_l") for k in (0, 1))
        + "".join(f" && @s_prep[{k}]@[{a + 17}:{a}] + 20'd0 + @s_prep[{k}]@[{a - 1}:{a - 18}] <= (@l_mode@ >= 9 && @l_mode@ <= 11 ? 256 : 32) * 1023" for k in range(4) for a in (85, 49)),
    # the copies of the read select: filter-intra, {S_EF, S_UP_A, S_UP_L}, S_CORNER
    made={f"g_rsel[{b}].g_c[{c}].u_sel.r": "{@l_fi@, @state@ == 4 || @state@ == 5 || @state@ == 6, @state@ == 2}" for b in range(4) for c in range(4)},
    plant=[("(PW+15)'(2731)", "(PW+15)'(2730)"), ("busy  <= 1'b1;", "busy  <= 1'b0;")])
# a value is a half of L: at most 2 x 1023 x 2 / 1 = 4092; the sum is of at most 1024 of them, and of the block's size when the average is taken
CASES["cfl"] = dict(mod="cfl", src=["px_pkg", "sram_1r1w", "cfl"], par="", cut=1, legal="(sub_x || !sub_y) && (bd == 10 || dc <= 255)", ext={"q0": "8", "q1": "8", "u_h0.g_d.mem": "8", "u_h1.g_d.mem": "8"},
    inv="(@l_bd@ == 8 || @l_bd@ == 10) && @lsz@ >= 4 && @lsz@ <= 10 && @lsum@ + (@s2_v@ && !@s2_first@ ? @s2@ : 24'd0) <= 1024 * 4092 && (@state@ != 1 || @lsum@ + 24'd0 <= (24'd4092 << @lsz@))",
    plant=[("{5{!pos}}", "{5{pos}}"), ('out_be16 <= e_be;', "out_be16 <= e_be | 16'(out_valid);")])
CASES["mc_filt"] = dict(mod="mc_filt", src=["px_pkg", "mc_tables_pkg", "mc_filt"], par="", cut=1, mem=4, legal="1", hold=" && ".join(f"(@{r}@ == 8 || @{r}@ == 10)" for r in ("p_bd", "q_bd", "v_bd", "x_bd")),
    tie={"fifo_ram": "f_rp"} | {f"g_patch[{k}].mem": "prd_addr" for k in range(4)},
    gone={"p_r0": "3", "h1_r0": "3", "h2_r0": "3", "h3_r0": "3", "p_r1": "@p_mode@ != 0 ? 7 : 11", "q_r1": "@q_mode@ != 0 ? 7 : 11", "v_r1": "@v_mode@ != 0 ? 7 : 11", "x_r1": "@x_mode@ != 0 ? 7 : 11",
          "p_post": "@p_mode@ != 0 ? 4 : 0", "q_post": "@q_mode@ != 0 ? 4 : 0", "v_post": "@v_mode@ != 0 ? 4 : 0", "x_post": "@x_mode@ != 0 ? 4 : 0"},
    made={"x_comp": "@x_mode@ != 0"}, ext={**{k: "low" for k in "w_alpha w_beta w_gamma w_delta p_wa p_wb p_wg p_wd q_wg q_wd v_wg v_wd".split()}, "hp": "32s", "f_d": "544/544 16x12/10 23/23", "f_q": "544/544 16x12/10 23/23", "fifo_ram": "544/544 16x12/10 23/23", "f_cur": "544/544 16x12/10 23/23"},
    # the taps of a filter add up to 240 at most in absolute value (all 96 of Subpel_Filters; 222 in the 193 of Warped_Filters: calculated), so a
    # lane's eight products to 240 samples
    inv=" && ".join(f"({t}) <= 240 * 1023 && ({t}) >= -240 * 1023" for j in range(4) for l in range(4) for t in [" + ".join(f"$signed(@hp[{j}]@[{19 * (8 * l + k) + 18}:{19 * (8 * l + k)}])" for k in range(8)) + " + 32'sd0"]),
    plant=[("(PW+9)'(4)) >>> 3", "(PW+9)'(3)) >>> 3"), ('h3_v <= h2_v;', 'h3_v <= h2_v || h2_q;')])



# K60-292: a tap only as wide as its place needs, a 128 on tap 0 (horizontal) or 7 (vertical) copied, one product in the blend. That the taps are in
# these ranges is the `hold`: proven for every clock from the tables, which are part of the block, and for every phase, filter and warp offset
def tap_range(r, n, wide, copy):                       # @r@ holds n x 8 taps of 9 bits, the last one lowest (n = 0: @r[t]@ one each); copy: the tap that may be 128 instead
    lim = [(-8, 7), (-32, 31), (-128, 127), (-256, 255), (-256, 255), (-128, 127), (-32, 31), (-8, 7)] if wide else [(-4, 2), (-16, 14), (-32, 30), (0, 254), (0, 126), (-32, 30), (-16, 14), (-4, 2)]
    at_ = lambda k: 9 * (8 * n - 1 - k)
    w = lambda k: f"@{r}@[{at_(k) + 8}:{at_(k)}]" if n else f"@{r}[{k}]@"
    low = lambda k: f"@{r}@[{at_(k)}]" if n else f"@{r}[{k}]@[0]"
    return " && ".join(f"(($signed({w(8 * l + t)}) >= {a} && $signed({w(8 * l + t)}) <= {b}" + ("" if wide else f" && !{low(8 * l + t)}") + ")" + (f" || {w(8 * l + t)} == 128)" if t == copy else ")") for l in range(n or 1) for t, (a, b) in enumerate(lim))


def tap_form(n, wide, copy):                           # the same as free bits: n x 8 taps, the last one lowest. (width, text) for `form`
    bits = [(4, 0), (6, 0), (8, 0), (9, 0), (9, 0), (8, 0), (6, 0), (4, 0)] if wide else [(2, 1), (4, 1), (5, 1), (7, 1), (6, 1), (5, 1), (4, 1), (2, 1)]      # free bits, and a 0 below them
    out, b = [], 0
    for _ in range(n):
        for t in range(7, -1, -1):
            k, z = bits[t]; sign = "1'b0" if not wide and t in (3, 4) else f"@@[{b + k - 1}]"
            x = f"{{{{{9 - k - z}{{{sign}}}}}, @@[{b + k - 1}:{b}]{', ' + str(z) + chr(39) + 'b0' if z else ''}}}" if k + z < 9 or z else f"@@[{b + k - 1}:{b}]"
            b += k
            if t == copy:
                x = f"(@@[{b}] ? 9'd128 : {x})"; b += 1
            out.insert(0, x)
    return b, "{" + ", ".join(out) + "}"


for hw8 in (2, 0, 1):
    ns = 8 if hw8 == 1 else 4
    CASES[f"mc_filt_taps_hw8_{hw8}"] = dict(mod="mc_filt", src=["px_pkg", "mc_tables_pkg", "mc_filt"], par=f"-G HW8={hw8}", cut=1, quick=5, mem=8, legal="{1'b0, wt0} + {1'b0, wt1} == 6'd16",
        gone={f"{x}_wt1": f"5'd16 - @{x}_wt0@" for x in "pqvx"},
        same=[("mc_tables_pkg", "return WARPED_FILTERS[{offs, t}];", "return (offs <= 8'd192) ? WARPED_FILTERS[{offs, t}] : 8'sd0;")],      # never read there: mc_filt's own check in simulation
        hold=" && ".join([f"@{x}@ <= 5" for x in ("p_fidx", "p_fidy", "q_fidy", "v_fidy")] + [f"@{x}_wt0@ <= 16" for x in "pqvx"] + [tap_range("tx", 0, False, 0), tap_range("ty", 0, False, 7), tap_range("qty", 0, False, 7), tap_range("vty", 0, False, 7)]
                         + [tap_range(f"htap[{j}]", 4, j < 2 or hw8 != 2, 0) for j in range(ns)] + [tap_range(f"vtap[{j}]", 4, j < 2 or hw8 != 2, 7) for j in range(4)]),
        # the blend, f_d, is the same text in every build: asked in one
        split={r"hp\[\d\]": 19, r"vp\[\d\]": 25, "f_d": [544] + [10] * 16 + [23]}, only="" if hw8 == 2 else r"^(?!f_d$)", by=("f_d", [f"@x_wt0@ == {k}" for k in range(17)]),
        form={**{f"htap[{j}]": tap_form(4, j < 2 or hw8 != 2, 0) for j in range(ns)}, **{f"vtap[{j}]": tap_form(4, j < 2 or hw8 != 2, 7) for j in range(4)}},      # what `hold` proves of them
        plant=[("w0s * (p0 - p1) + 22'sd128", "w0s * (p0 - p1) + 22'sd127"), ("1, 6: tap_n = 9'(signed'({v[4:1], 1'b0}))", "1, 6: tap_n = 9'(signed'({v[3:1], 1'b0}))"), ("copy = on && !v[8] && v[7]", "copy = on && v[7]")][hw8 != 2:])



# K60-292: the global motion products take the 14 bits of 5.9.25 (reg_bus_pkg::reg_gm gives such a header back unchanged). With type IDENTITY the
# products and sums are not read: g_p* when they are added (gv[2]), g_xc and g_yc when they are rounded (gv[3])
SYN = (ROOT / "rtl" / "syn_pkg.sv").read_text()
GM = sum(int(m[1] or 0) + 1 for m in re.finditer(r"^\s*logic\s*(?:signed\s*)?(?:\[(\d+):0\])?\s*\w+;", SYN[SYN.index("gm_params;") + 10:SYN.index("} ihdr_t;")], re.M))      # its lowest bit in ihdr


def gm_ok(typ, word, low, j):                          # element j of a model: 5.9.25, or anything where the type is IDENTITY (an intra frame's cleared header)
    one = 65536 if j in (2, 5) else 0
    return f"({typ} == 0 || ($signed({word}) >= {one - 8192} && $signed({word}) <= {one + 8192} && !{low}))"


GT = GM + 1008                                         # gm_type lies above it
CASES["mv_stack_gm"] = dict(mod="mv_stack", src=["px_pkg", "syn_pkg", "blk_tables_pkg", "cdf_map_pkg", "mv_stack"], par="", cut=1, names=1,
    legal=" && ".join(gm_ok(f"ihdr[{GT + 2 * r} +: 2]", f"ihdr[{k} +: 24]", f"ihdr[{k}]", j) for r in range(7) for j in range(2, 6) for k in [GM + 24 * (6 * r + j)]),
    hold="!(@gv@[0] && @gv@[1]) && " + " && ".join(gm_ok("@g_typ@", f"@gp[{j}]@", f"@gp[{j}]@[0]", j) for j in range(2, 6)),
    dead={**{f"g_p{k}": "!(@gv@[2] && @g_typ@ != 0)" for k in (1, 2, 3, 4)}, **{k: "!(@gv@[3] && @g_typ_d@ != 0)" for k in ("g_xc", "g_yc")}},
    plant=[("gm_half(gp[3]) * 31'(g_y)", "gm_half(gp[3]) * 31'(g_y - 17'sd1)"), ("signed'(v[14:1])", "signed'(v[13:1])")])
CASES["mv_stack_gm"]["only"] = r"^(?!g_p[1-4]$)"          # the products by themselves, with the models written as `hold` above proves them (where the type is IDENTITY they are dead)
CASES["mv_stack_gm_products"] = {**CASES["mv_stack_gm"], "only": r"^g_p[1-4]$", "hold": "!(@gv@[0] && @gv@[1])",
    "form": {f"gp[{j}]": (14, "{{9{@@[13]}}, @@, 1'b0}" + (" + 24'd65536" if j in (2, 5) else "")) for j in range(2, 6)}, "plant": CASES["mv_stack_gm"]["plant"][:1]}
CASES["mv_stack_gm"]["plant"] = [("g_xc <= ", "g_xc <= 44'd1 + ")]
# K60-292: a warp sample in 12 bits. `hold` is the scan (S_WS to S_WS_P): the position asked about is beside the block, never farther than its width to the right
_e = re.search(r"typedef enum logic \[7:0\] \{(.*?)\}", re.sub(r"//[^\n]*", "", (ROOT / "rtl" / "blk_syntax.sv").read_text()), re.S)[1]
_st = {n.strip(): k for k, n in enumerate(_e.split(","))}
_bs = [(1, 1), (1, 2), (2, 1), (2, 2), (2, 4), (4, 2), (4, 4), (4, 8), (8, 4), (8, 8), (8, 16), (16, 8), (16, 16), (16, 32), (32, 16), (32, 32), (1, 4), (4, 1), (2, 8), (8, 2), (4, 16), (16, 4)]      # in 4x4, by bsize
_w, _h = (" : ".join(f"@bs@ == {k} ? {x[i]}" for k, x in enumerate(_bs)) + " : 1" for i in (0, 1))
_ws = lambda r: "(" + " || ".join(f"@{r}@ == {_st[x]}" for x in ("S_WS_W", "S_WS_W2", "S_WS_R", "S_WS_P")) + ")"
WS_AT = (f"@bs@ <= 21 && @bw4@ == ({_w}) && @bh4@ == ({_h}) && !{_ws('lit_ret')} && !{_ws('seg_ret')} && (!{_ws('st')} || (((@br@ - @nb_row@) & 8191) == 1 && ((@nb_col@ - @bc@ + 1) & 8191) <= ({_w}) + 1)"
         f" || (((@bc@ - @nb_col@) & 8191) == 1 && ((@nb_row@ - @br@) & 8191) < ({_h})))")
CASES["blk_warp_sample"] = dict(mod="blk_syntax", names=1, src=["px_pkg", "syn_pkg", "cdf_map_pkg", "blk_tables_pkg", "tx_tables_pkg", "*"], par="", cut=1, mem=16, legal="bsize <= 21", hold=WS_AT, ext={k: "s" for k in ("ls_sx", "ls_sy", "ls_dx", "ls_dy")},
    inv="@ws_ent@[12:8] <= 5'd21",                      # the neighbour's record: its block size is one of the 22
    dead={k: "!@ls_go@ || @ls_z@" for k in ("ls_sx", "ls_sy", "ls_dx", "ls_dy")}, only=r"^(hold|ls_(?!1|v).*|nb_row|nb_col|st)$",
    plant=[("nb_col <= bc + MIW'(bw4); end", "nb_col <= bc + MIW'({bw4, 2'b00}); end"), ("ls_dx <= 12'(dx)", "ls_dx <= 12'(11'(dx))")])
# the products by themselves, when the sample is taken and when it is not (its difference is dead then)
_wp = {**CASES["blk_warp_sample"], "only": r"^ls_(1|v)\["}
CASES["blk_warp_sample_products"] = {**_wp, "legal": "bsize <= 21 && @ls_go@ && !@ls_z@", "dead": {}, "plant": [("ls_product(ls_sx, ls_dy)", "ls_product(ls_sx, ls_dx)")]}
CASES["blk_warp_sample_dropped"] = {**_wp, "legal": "bsize <= 21 && !(@ls_go@ && !@ls_z@)", "plant": []}


def sh(cmd, cwd, limit=None):
    return subprocess.run([str(c) for c in cmd], cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=limit)


def yosys(d, name, script):
    (d / f"{name}.ys").write_text(script)
    r = sh([BIN / "yosys", "-m", "slang", "-q", f"{name}.ys"], d)
    if r.returncode:
        sys.exit(f"equiv_width: yosys, {d / name}.ys: {r.stdout[-1500:]}")


def side(d, c, k, texts, common):
    """One copy: elaborated, its registers found. -> ports, registers (name: width, signed)"""
    for n, t in texts.items():
        (d / f"{k}_{n}.sv").write_text(t.replace('(* keep_hierarchy = "yes" *)', ""))       # for the proof the block is one module
    m = c["mod"]
    yosys(d, k, f"read_slang -D SYNTHESIS --top {m} {c['par']} {' '.join(f'{k}_{n}.sv' for n in texts)}\nhierarchy -top {m}\nproc; flatten; opt_clean {'' if c.get('names') else '-purge'}; {'opt_mem; opt_mem_priority; memory_share; memory_collect; memory_map t:$mem_v2 r:SIZE<=%d %%i; ' % c['mem'] if c.get('mem') else 'memory_map; '}opt_clean\n"
                f"rename {m} {k}_m\nwrite_rtlil {k}.il\nwrite_json {k}.json\n")
    j = json.loads((d / f"{k}.json").read_text())["modules"][f"{k}_m"]
    q = {b: k for k, x in enumerate(j["cells"].values()) if "dff" in x["type"] for b in x["connections"]["Q"]}      # bit: its register
    ports = {n: (len(p["bits"]), p["direction"], j["netnames"][n].get("signed", 0)) for n, p in j["ports"].items()}
    nets = [(n, v) for n, v in j["netnames"].items() if not v.get("hide_name") and n not in ports and all(b in q for b in v["bits"])]
    # a net may be another name for bits of several registers: every bit once, under the name with the fewest registers and the most bits, of two equal ones that both copies use
    regs, seen = {}, set()
    for n, v in sorted(nets, key=lambda x: (len({q[b] for b in x[1]["bits"]}), -len(x[1]["bits"]), x[0].split("[")[0].split(".")[-1] not in common, x[0])):
        if not seen & set(v["bits"]):
            regs[n] = (len(v["bits"]), v.get("signed", 0)); seen |= set(v["bits"])
    for n, v in j["netnames"].items():                       # wires of the case, compared and cut like registers
        if re.fullmatch(c.get("wires", "(?!)"), n):
            if len(set(v["bits"])) != len(v["bits"]) or any(b in seen or not isinstance(b, int) for b in v["bits"]):      # cut, such a net would have several values at once
                sys.exit(f"equiv_width: {k}: the wire {n} has a constant bit, a bit twice, or one of a register: it cannot be cut")
            seen |= set(v["bits"]); regs[n] = (len(v["bits"]), v.get("signed", 0))
    lost = len(set(q) - seen - {b for x in j["ports"].values() for b in x["bits"]})
    if lost:
        print(f"  {k}: {lost} register bits without a name of their own: not asked about, free in both copies", flush=True)
    return ports, regs


def signed_names(text):
    """The names declared `logic signed`: the front end does not pass it on"""
    n = set()
    for m in re.finditer(r"\blogic\s+signed\b((?:\s*\[[^\]]*\])*)([^;]*);", re.sub(r"//[^\n]*", "", text)):
        n |= {re.match(r"\s*(\w+)", x)[1] for x in re.sub(r"\[[^\]]*\]|=[^,]*", "", m[2]).split(",") if re.match(r"\s*\w+\s*$", x)}
    return n


def widen(name, new, wo, wn, signed, ext):
    """the new word as the old one has it"""
    e = ext.get(name, ext.get(name.split("[")[0]))
    if e is None:
        e = str(wn // 10) if wo != wn and wo % 12 == 0 and wn % 10 == 0 and wo // 12 == wn // 10 else "s" if signed else "u"
    if wo == wn:
        return new
    if wo < wn:
        sys.exit(f"equiv_width: {name}: the new word has more bits ({wn}) than the old one ({wo})")
    if e == "low":                                       # the new word is the old one without its low bits, which are 0
        return f"{{{new}, {wo - wn}'d0}}"
    if "/" in str(e):
        out, at, got = [], 0, 0
        for f in e.split():
            m = re.fullmatch(r"(?:(\d+)x)?(\d+)/(\d+)(s?)", f); x, y = int(m[2]), int(m[3])
            for _ in range(int(m[1] or 1)):
                out.append((f"{{{x - y}{{{new}[{at + y - 1}]}}}}, " if m[4] else f"{x - y}'d0, ") * (x > y) + f"{new}[{at + y - 1}:{at}]"); at += y; got += x
        if (got, at) != (wo, wn):
            sys.exit(f"equiv_width: {name}: {wo} and {wn} bits, the fields of `ext` give {got} and {at}")
        return "{" + ", ".join(reversed(out)) + "}"
    if e == "ones":
        return f"{{{{{wo - wn}{{1'b1}}}}, {new}}}"
    n = int(re.sub(r"\D", "", str(e)) or 1); s = str(e).endswith("s"); a, b = wo // n, wn // n
    if wo % n or wn % n:
        sys.exit(f"equiv_width: {name}: {wo} and {wn} bits are not {n} words; give its `ext`")
    return "{" + ", ".join((f"{{{a - b}{{{new}[{b * i + b - 1}]}}}}, " if s else f"{a - b}'d0, ") * (a > b) + f"{new}[{b * i + b - 1}:{b * i}]" for i in reversed(range(n))) + "}"


def prove(name, c, a, plant):
    d = ROOT / "build" / "equiv_width" / (name + (f"_plant{plant}" if plant else "")); d.mkdir(parents=True, exist_ok=True)
    src = []
    for s in c["src"]:
        src += [s] if "*" not in s else sorted(p.stem for p in (ROOT / "rtl").glob(s + ".sv") if p.stem not in src)
    new, old = {}, {}
    for s in src:
        new[s] = (ROOT / "rtl" / f"{s}.sv").read_text()
        r = subprocess.run(["git", "show", f"{a.old}:rtl/{s}.sv"], cwd=ROOT, capture_output=True, text=True)
        if r.returncode == 0:
            old[s] = r.stdout
    for m, x, y in c.get("same", []):
        for k in (old, new):
            if k[m].count(x) != 1:
                sys.exit(f"equiv_width: {name}: the text to replace in both copies is not there once: {x}")
            k[m] = k[m].replace(x, y)
    if plant:
        x, y = c["plant"][plant - 1]
        if new[c["mod"]].count(x) < 1:
            sys.exit(f"equiv_width: {name}: the text to plant the error in is gone: {x}")
        new[c["mod"]] = new[c["mod"]].replace(x, y)
    common = set(re.findall(r"\w+", old.get(c["mod"], ""))) & set(re.findall(r"\w+", new[c["mod"]]))
    po, ro = side(d, c, "old", old, common); pn, rn = side(d, c, "new", new, common)
    sgn = signed_names(new[c["mod"]])
    rn = {r: (w, r.split("[")[0].split(".")[-1] in sgn) for r, (w, _) in rn.items()}
    dead = c.get("dead", {}); dead = dead if isinstance(dead, dict) else dict.fromkeys(*dead)
    ext = c.get("ext", {}); eq = []; decl = []; co = []; cn = []; skipped = []
    if set(po) != set(pn):
        sys.exit(f"equiv_width: {name}: other ports: {set(po) ^ set(pn)}")
    for p, (wn, dr, sg) in pn.items():
        wo = po[p][0]
        if dr == "input":
            if p == "clk":
                x = "clk"
            elif p in ("bd", "bit_depth"):
                x = "bd"
            else:
                x = p; kind = "(* anyconst *)" if p in c.get("const", []) else "(* anyseq *)"
                decl.append(f"  {kind} wire [{wn - 1}:0] {p};")
            w = x if x != p or p in ("clk", "rst") else widen(p, p, wo, wn, sg, ext)
            co.append(f".{p}({w})"); cn.append(f".{p}({x})")
        else:
            decl.append(f"  wire [{wo - 1}:0] o_{p}; wire [{wn - 1}:0] n_{p};"); co.append(f".{p}(o_{p})"); cn.append(f".{p}(n_{p})")
            w = widen(p, f"n_{p}", wo, wn, sg, ext); eq.append((p, f"o_{p} == {w}"))
    top = {c["join"](r): r for r in rn if r not in ro and c["join"](r)} if "join" in c else {}        # lower half: upper half
    renames = {"old": "", "new": ""}; both = [r for r in rn if r in ro]
    low = {t: l for l, t in top.items()}
    at = lambda text, q: re.sub(r"@([^@]+)@", lambda m: f"{q}{both.index(m[1])}" if m[1] in both else f"{q.replace('q', 't').replace('c', 't')}{both.index(low[m[1]])}" if m[1] in low else sys.exit(f"equiv_width: {name}: no register {m[1]}"), text)
    for i, r in enumerate(both):
        (wn, sg), wo = rn[r], ro[r][0]; new_q, new_c = f"n_q{i}", f"c{i}"
        if r in top:
            wt = rn[top[r]][0]; new_q, new_c = f"n_j{i}", f"j{i}"
            renames["new"] += f"rename \\{top[r]} \\qt{i}_\n"
            decl.append(f"  wire [{wt - 1}:0] n_t{i}; (* anyseq *) wire [{wt - 1}:0] t{i}; wire [{wn - 1}:0] n_q{i}; (* anyseq *) wire [{wn - 1}:0] c{i};\n"
                        f"  wire [{wt + wn - 1}:0] n_j{i} = {{n_t{i}, n_q{i}}}; wire [{wt + wn - 1}:0] j{i} = {{t{i}, c{i}}};")
            cn.append(f".qt{i}_(n_t{i})"); cn.append(f".\\qt{i}_.i (t{i})")
        for k in ("old", "new"):
            renames[k] += f"rename \\{r} \\q{i}_\n"
        decl.append(f"  wire [{wo - 1}:0] o_q{i};" + (f" wire [{wn - 1}:0] n_q{i};" if r not in top else "")); co.append(f".q{i}_(o_q{i})"); cn.append(f".q{i}_(n_q{i})")
        wj = wn + (wt if r in top else 0); sg = sg or r in top
        w = widen(r, new_q, wo, wj, sg, ext); eq.append((r, f"o_q{i} == {w}"))
        if re.fullmatch(c.get("wires", "(?!)"), r) and wo == wn and wn > 10:                          # an array of samples: one question each
            eq[-1:] = [(r, f"o_q{i}[{k} +: 10] == n_q{i}[{k} +: 10]") for k in range(0, wn, 10)]
        for x, k in c.get("split", {}).items():
            if re.fullmatch(x, r) and wo == wn:
                k = k if isinstance(k, list) else [k] * (wn // k)
                if sum(k) != wn:
                    sys.exit(f"equiv_width: {name}: {r} has {wn} bits, the pieces {sum(k)}")
                eq[-1:] = [(r, f"o_q{i}[{sum(k[:j])} +: {z}] == n_q{i}[{sum(k[:j])} +: {z}]") for j, z in enumerate(k)]
        if "cut" in c:
            wide = widen(r, new_c, wo, wj, sg, ext)
            if r in dead:
                decl.append(f"  (* anyseq *) wire [{wo - 1}:0] f{i};"); wide = f"({at(dead[r], 'c')}) ? f{i} : {wide}"; eq[-1] = (r, f"({at(dead[r], 'n_q')}) || o_q{i} == {w}")
            fw, fx = c.get("form", {}).get(r, (wn, "@@"))
            decl.append("" if r in top else f"  (* anyseq *) wire [{wn - 1}:0] c{i};" if fx == "@@" else f"  (* anyseq *) wire [{fw - 1}:0] h{i}; wire [{wn - 1}:0] c{i} = {fx.replace('@@', f'h{i}')};"); cn.append(f".\\q{i}_.i (c{i})"); co.append(f".\\q{i}_.i ({wide})")
    for i, (r, x) in enumerate((r, x) for r, x in c.get("gone", {}).items() if r in ro):        # an older change may have dropped it before `--old`
        w = ro[r][0]; renames["old"] += f"rename \\{r} \\qg{i}_\n"
        decl.append(f"  wire [{w - 1}:0] o_g{i}; wire [{w - 1}:0] g{i} = {at(x, 'c')};"); co.append(f".qg{i}_(o_g{i})"); co.append(f".\\qg{i}_.i (g{i})")
        eq.append((r, f"o_g{i} == ({at(x, 'n_q')})"))
    for i, (r, x) in enumerate((r, x) for r, x in c.get("made", {}).items() if r not in ro):        # one the old module has too is compared like the others
        w = rn[r][0]; renames["new"] += f"rename \\{r} \\qm{i}_\n"
        decl.append(f"  wire [{w - 1}:0] n_m{i}; wire [{w - 1}:0] m{i} = {at(x, 'c')};"); cn.append(f".qm{i}_(n_m{i})"); cn.append(f".\\qm{i}_.i (m{i})")
        eq.append((r, f"n_m{i} == ({at(x, 'n_q')})"))
    for k in ("old", "new"):
        yosys(d, k + "_x", f"read_rtlil {k}.il\ncd {k}_m\n{renames[k]}cd ..\ndffunmap\nexpose {'-cut' if 'cut' in c else ''} w:q*_ {k}_m/o:* %d\nwrite_rtlil {k}_x.il\n")
    if "hold" in c:
        eq.insert(0, ("hold", at(c["hold"], "n_q")))
    n = c["lat"] + 1 if "lat" in c else 1
    todo = [k for k, (r, _) in enumerate(eq) if re.search(c.get("only", ""), r)]
    asm = f"    assume({at(c['legal'], 'c')});\n" + (f"    assume({at(c['hold'], 'c')});\n" if "hold" in c else "")
    if "inv" in c:
        asm += "    assume(" + at(c["inv"], "c") + ");\n"
    (d / "top.sv").write_text("module top(input clk);\n  (* anyconst *) wire b10; wire [3:0] bd = b10 ? 4'd10 : 4'd8; reg [5:0] t = 0; always @(posedge clk) t <= t + (t != 63);\n"
        + "\n".join(decl) + f"\n  old_m u_old({', '.join(co)});\n  new_m u_new({', '.join(cn)});\n"
        + "\n".join(f"  (* keep *) wire e{k} = {e};    // {r}" for k, (r, e) in enumerate(eq))
        + "".join(f"\n  (* keep *) wire by{j} = {at(x, 'c')};" for j, x in enumerate(c.get("by", ("", []))[1])) + f"\n  always @* begin\n{asm}  end\nendmodule\n")
    yosys(d, "top", "read_rtlil old_x.il\nread_rtlil new_x.il\nread_verilog -sv -formal top.sv\nhierarchy -top top\nproc; flatten; async2sync; " + ("opt; " if c.get("names") else "opt -full; ")
          + ("setundef -init -zero; opt -full; " if "lat" in c else "") + "dffunmap; setundef -undriven -zero; opt_clean\nwrite_smt2 " + ("-wires " if a.show or "tie" in c else "") + "top.smt2\n")
    # one question for each register or output and clock; what is answered is known in the questions after it
    t0 = time.time(); end = t0 + a.minutes * 60; bad, open_ = [], []
    q = subprocess.Popen([str(BIN / "bitwuzla"), "--time-limit-per", str(int(min(a.each, c.get("quick", a.each)) * 1000))] + (["--produce-models"] if a.show else []), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1 << 20)
    said = []                                            # everything but the questions
    def say(x, keep=True):
        q.stdin.write(x + "\n")
        if keep:
            said.append(x)
    def alone_(x, *also):                                       # the question alone, first to yices, then to bitwuzla: rearranged sums are decided there, not between push and pop
        for prog in (["yices-smt2", f"--timeout={int(a.each) or 1}"], ["bitwuzla", "--time-limit-per", str(int(a.each * 1000))]):
            r = subprocess.run([str(BIN / prog[0]), *prog[1:]], input="\n".join(said + [f"(assert {y})" for y in also] + [f"(assert (not {x}))", "(check-sat)"]), capture_output=True, text=True).stdout.strip()
            if r in ("sat", "unsat"):
                return r
        return "unknown"
    def ask():
        say("(check-sat)", False); q.stdin.flush(); x = q.stdout.readline().strip()
        if x not in ("sat", "unsat", "unknown"):
            sys.exit(f"equiv_width: {name}: the solver answered {x!r}")
        return x
    comb = lambda r: r == "hold" and "wires" in c or bool(re.fullmatch(c.get("wires", "(?!)"), r))   # no register: a function of the same clock
    arr = dict(re.findall(r"\(define-fun \|top_m (u_(?:old|new)\.[^|]*)\| \(\(state \|top_s\|\)\) (\(Array .*?\)\)) ", (d / "top.smt2").read_text()))
    arr = [m[6:] for m, w in arr.items() if m.startswith("u_old.") and arr.get("u_new." + m[6:]) == w]
    todo += [f"memory {m}" for m in arr if re.search(c.get("only", ""), f"memory {m}")]
    def word(m, side_, t, adr):
        return f"(select (|top_m u_{side_}.{m}| s{t}) {adr})"
    def tied(m, t, adr):
        (aw, wo), (_, wn) = (map(int, re.search(rf"\|top_m u_{k}\.{re.escape(m)}\| \(\(state \|top_s\|\)\) \(Array \(_ BitVec (\d+)\) \(_ BitVec (\d+)\)", smt).groups()) for k in ("old", "new"))
        parts = [f"(_ bv0 {x[:-3]})" if x.endswith("'d0") else "((_ extract {} {}) {})".format(*x[2:-1].split(":"), word(m, "new", t, adr)) for x in widen(m, "@", wo, wn, 0, ext)[1:-1].split(", ")]
        return aw, f"(= {word(m, 'old', t, adr)} (concat {' '.join(parts)}))"
    tie = {m: x for m, x in c.get("tie", {}).items() if m not in arr}; todo += [f"memory {m}" for m in tie]
    E = lambda k, t: f"(|top_n e{k}| s{t})" if isinstance(k, int) else tied(k[7:], t, f"adr{list(tie).index(k[7:])}")[1] if k[7:] in tie else f"(= (|top_m u_old.{k[7:]}| s{t}) (|top_m u_new.{k[7:]}| s{t}))"
    called = lambda k: eq[k][0] if isinstance(k, int) else k
    say("(set-logic QF_AUFBV)"); smt = (d / "top.smt2").read_text(); say(smt)
    for t in range(n + 1):
        say(f"(declare-fun s{t} () |top_s|)\n(assert (|top_h| s{t}))\n(assert (|top_u| s{t}))" + (f"\n(assert (|top_i| s0))\n(assert (|top_is| s0))" if t == 0 else f"\n(assert (|top_t| s{t - 1} s{t}))\n(assert (not (|top_is| s{t})))"))
        if "cut" in c and t == 0:                        # an output that is a register is not cut: equal to start with, like the others
            for k in (k for k, (r, _) in enumerate(eq) if pn.get(r, (0, ""))[1] == "output"):
                say(f"(assert {E(k, 0)})")
            for m in arr:
                say(f"(assert {E(f'memory {m}', 0)})")
            for i, (m, x) in enumerate(tie.items()):
                say(f"(declare-fun adr{i} () (_ BitVec {tied(m, 0, '')[0]}))\n(assert {E(f'memory {m}', 0)})")
                read = at(f"@{x}@", "c") if x in both else f"u_new.{x}"
                say(f"(assert {tied(m, 0, f'(|top_n {read}| s0)')[1]})")
            continue
        if ask() != "sat" and alone_("false") != "sat":                               # nothing legal: everything would be "equal"
            sys.exit(f"equiv_width: {name}: no legal input at clock {t}, or none found in time")
        for k in todo:
            if time.time() > end:
                open_.append((called(k), t)); continue
            say(f"(push 1)\n(assert (not {E(k, t)}))", False); x = ask()
            if x == "sat" and a.show:                    # the example: the inputs and the registers `inv` and `hold` name
                see = [(p, p) for p, v in pn.items() if v[1] == "input" and p != "clk"] + [(q, at(f"@{q}@", "c")) for q in dict.fromkeys(re.findall(r"@([^@]+)@", c.get("inv", "") + c.get("hold", "")))]
                see = [(i, w) for i, w in see if f"|top_n {w}|" in smt]
                for at_t in ([t - 1, t] if pn.get(called(k), (0, ""))[1] == "output" and t else [t] if comb(called(k)) else [max(t - 1, 0)]):      # an output: from the registers of its own clock, or a register itself
                    say("(get-value (" + " ".join(f"(|top_n {w}| s{at_t})" for _, w in see) + '))\n(echo "end")', False); q.stdin.flush()
                    val = re.findall(r" (?:#b([01]+)|(true|false))\)", "".join(iter(lambda: q.stdout.readline().strip('"\n'), "end")))
                    print(f"  {called(k)} at clock {t}, the values of clock {at_t}: " + " ".join(f"{i}={int(v or str(int(b == 'true')), 2):x}" for (i, _), (v, b) in zip(see, val) if v.strip("0") or b == "true"))
            say("(pop 1)", False)
            if x == "unknown" and "by" in c and t and re.fullmatch(c["by"][0], called(k)):      # under one condition after the other, and that there is no other case
                each = [f"(|top_n by{j}| s{t - 1})" for j in range(len(c["by"][1]))]
                with ThreadPoolExecutor(3) as pool:
                    r = list(pool.map(lambda y: alone_(E(k, t), y), each)) + [alone_("false", *(f"(not {z})" for z in each))]
                x = "sat" if "sat" in r else "unknown" if "unknown" in r else "unsat"
            elif x == "unknown":
                x = alone_(E(k, t))
            if x == "unsat":
                say(f"(assert {E(k, t)})")
            else:
                (bad if x == "sat" else open_).append((called(k), t))
                if plant and bad:                        # one is enough
                    break
        if bad:
            break
    q.kill()
    some = lambda l: ", ".join(dict.fromkeys(r for r, _ in l[:40]))[:200]
    v = "DIFFERENT" if bad else "no answer" if open_ else "equal"
    why = f" ({some(bad)} at clock {bad[0][1]}" + (f"; {len(open_)} not answered" if open_ else "") + ")" if bad else f" for {len(open_)} of {len(todo) * (1 if 'cut' in c else n + 1)} questions ({some(open_)})" if open_ else ""
    kind = lambda x: "memories" if x.startswith("memory ") else "outputs" if pn.get(x, (0, ""))[1] == "output" else "rules" if x == "hold" else "registers"
    asked = [called(k) for k in todo]; wrong = {x for x, _ in bad} | {x for x, _ in open_}
    mems = {k: {m[6:] for m in re.findall(r"\(define-fun \|top_m (u_%s\.[^|]*)\| \(\(state \|top_s\|\)\) \(Array" % k, smt)} for k in ("old", "new")}
    alone = sorted(set(rn) - set(both) - set(top.values()) - set(c.get("made", {}))) + sorted(set(ro) - set(both) - set(c.get("gone", {})))
    total = {"registers": sum(kind(r) == "registers" for r, _ in eq) + len(alone), "outputs": sum(kind(r) == "outputs" for r, _ in eq), "memories": len(mems["old"] | mems["new"])}
    table = "; ".join(f"{k} {sum(kind(x) == k for x in asked)} asked, {sum(kind(x) == k and x not in wrong for x in asked)} proven, {n - sum(kind(x) == k for x in asked)} left out" for k, n in total.items())
    if v == "equal" and any(n != sum(kind(x) == k for x in asked) for k, n in total.items()):
        v = "equal where asked"
    out_ = [r for r, _ in eq if r not in asked] + [f"memory {m}" for m in sorted((mems["old"] | mems["new"]) - set(arr) - set(tie))] + alone
    print(f"{name}{f' with planted error {plant}' if plant else ''}: {v}{why}; {table}; {time.time() - t0:.0f} s" + (f"\n  left out: {', '.join(out_)}"[:1500] if out_ and not plant else ""), flush=True)
    return v == "DIFFERENT" if plant else v.startswith("equal")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("cases", nargs="*"); p.add_argument("--old", help="the commit with the wide block"); p.add_argument("--list", action="store_true")
    p.add_argument("--plant", action="store_true"); p.add_argument("--show", action="store_true", help="print an example for every difference (hexadecimal, what is 0 left out)")
    p.add_argument("--minutes", type=float, default=30, help="for one proof")
    p.add_argument("--each", type=float, default=60, help="seconds for one question")
    a = p.parse_args()
    if a.list or not a.cases:
        return print("\n".join(f"{n:22s} {c['mod']} {c['par']}" for n, c in CASES.items()))
    if not a.old:
        p.error("--old is needed")
    names = [n for n in CASES if "all" in a.cases or any(n == x or n.startswith(x + "_") and x not in CASES for x in a.cases)]
    if not names:
        p.error("no such case")
    ok = []
    for n in names:                                     # a planted error says nothing about a proof that did not end in "equal"
        ok.append(prove(n, CASES[n], a, 0) and (not a.plant or all([prove(n, CASES[n], a, k + 1) for k in range(len(CASES[n]["plant"]))])))
    sys.exit(0 if all(ok) else 1)


if __name__ == "__main__":
    main()
