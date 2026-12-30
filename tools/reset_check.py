#!/usr/bin/env python3
"""reset_check.py [--test] [file.sv ..]: a register whose name says valid, busy, state or pending has a reset (K60-293, BUG-103).

BUG-103: recon_top's p_valid was set and cleared by states of an FSM and by nothing else. A reset in the middle of an add left it at 1. Every
simulation starts it at 0 and the card does too, so nothing showed it. The rule: in rtl/*.sv, a register assigned with <= whose name matches NAMES has at
least one assignment under a reset (`if (rst..)`, `if (!aresetn..)`), or one whose right side contains the reset (`v <= x && !rst`), or one that stands
under no condition at all: such a register takes a new value at every clock, so a reset held as long as docs/datasheet.md says empties it with what
feeds it. What is left can hold a stale 1 for ever, as p_valid did: an error unless rtl/reset_waivers.txt names it, one a line: `file.sv name  reason`. A waiver that matches nothing is an error too.
It reads the text, not the elaborated design: it does not see whether that reset reaches the register in every case. The three-valued run of the mapped
netlist does (docs/datasheet.md, Reset)."""
import re
import sys
from pathlib import Path

NAMES = re.compile(r"(valid|busy|state|pend|pending)(_?[a-z]?\d*|_[a-z]+)?$|_v\d*$|^v\d*$")
RESET = re.compile(r"\b(rst\w*|aresetn|quit)\b")
SIM = re.compile(r"`ifndef SYNTHESIS\b.*?`endif", re.S)      # (its `else is rare enough to be looked at by hand)


def clean(s):
    s = re.sub(r'"(?:\\.|[^"\\])*"', '""', re.sub(r"/\*.*?\*/", " ", re.sub(r"//[^\n]*", "", s), flags=re.S))
    return SIM.sub(lambda m: "\n" * m.group(0).count("\n"), s)


TOK = re.compile(r"\b(?:begin|end|endcase|case[xz]?|unique|if|else|for|fork|join)\b|[();]|[A-Za-z_][\w$.]*(?:\s*\[[^\[\]]*(?:\[[^\[\]]*\][^\[\]]*)*\])*(?:\.\w+)*\s*<=(?!=)")


def block(s, i):
    """The end of the statement that starts at i."""
    depth = par = 0
    for m in re.compile(r"\b(begin|end|case[xz]?|endcase)\b|[();]").finditer(s, i):
        t = m.group(0)
        if t == "(": par += 1
        elif t == ")": par -= 1
        elif t in ("begin", "case", "casez", "casex"): depth += 1
        elif t in ("end", "endcase"):
            depth -= 1
            if depth == 0: return m.end()
        elif t == ";" and depth == 0 and par == 0: return m.end()
    return len(s)


ASSIGN = re.compile(r"(?:^|(?<=[;)\s:]))([A-Za-z_]\w*)((?:\s*\[[^;=<]*?\])*(?:\.\w+)*)\s*<=\s*([^;]*);")


def check(text):
    """{name: line} of the registers without a reset."""
    s, seen, good = clean(text), {}, set()
    for a in re.finditer(r"\balways_ff\s*@\s*\([^)]*\)", s):
        b, e = a.end(), block(s, a.end())
        resets, conds = [], []                               # the statements under a reset; those under any condition
        for m in re.compile(r"\b(?:if|case[xz]?)\s*\(|\belse\b").finditer(s, b, e):
            j = m.end()
            if m.group(0)[0] == "c": conds.append((j, block(s, m.start()))); continue
            p = m.group(0) != "else"
            while p and j < e:
                p += (s[j] == "(") - (s[j] == ")"); j += 1
            conds.append((j, block(s, j)))
        for m in re.compile(r"\bif\s*\(").finditer(s, b, e):
            p, j = 1, m.end()
            while p and j < e:
                p += (s[j] == "(") - (s[j] == ")"); j += 1
            c = s[m.end():j - 1]
            if re.search(r"(?<![!~\w])\s*\brst\w*\b|[!~]\s*aresetn\b", c) and not re.search(r"[!~]\s*rst\w*", c):
                resets.append((j, block(s, j)))
        for m in ASSIGN.finditer(s, b, e):
            n = m.group(1) + "".join(re.findall(r"\.\w+", m.group(2)))
            last = n.split(".")[-1]
            if not NAMES.search(last): continue
            seen.setdefault(n, s.count("\n", 0, m.start(1)) + 1)
            if RESET.search(m.group(3)) or not any(p <= m.start() < q for p, q in conds) or any(p <= m.start() < q for p, q in resets): good.add(n)
        for p, q in resets:                                  # '{default: ..} or a whole record cleared
            for m in ASSIGN.finditer(s, p, q): good.add(m.group(1))
    return {n: l for n, l in seen.items() if n not in good and n.split(".")[0] not in good}


def test():
    T = [("if (rst) a_valid <= 0; else a_valid <= x;", 0), ("case (st) A: p_valid <= 1; B: p_valid <= 0; endcase", 1), ("q_v <= p && !rst;", 0),
         ("if (rst) begin b <= 0; end else busy <= 1;", 1), ("if (!rst) busy <= x;", 1), ("busy <= 0; if (go) busy <= 1;", 0), ("if (go) begin busy <= 0; end busy_v <= x;", 1), ("s2_v <= s1_v; if (a) b <= c; else begin s1_v <= 1; end", 1), ("busy <= x; if (rst) begin c <= 0; busy <= 0; end", 0),
         ("if (rst) begin p.v <= 0; end else p.v <= x;", 0), ("p <= x; p.v <= y;", 0), ("if (h) p <= x; if (g) p.v <= y;", 1), ("if (rst) begin v[0] <= 0; end v[i] <= y;", 0),
         ("if (rst || go) state <= 0; else state <= n;", 0), ("if (a <= b) data <= q;", 0)]
    bad = [t for t, n in T if len(check("module m; always_ff @(posedge clk) begin " + t + " end endmodule")) != n]
    print(f"reset_check: {len(T) - len(bad)} of {len(T)} cases right", *bad, sep="\n  "); return bool(bad)


def main():
    if "--test" in sys.argv: return test()
    root = Path(__file__).resolve().parent.parent
    files = [Path(f) for f in sys.argv[1:]] or [f for f in sorted((root / "rtl").glob("*.sv")) if not f.name.endswith(("_tb_top.sv", "_wrap.sv"))]
    w = {}
    wf = root / "rtl" / "reset_waivers.txt"
    for l in wf.read_text().splitlines() if wf.exists() else []:
        if l.strip() and not l.startswith("#"):
            f, n, why = l.split(None, 2); w[f, n] = why
    bad, used, n = [], set(), 0
    for f in files:
        for name, line in check(f.read_text()).items():
            n += 1
            if (f.name, name) in w: used.add((f.name, name))
            else: bad.append(f"{f.name}:{line}: {name} has no reset")
    if not sys.argv[1:]: bad += [f"reset_waivers.txt: {f} {x}: waives nothing" for f, x in w if (f, x) not in used]
    print(*bad, f"reset_check: {len(files)} files, {len(used)} waived, {len(bad)} errors", sep="\n"); return bool(bad)


sys.exit(main())
