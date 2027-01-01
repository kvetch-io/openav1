#!/usr/bin/env python3
"""A block's netlist on other memories than synth/chip/chip_mems.cc's: to try tools/chip_mbist.py on tables of another kind (docs/chip-test.md, K60-305).

  chip_mbist_other.py ihp|low[:OWN] <in.v> <mems.tsv> <out.v> <table>

ihp  the two-port memories of the open IHP SG13G2 kit, RM_IHPSG13_2P_256x32/x16_c2_bm_bist, up to 256 words: port A writes, port B reads, wide words are made of several. The pins and what
     they do are read from the kit's Verilog models: one enable for the memory, one for writing, one for reading, a mask, and a second set of all of them for a self-test. No way round for scan
low  made up: enables active low, a write mask of 8 bits a line where the block's enables allow it, and by turns nothing of its own, test pins, a way round for scan, and both. Every third one
     gives its data a clock later: the block would not work with that, the self-test has to. low:mux and so on: all of them alike"""
import csv, re, sys
kind, src, mems, out, tab = sys.argv[1:]; kind, _, only = kind.partition(":"); s = open(src).read(); T = {l["name"]: l for l in csv.DictReader(open(mems), delimiter="\t")}
NAME = r"(?:\\\S+ |[A-Za-z_][\w$]*(?=[\s(]))"; rows = {}; new = []; k = [0]; low = {}; esc = lambda x: x + " " if x[:1] == "\\" else x
bus = lambda v: "{" + ", ".join(esc(x) for x in reversed(v)) + "}" if len(v) > 1 else esc(v[0])
def inv(x):
    if x in ("1'b0", "1'b1"): return "1'b1" if x == "1'b0" else "1'b0"
    if x not in low: k[0] += 1; new.append(f"  wire ot_{k[0]};\n  INV_X1 ot_i{k[0]} (.A({esc(x)}), .ZN(ot_{k[0]}));"); low[x] = f"ot_{k[0]}"
    return low[x]
def one(m):
    l = T[m[1]]; W, B = int(l["depth"]), int(l["width"]); n = m[2].strip().lstrip("\\"); p = {}
    if not re.fullmatch(r"sR\d+x\d+ W\d+x\d+ ?", l["ports"]): sys.exit(f"{m[1]}: {l['ports']}: only one port to read and one to write")
    for a, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[3]): v = v.strip(); p[a] = [x.strip() for x in v[1:-1].split(",")][::-1] if v[:1] == "{" else [v]
    r = []
    if kind == "ihp":
        if W > 256: sys.exit(f"{m[1]}: {W} words")
        at = 0; z = lambda v, w, c: v + [c] * (w - len(v))
        while at < B:
            w = 32 if B - at > 16 else 16; c = f"RM_IHPSG13_2P_256x{w}_c2_bm_bist"; e = min(at + w, B); q = p["R0_Q"][at:e]
            for j in range(len(q), w): k[0] += 1; new.append(f"  wire ot_{k[0]};"); q.append(f"ot_{k[0]}")
            f = {"A_CLK": p["W0_CLK"], "A_MEN": ["1'b1"], "A_WEN": ["1'b1"], "A_REN": ["1'b0"], "A_ADDR": z(p["W0_A"], 8, "1'b0"), "A_DIN": z(p["W0_D"][at:e], w, "1'b0"), "A_BM": z(p["W0_EN"][at:e], w, "1'b0"), "A_DLY": ["1'b1"],
                 "B_CLK": p["R0_CLK"], "B_MEN": p["R0_EN"], "B_WEN": ["1'b0"], "B_REN": ["1'b1"], "B_ADDR": z(p["R0_A"], 8, "1'b0"), "B_DIN": ["1'b0"] * w, "B_BM": ["1'b0"] * w, "B_DOUT": q, "B_DLY": ["1'b1"]}
            for P in "AB":
                for x, wd in (("CLK", 1), ("EN", 1), ("MEN", 1), ("WEN", 1), ("REN", 1), ("ADDR", 8), ("DIN", w), ("BM", w)): f[f"{P}_BIST_{x}"] = ["1'b0"] * wd
            r.append(f"  {c} \\{n}/{at}  (" + ", ".join(f".{a}({bus(v)})" for a, v in f.items()) + ");"); at = e
            t = lambda P, fs: ",".join(f"{a}={P}_{b},t{a}={P}_BIST_{b}" for a, b in fs) + f",tsel={P}_BIST_EN"
            rows[c] = ["ram", 256, w, 1, "W:" + t("A", (("clk", "CLK"), ("en", "MEN"), ("we", "WEN"), ("mask", "BM"), ("a", "ADDR"), ("d", "DIN"))) + " R:" + t("B", (("clk", "CLK"), ("en", "MEN"), ("re", "REN"), ("a", "ADDR"))) + ",q=B_DOUT", "mux", "-"]
    else:
        i = len(rows); own = only or ("-", "mux", "bypass", "mux,bypass")[i % 4]; en = p["W0_EN"]; g = 8 if B % 8 == 0 and all(len(set(en[j:j + 8])) == 1 for j in range(0, B, 8)) else 1; c = f"tm_{i}"
        f = {"CLK": p["R0_CLK"], "CENA": [inv(p["R0_EN"][0])], "AA": p["R0_A"], "QA": p["R0_Q"], "CENB": ["1'b0"], "AB": p["W0_A"], "DB": p["W0_D"], "WENB": [inv(x) for x in en[::g]]}
        t = lambda fs: ",".join(f"{a}={'!' if b in ('CENA', 'CENB', 'WENB') else ''}{b}" + (f",t{a}={'!' if b in ('CENA', 'CENB', 'WENB') else ''}T{b}" if "mux" in own else "") for a, b in fs)
        ends = (",tsel=!TENN" if "mux" in own else "") + (",byp=BYP" if "bypass" in own else "")
        if "mux" in own: f.update({"T" + x: ["1'b0"] * len(f[x]) for x in ("CENA", "AA", "CENB", "AB", "DB", "WENB")}); f["TENN"] = ["1'b1"]
        if "bypass" in own: f["BYP"] = ["1'b0"]
        r.append(f"  {c} {m[2]} (" + ", ".join(f".{a}({bus(v)})" for a, v in f.items()) + ");")
        rows[c] = ["ram", W, B, 2 if i % 3 == 2 else 1, f"R:clk=CLK,{t((('en', 'CENA'), ('a', 'AA')))},q=QA{ends} W:clk=CLK,{t((('en', 'CENB'), ('mask', 'WENB'), ('a', 'AB'), ('d', 'DB')))}{ends.replace(',byp=BYP', '')}", own, "-"]
    return "\n".join(r)
s = re.sub(rf"^[ \t]*(csram_\d+)\s+({NAME})\s*\(([^;]*?)\)\s*;", one, s, flags=re.M | re.S); j = s.rindex("endmodule"); i = s.index(";", s.index("module ")) + 1
wires = [x for y in new for x in y.split("\n") if x.startswith("  wire")]; cells = [x for y in new for x in y.split("\n") if not x.startswith("  wire")]
open(out, "w").write(s[:i] + "\n" + "\n".join(wires) + s[i:j] + "\n".join(cells) + "\nendmodule\n")
open(tab, "w").write("\n".join("\t".join(map(str, r)) for r in [["cell", "kind", "words", "bits", "latency", "ports", "own", "content"]] + [[c, *r] for c, r in rows.items()]) + "\n"); print(f"{kind}: {len(rows)} kinds of memories")
