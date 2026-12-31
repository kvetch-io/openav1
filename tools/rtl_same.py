#!/usr/bin/env python3
"""rtl_same.py <module> <git ref> [-G NAME=VALUE ...] [--new FILE]: is rtl/<module>.sv of this checkout the same circuit as at <git ref>? (K60-222)

For a change that takes text away and must change nothing: a parameter's value nobody builds, a renamed wire. Both files go through yosys up to
word-level cells, before the mapping to gates, and are compared as graphs: every output port, every bit of every flip-flop (by its name, with what
drives it, its enable and its reset) and every memory (all its inputs and its content). The cells between them are compared by what they are, their
parameters and their inputs, not by yosys' names, and the two inputs of a commutative cell may change places. So "SAME CIRCUIT" is an equality and
not a search: a rewritten sum with the same result is "NOT THE SAME" here; that is for tools/equiv_rtl.sh and tools/equiv_width.py. The mapped
netlists of two equal circuits still differ, because the mapper orders cells by their names.
Instances of other modules are read from this checkout for both sides.
    tools/rtl_same.py mc_filt HEAD~1 -G HW8=2"""
import argparse, hashlib, json, pathlib, subprocess, sys, tempfile
sys.setrecursionlimit(1000000)
H = lambda *a: hashlib.blake2b(repr(a).encode(), digest_size=16).hexdigest()
def load(f):
    m = json.load(open(f))["modules"]; assert len(m) == 1, list(m)
    m = next(iter(m.values())); name = {}
    for n, v in m["netnames"].items():
        if v.get("hide_name"): continue
        for i, b in enumerate(v["bits"]):
            if isinstance(b, int): name.setdefault(b, []).append(f"{n}[{i}]")
    drv = {}
    for c, v in m["cells"].items():
        for p, bits in v["connections"].items():
            if v["port_directions"][p] == "output":
                for i, b in enumerate(bits): assert b not in drv; drv[b] = (c, p, i)
    for p, v in m["ports"].items():
        if v["direction"] == "input":
            for i, b in enumerate(v["bits"]): drv[b] = ("input " + p, i)
    state = lambda t: "dff" in t or t.startswith("$mem") or "latch" in t
    anchor = {}                                            # state cell -> what it is called
    for c, v in m["cells"].items():
        if state(v["type"]):
            if v["type"].startswith("$mem"): anchor[c] = str(v["parameters"]["MEMID"])
            else: anchor[c] = None
    memo = {}
    def bit(b):
        if not isinstance(b, int): return b
        if b in memo: return memo[b]
        d = drv.get(b)
        if d is None: r = H("undriven", sorted(name.get(b, [])))
        elif d[0].startswith("input "): r = H(*d)
        elif d[0] in anchor:
            if anchor[d[0]] is not None: r = H("mem", anchor[d[0]], d[1], d[2])
            else:
                nm = sorted(name.get(b, []))
                r = H("reg", nm[0]) if nm else H("anon", cell(d[0]), d[2])          # a register without a public name: by its inputs
        else: r = H("bit", cell(d[0]), d[1], d[2])
        memo[b] = r; return r
    cm = {}
    def cell(c):
        if c in cm: return cm[c]
        assert cm.get(c, 0) != "busy"; v = m["cells"][c]
        t = v["type"]; P = v["parameters"]; con = v["connections"]
        if t in ("$and", "$or", "$xor", "$xnor", "$add", "$mul", "$eq", "$ne", "$eqx", "$nex", "$logic_and", "$logic_or"):      # A and B may change places: yosys orders them by its own names
            cm[c] = H(t, P["Y_WIDTH"], sorted(([bit(b) for b in con[x]], P[x + "_SIGNED"]) for x in "AB")); return cm[c]
        if t in ("$reduce_and", "$reduce_or", "$reduce_bool", "$logic_not"): cm[c] = H(t, P["Y_WIDTH"], sorted(bit(b) for b in con["A"])); return cm[c]
        cm[c] = H(v["type"], sorted((k, x) for k, x in v["parameters"].items()), [(p, [bit(b) for b in bits]) for p, bits in sorted(v["connections"].items()) if v["port_directions"][p] == "input"])
        return cm[c]
    out = {}
    for p, v in m["ports"].items():
        if v["direction"] == "output":
            for i, b in enumerate(v["bits"]): out[f"port {p}[{i}]"] = bit(b)
    nmem = nreg = 0
    for c in anchor:
        v = m["cells"][c]
        if anchor[c] is not None: nmem += 1; out["mem " + anchor[c]] = cell(c)
        else:
            q = v["connections"]["Q"]; d = v["connections"]["D"]; ctl = H(v["type"], sorted((k, x) for k, x in v["parameters"].items() if k not in ("WIDTH", "SRST_VALUE", "ARST_VALUE")), [(p, [bit(b) for b in bits]) for p, bits in sorted(v["connections"].items()) if p not in "DQ"])
            for i, b in enumerate(q):
                nreg += 1; rv = [v["parameters"][k][::-1][i:i + 1] for k in ("SRST_VALUE",) if k in v["parameters"]]
                key = "reg " + (sorted(name[b])[0] if b in name else "anon " + bit(b))
                out[key] = H(ctl, rv, bit(d[i]))
    return out, len(m["cells"]), nmem, nreg
p = argparse.ArgumentParser(); p.add_argument("module"); p.add_argument("ref"); p.add_argument("-G", action="append", default=[]); p.add_argument("--new", help="this file in place of rtl/<module>.sv")
o = p.parse_args(); ROOT = pathlib.Path(__file__).resolve().parent.parent
yosys = ROOT / "toolchain/oss-cad-suite/bin/yosys"; yosys = yosys if yosys.exists() else pathlib.Path.home() / "openav1/toolchain/oss-cad-suite/bin/yosys"
need = [f for f in subprocess.run([sys.executable, ROOT / "tools/rtl_files.py", o.module], check=True, capture_output=True, text=True).stdout.split() if f != f"rtl/{o.module}.sv"]
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d); (d / "old.sv").write_bytes(subprocess.run(["git", "-C", ROOT, "show", f"{o.ref}:rtl/{o.module}.sv"], check=True, capture_output=True).stdout)
    run = []
    for side, f in ("old", d / "old.sv"), ("new", pathlib.Path(o.new).resolve() if o.new else ROOT / f"rtl/{o.module}.sv"):
        run.append(subprocess.Popen([yosys, "-q", "-p", f"read_slang -D SYNTHESIS {' '.join('-G ' + g for g in o.G)} --top {o.module} {' '.join(need)} {f}; proc; opt_expr; opt_clean; flatten; "
                                     f"memory_dff; memory_collect; opt -full; opt_clean -purge; write_json {d}/{side}.json"], cwd=ROOT))
    if any([r.wait() for r in run]): sys.exit("rtl_same.py: yosys failed")
    a, b = load(d / "old.json"), load(d / "new.json")
print("old: %d cells, %d memories, %d register bits; new: %d, %d, %d" % (a[1:] + b[1:]))
only = [k for k in a[0] if k not in b[0]], [k for k in b[0] if k not in a[0]]; diff = [k for k in a[0] if k in b[0] and a[0][k] != b[0][k]]
print(f"{len(a[0])} points (ports, register bits, memories); only old {len(only[0])} {only[0][:5]}, only new {len(only[1])} {only[1][:5]}, different {len(diff)} {diff[:8]}")
bad = bool(diff or only[0] or only[1]); print("NOT THE SAME" if bad else "SAME CIRCUIT"); sys.exit(bad)
