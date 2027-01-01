#!/usr/bin/env python3
"""Self-test of the memories, put into a block's netlist (docs/chip-test.md, "Self-test of the memories: the design", K60-305).

  chip_mbist.py insert <in.v> <out.v> <block> --table T --cells <cells.lib> --work DIR [--fold 8] [--clk clk]
  chip_mbist.py table <mems.tsv> <out.tsv>        the table of the memory models bin/chip_synth.sh uses

insert: one engine for the block and a collar at every memory of the table, synthesised with yosys and spliced in. New ports: mt_run, mt_done, mt_fail, scan_test.
With mt_run and scan_test low every memory and every register gets what it got before (tools/chip_scan_same.py --extra). tools/chip_scan.py comes after it.

The table (tabs, a line a cell, first line the names of the columns) is all that is known of the memories:
  cell     name in the netlist
  kind     ram or rom
  words, bits
  latency  clocks from the address to the data, 1 or 2
  ports    R:..., W:..., RW:... with a blank between two. In a port, separated by commas, function=pin: clk, en (the port's enable), re (read enable), we (one write enable), a, d, q, mask (an enable a
           bit or a group of bits). A ! before the pin: active low. At most one port writes
  own      what the memory brings along: - (nothing), mux (a second set of pins for the test, functions ten, tre, twe, tmask, ta, td, tclk, and tsel that chooses them), bypass (in scan its outputs follow its
           inputs; pin function byp), or both: mux,bypass
  content  rom: file with a word a line in hex, beside the table
The engine never reads and writes in the same clock, so what a memory returns then does not matter.

--fold N: at most N input bits, and N output bits, of a memory share a register of its collar."""
import argparse, csv, math, os, re, subprocess, sys

YOSYS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../toolchain/oss-cad-suite/bin/yosys")      # not the system's
NAME = r"(?:\\\S+ |[A-Za-z_][\w$]*(?=[\s(]))"
SIG, POLY = 24, 0x1B            # x^24 + x^4 + x^3 + x + 1, primitive: every single wrong word shows
stop = lambda t: sys.exit("chip_mbist: " + t)


def table(path):
    r = {}
    for l in csv.DictReader(open(path), delimiter="\t"):
        ports = []
        for p in l["ports"].split():
            kind, fs = p.split(":"); f = {}
            for x in fs.split(","): k, pin = x.split("="); f[k] = (pin.lstrip("!"), pin[0] == "!")
            if kind not in ("R", "W", "RW"): stop(f"{l['cell']}: port {kind}")
            ports.append((kind, f))
        if l["kind"] == "ram" and sum("W" in k for k, _ in ports) != 1: stop(f"{l['cell']}: exactly one port that writes is supported")
        if int(l["latency"]) not in (1, 2): stop(f"{l['cell']}: latency {l['latency']}")
        r[l["cell"]] = dict(kind=l["kind"], words=int(l["words"]), bits=int(l["bits"]), lat=int(l["latency"]), ports=ports, own=set(l["own"].split(",")) - {"-"},
                            content=os.path.join(os.path.dirname(os.path.abspath(path)), l["content"]) if l["content"] not in ("", "-") else None)
    return r


def make_table(src, out):
    """chip_mems.cc's pins: R<i>_CLK/EN/A/Q, W<j>_CLK/EN/A/D, an enable a bit"""
    rows = []
    for l in csv.DictReader(open(src), delimiter="\t"):
        if l["name"] == "-" or l["kind"] not in ("SRAM", "ROM"): continue
        p, i, j = [], 0, 0
        for q in l["ports"].split():
            m = re.fullmatch(r"(s|a|)([RW])(\d+)x(\d+)", q)
            if m[1] == "a" or m[4] != l["width"]: stop(f"{l['name']}: port {q}")
            if m[2] == "R": p.append(f"R:clk=R{i}_CLK,en=R{i}_EN,a=R{i}_A,q=R{i}_Q"); i += 1
            else: p.append(f"W:clk=W{j}_CLK,mask=W{j}_EN,a=W{j}_A,d=W{j}_D"); j += 1
        rows.append([l["name"], "ram" if l["kind"] == "SRAM" else "rom", l["depth"], l["width"], "1", " ".join(p), "-", l["name"] + ".hex" if l["kind"] == "ROM" else "-"])
    open(out, "w").write("\n".join("\t".join(r) for r in [["cell", "kind", "words", "bits", "latency", "ports", "own", "content"]] + rows) + "\n"); print(f"table: {len(rows)} memories")


def signature(m):
    s = 0; w = [int(x, 16) for x in open(m["content"]).read().split()]
    if len(w) != m["words"]: stop(f"{m['content']}: {len(w)} words, not {m['words']}")
    for x in w:
        f = 0
        while x: f ^= x & (1 << SIG) - 1; x >>= SIG
        s = ((s << 1) & (1 << SIG) - 1) ^ (POLY if s >> SIG - 1 else 0) ^ f
    return s


class Block:
    """a flat netlist and its memories"""
    def __init__(self, text, top, tab):
        self.s = text; self.top = top; self.mems = []
        if len(re.findall(r"^\s*module ", text, re.M)) != 1: stop("one flat module is expected")
        for m in re.finditer(rf"^[ \t]*(\w+)\s+({NAME})\s*\(([^;]*?)\)\s*;", text, re.M | re.S):
            if m[1] in tab:
                pins = {}
                for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[3]):
                    v = v.strip(); pins[k] = [x.strip() for x in v[1:-1].split(",")][::-1] if v[:1] == "{" else [v]
                self.mems.append((m, tab[m[1]], pins))
        left = {k for k in re.findall(r"^[ \t]*(c(?:sram|rom)_\d+)\s", text, re.M)} - set(tab)
        if left: stop(f"memories that are not in the table: {sorted(left)[:4]}")


def verilog(mems, fold):
    """the engine and all collars as one module. Returns its text and, for the splice, what stands behind f, m, qm and ql"""
    f, mi, q, body = [], [], [], []                       # functional nets into the collars; nets to the memories; (memory, pin, bit) of outputs
    ram = [k for k, (_, t, _) in enumerate(mems) if t["kind"] == "ram"]; rom = [k for k in range(len(mems)) if k not in ram]
    deep = sorted({mems[k][1]["words"] for k in range(len(mems))}); aw = max(1, max(math.ceil(math.log2(d)) for d in deep)); last = lambda ks: max([mems[k][1]["words"] for k in ks], default=1) - 1
    pinmap, stats, masked, romsig = {}, dict(muxes=0, caught=0, outputs=0, regs=0, own_mux=0, own_bypass=0), [], []
    for k, (inst, t, pins) in enumerate(mems):
        catch, outs, nets = [], [], {}
        isrom = t["kind"] == "rom"
        for kind, p in t["ports"]:
            rd = "R" in kind
            sel = {"R": f"g_rd[{k}]", "W": f"g_wr[{k}]", "RW": f"(g_rd[{k}] | g_wr[{k}])"}[kind]
            get = lambda fn: pins.get(p[fn][0]) if fn in p else None
            groups = {}
            if "mask" in p:
                mk = get("mask"); own_mask = "mux" in t["own"]
                for i, x in enumerate(mk): groups.setdefault((x if not own_mask else i), len(groups))
                per = max(1, t["bits"] // len(mk)); gp = [groups[mk[i // per] if not own_mask else i // per] & 1 for i in range(t["bits"])]
                if len(groups) > 1: masked.append(k)
            else: gp = [0] * t["bits"]
            def value(fn, i, n):                          # what the engine puts on bit i of a function
                if fn == "a": return f"a[{i}]" if i < aw else "1'b0"
                if fn == "d": return f"wd[{i & 1}]"
                if fn == "en": return sel
                if fn == "re": return f"g_rd[{k}]"
                if fn == "we": return f"g_wr[{k}]"
                if fn == "mask": return f"g_wr[{k}] & wm[{n}]" if "we" not in p else f"wm[{n}]"
            off_fn = "en" if "en" in p else "we" if "we" in p else "mask"; hold = " & ~scan_test" if "bypass" not in t["own"] else ""
            for fn in ("en", "re", "we", "mask", "a", "d"):
                if fn not in p: continue
                pin, low = p[fn]; bits = get(fn); inv = "~" if low else ""
                if bits is None or len(bits) != (1 if fn in ("en", "re", "we") else t["bits"] if fn == "d" else len(bits)): stop(f"{inst[1]}: pin {pin}")
                if "mux" in t["own"]:                     # its own test pins: the logic keeps its wires, only the scan test looks at them
                    tp, tl = p["t" + fn]; pinmap[k, tp] = []
                    for i in range(len(bits)): mi.append(None); body.append(f"assign m[{len(mi)-1}] = {'~' if tl else ''}(({value(fn, i, groups.get(i, 0) & 1)}){hold if fn == off_fn else ''});"); pinmap[k, tp].append(("m", len(mi) - 1))
                    if "bypass" not in t["own"]:
                        for i, x in enumerate(bits):
                            if x in nets or x.startswith("1'b"): continue
                            f.append(x); nets[x] = 1; catch.append(f"f[{len(f)-1}]"); stats["caught"] += 1
                    continue
                seen = {}; pinmap[k, pin] = []
                for i, x in enumerate(bits):
                    if fn == "mask" and x in seen: pinmap[k, pin].append(seen[x]); continue
                    n = groups.get(x, 0) & 1 if fn == "mask" else 0; const = x.startswith("1'b") or x == ""
                    if const: src = x or "1'b0"
                    else: f.append(x); src = f"f[{len(f)-1}]"
                    mi.append(None); j = len(mi) - 1; stats["muxes"] += 1
                    body.append(f"wire c{j}; assign c{j} = mt_run ? {inv}({value(fn, i, n)}) : {src};")
                    # taps stand behind the multiplexer: so scan sees its side from the logic too
                    body.append(f"assign m[{j}] = c{j} {('| scan_test' if low else '& ~scan_test') if fn == off_fn else ''};")
                    if not const and "bypass" not in t["own"]:
                        catch.append(f"c{j}"); stats["caught"] += 1
                    pinmap[k, pin].append(("m", j)); seen[x] = ("m", j)
            if "tsel" in p: mi.append(None); body.append(f"assign m[{len(mi)-1}] = {'~' if p['tsel'][1] else ''}(mt_run{' | scan_test' if hold else ''});"); pinmap[k, p["tsel"][0]] = [("m", len(mi) - 1)]; stats["own_mux"] += 1
            if "tclk" in p: pinmap[k, p["tclk"][0]] = [("net", pins[p["clk"][0]][0])]
            if "byp" in p: mi.append(None); body.append(f"assign m[{len(mi)-1}] = {'~' if p['byp'][1] else ''}scan_test;"); pinmap[k, p["byp"][0]] = [("m", len(mi) - 1)]; stats["own_bypass"] += 1
            if rd:
                pin = p["q"][0]; bits = pins[pin]
                if len(bits) != t["bits"]: stop(f"{inst[1]}: pin {pin}")
                pinmap[k, pin] = []
                for i, x in enumerate(bits): q.append(x); outs.append((len(q) - 1, i)); pinmap[k, pin].append(("q", len(q) - 1))
        # the mask groups are those of the port that writes: the comparison needs them on every port that reads
        wp = next((p for kd, p in t["ports"] if "W" in kd), None)
        if wp and "mask" in wp:
            mk = pins[wp["mask"][0]]; g = {}; per = max(1, t["bits"] // len(mk)); key = (lambda i: i) if "mux" in t["own"] else (lambda i: mk[i])
            for i in range(len(mk)): g.setdefault(key(i), len(g))
            gp = [g[key(i // per)] & 1 for i in range(t["bits"])]
        else: gp = [0] * t["bits"]
        nt = SIG if isrom else max(math.ceil(len(outs) / fold), math.ceil(len(catch) / fold), 1); stats["outputs"] += len(outs); stats["regs"] += nt; L = t["lat"]
        by = [[] for _ in range(nt)]; ct = [[] for _ in range(nt)]
        for n, c in enumerate(catch): ct[n % nt].append(c)
        own = "bypass" in t["own"]
        for n, (j, i) in enumerate(outs):
            body.append(f"assign ql[{j}] = " + (f"qm[{j}];" if own else f"scan_test ? t{k}[{n % nt}] : qm[{j}];"))
            by[n % nt].append(f"ql[{j}]" if isrom else f"(ql[{j}] ^ ex{L}[{gp[i] * 2 + (i & 1)}])")
        # in scan a register takes its input pins and its comparison, so that a comparison stuck at 'equal' shows: with good memories the self-test cannot see it
        fold_in = "{" + ", ".join("^{" + ", ".join(c) + "}" if c else "1'b0" for c in ct[::-1]) + "}"
        if isrom:
            s = signature(t); romsig.append((k, s)); d = "{" + ", ".join("^{" + ", ".join(b) + "}" if b else "1'b0" for b in by[::-1]) + "}"
            body.append(f"reg [{nt-1}:0] t{k}; always @(posedge ck) t{k} <= init & ~scan_test ? 24'd0 : ({fold_in} & {{24{{scan_test}}}}) ^ (v{L}[{k}] | scan_test ? ({{t{k}[{SIG-2}:0], 1'b0}} ^ (t{k}[{SIG-1}] ? 24'h{POLY:x} : 24'd0) ^ {d}) : t{k});")
            body.append(f"assign bad[{k}] = done & (t{k} != 24'h{s:06x});")
        else:
            d = "{" + ", ".join("|{" + ", ".join(b) + "}" if b else "1'b0" for b in by[::-1]) + "}"
            body.append(f"reg [{nt-1}:0] t{k}; always @(posedge ck) t{k} <= ({fold_in} & {{{nt}{{scan_test}}}}) ^ ({d} & {{{nt}{{v{L}[{k}] | scan_test}}}});")
            body.append(f"reg b{k}; always @(posedge ck) b{k} <= ~init & (b{k} | (|t{k} & w{L}[{k}])); assign bad[{k}] = b{k};")
    n = len(mems); one = lambda ks: f"{n}'b" + "".join("1" if k in ks else "0" for k in reversed(range(n)))
    lim = [mems[k][1]["words"] for k in range(n)]; cls = {d: i for i, d in enumerate(deep)}
    head = f"""// written by tools/chip_mbist.py: self-test of {n} memories
module chip_mbist (input clk, input mt_run, input scan_test, output mt_done, output mt_fail, input [{max(len(f),1)-1}:0] f, output [{max(len(mi),1)-1}:0] m, input [{len(q)-1}:0] qm, output [{len(q)-1}:0] ql);
reg run_q; always @(posedge clk) run_q <= mt_run;                       // the engine's clock stands in normal operation
wire ck, init = mt_run & ~run_q; CLKGATE_X1 mt_gate (.CK(clk), .E(mt_run | run_q | scan_test), .GCK(ck));
// pass 0, 1: March C-, all bits equal, then neighbours opposite. 2: write enables: 0 everywhere, 1 with the even groups' enables, read, 0 with the odd ones', read again. 3: the ROMs
reg [1:0] pass; reg [2:0] el; reg op, busy, done; reg [{aw-1}:0] cnt; reg [4:0] drain;
wire march = ~pass[1], two = march & (el != 0) & (el != 5), down = march & (el == 3 | el == 4), up1 = march & (el == 2 | el == 3);      // up1: the next element counts down
wire [{aw-1}:0] top = pass == 3 ? {aw}'d{last(rom)} : {aw}'d{last(ram)}, top3 = {aw}'d{last(rom)};
wire read = march ? (el == 5 | (two & ~op)) : pass == 2 ? (el == 2 | el == 4) : 1'b1;
wire val = march ? (read ? (el == 2 | el == 4) : (el == 1 | el == 3)) : el == 1;
wire end_a = down ? cnt == 0 : cnt == top, end_op = ~two | op, end_el = end_a & end_op, end_pass = end_el & (march ? el == 5 : pass == 2 ? el == 4 : 1'b1);
wire [1:0] next = pass == 0 ? 2'd1 : pass == 1 ? 2'd{2 if masked else 3} : 2'd3;
wire over = end_pass & (pass == 3 | {'1' + chr(39) + 'b0' if rom else 'pass == 2 | (pass == 1 & ' + ('1' + chr(39) + 'b0' if masked else '1' + chr(39) + 'b1') + ')'});
always @(posedge ck) begin
    if (init) begin pass <= 2'd{0 if ram else 3}; el <= 0; op <= 0; cnt <= 0; busy <= 1; done <= 0; drain <= 0; end
    else begin
        drain <= {{drain[3:0], busy & over}}; if (drain[4]) done <= 1;
        if (busy) begin
            op <= two & ~op;
            if (end_op) cnt <= end_a ? (march & (el == 2 | el == 3) ? top : {aw}'d0) : down ? cnt - 1'b1 : cnt + 1'b1;
            if (end_el) el <= end_pass ? 3'd0 : el + 1'b1;
            if (end_pass) pass <= next;
            if (over) busy <= 0;
        end
    end
end
// one clock later: what all collars take
reg [{aw-1}:0] a; reg [1:0] wd, wm; reg rd, wr; reg [{len(deep)-1}:0] in; reg [1:0] ps; reg [3:0] e0;      // e0: expected, by {{group odd, bit odd}}
always @(posedge ck) begin
    a <= cnt; rd <= busy & read & ~init; wr <= busy & ~read & ~init; ps <= pass; wd <= {{val ^ (pass == 1), val}};
    wm <= pass == 2 & el == 1 ? 2'b01 : pass == 2 & el == 3 ? 2'b10 : 2'b11; e0 <= pass == 2 ? 4'b0011 : {{2{{val ^ (pass == 1), val}}}};
    in <= {{{', '.join(f"cnt <= {aw}'d{d-1}" for d in deep[::-1])}}};
end
wire [{n-1}:0] mine = ps == 3 ? {one(rom)} : ps == 2 ? {one(masked)} : {one(ram)}, inr = {{{', '.join(f'in[{cls[d]}]' for d in lim[::-1])}}};
wire [{n-1}:0] g_rd = mine & inr & {{{n}{{rd}}}}, g_wr = mine & inr & {{{n}{{wr}}}};
reg [3:0] ex1, ex2; reg [{n-1}:0] v1, v2, w1, w2; always @(posedge ck) begin ex1 <= e0; ex2 <= ex1; v1 <= g_rd; v2 <= v1; w1 <= v1; w2 <= v2; end      // v: the data stand at the outputs; w: their comparison is in the registers
wire [{n-1}:0] bad; reg any; always @(posedge ck) any <= ~init & |bad; assign mt_done = done, mt_fail = any;
"""
    # done waits for the comparison; the ROMs' is made of done itself, so the answer is read a clock after it
    return head + "\n".join(body) + "\nendmodule\n", f, len(mi), q, pinmap, stats, dict(deepest=max(last(ram) + 1 if ram else 0, 0), rom_words=last(rom) + 1 if rom else 0, masked=len(masked), ram=len(ram), rom=len(rom))


def insert(a):
    tab = table(a.table); b = Block(open(a.inp).read(), a.top, tab); os.makedirs(a.work, exist_ok=True)
    if not b.mems: stop("no memory of the table in this block")
    for m, t, pins in b.mems:
        for _, p in t["ports"]:
            if pins[p["clk"][0]] != [a.clk]: stop(f"{m[1]}: its clock is {pins[p['clk'][0]]}, not {a.clk}: a gated one has to be opened for the test")
    v, f, nm, q, pinmap, st, info = verilog(b.mems, a.fold); w = os.path.abspath(a.work); lib = os.path.abspath(a.cells)
    open(f"{w}/mbist.v", "w").write(v); open(f"{w}/constr", "w").write("set_driving_cell BUF_X1\nset_load 5 [all_outputs]\n")
    dont = "-dont_use TAPCELL_X1 -dont_use FILLCELL_X1 -dont_use AOI211_X1 -dont_use OAI211_X1"
    open(f"{w}/mbist.ys", "w").write(f"""read_liberty -lib {lib}
read_verilog -sv {w}/mbist.v
synth -top chip_mbist -flatten -noabc
dfflibmap -liberty {lib}
abc -D 1500 -constr {w}/constr -liberty {lib} {dont}
hilomap -singleton -hicell LOGIC1_X1 Z -locell LOGIC0_X1 Z
opt_clean -purge
insbuf -buf BUF_X1 A Z
splitnets -ports
opt_clean -purge
check -assert
tee -o {w}/stat.txt stat -liberty {lib}
write_verilog -noattr -noexpr -nohex -nodec {w}/mapped.v
""")
    r = subprocess.run([YOSYS, "-q", "-l", f"{w}/yosys.log", f"{w}/mbist.ys"], capture_output=True, text=True)
    if r.returncode: stop("yosys: " + (r.stderr + r.stdout)[-800:])
    t = open(f"{w}/mapped.v").read(); t = t[t.index(";", t.index("module chip_mbist")) + 1:t.rindex("endmodule")]
    if re.search(r"^\s*(assign|always|reg)\b", t, re.M): stop("the mapped engine has more than cells: " + re.search(r"^\s*(assign|always|reg)\b.*", t, re.M)[0])
    esc = lambda n: n + " " if n.startswith("\\") else n
    def ren(m):
        n = m[0].strip(); p = re.fullmatch(r"\\(f|m|qm|ql)\[(\d+)\]", n) or re.fullmatch(r"(f|m|qm|ql)()", n)
        if p: i = int(p[2] or 0); return esc(f[i]) if p[1] == "f" else f"mt_m_{i} " if p[1] == "m" else f"mt_q_{i} " if p[1] == "qm" else esc(q[i])
        return n + " " if n in ("clk", "mt_run", "scan_test", "mt_done", "mt_fail") else "mt_" + re.sub(r"\W", "_", n.lstrip("\\")) + " "
    t = re.sub(r"^\s*(input|output)\b[^;]*;\n", "", t, flags=re.M); cells = []; wires = set()
    for m in re.finditer(rf"^\s*(\w+)\s+({NAME})\s*\((.*?)\)\s*;", t, re.M | re.S):
        if m[1] == "wire": continue
        c = re.sub(r"\.(\w+)\s*\(\s*(\\\S+ |[\w$]+)\s*\)", lambda x: f".{x[1]}({ren([x[2]])})", m[3]); cells.append(f"  {m[1]} mt_u_{len(cells)} ({' '.join(c.split())});")
        wires |= set(re.findall(r"\((mt_\w+) \)", c))
    if a.clk != "clk": cells = [c.replace("(clk )", f"({esc(a.clk)})") for c in cells]
    wires -= {"mt_run", "mt_done", "mt_fail"}
    s = b.s
    for k, (m, tm, pins) in reversed(list(enumerate(b.mems))):
        out = dict(pins)
        for (kk, pin), l in pinmap.items():
            if kk == k: out[pin] = [i if c == "net" else f"mt_{c}_{i}" for c, i in l]; wires |= {x for x in out[pin] if x.startswith("mt_")}
        new = f"  {m[1]} {m[2]} (" + ", ".join(f".{p}(" + ("{" + ", ".join(esc(x) for x in reversed(v)) + "}" if len(v) > 1 else esc(v[0])) + ")" for p, v in out.items()) + ");"
        s = s[:m.start()] + new + s[m.end():]
    s, n = re.subn(rf"(\bmodule {a.top}\s*\()", r"\1mt_run, mt_done, mt_fail, scan_test, ", s, count=1); i = s.index(";", s.index(f"module {a.top}")) + 1; j = s.rindex("endmodule")
    s = s[:i] + "\n  input mt_run, scan_test;\n  output mt_done, mt_fail;\n" + "".join(f"  wire {x};\n" for x in sorted(wires)) + s[i:j] + "\n".join(cells) + "\nendmodule\n"
    open(a.out, "w").write(s); area = float(re.search(r"Chip area for (?:top )?module.*?:\s*([\d.]+)", open(f"{w}/stat.txt").read())[1])
    print(f"mbist: {info['ram']} RAMs, {info['rom']} ROMs, {info['masked']} with more than one write enable; deepest {info['deepest']} words, ROM {info['rom_words']}; {len(cells)} cells, {area:.0f} um2 = {area / 0.798:.0f} NAND2")
    print("mbist: " + ", ".join(f"{k} {v}" for k, v in st.items()) + f"; fold {a.fold}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); sp = ap.add_subparsers(dest="cmd", required=True)
    x = sp.add_parser("insert"); x.add_argument("inp"); x.add_argument("out"); x.add_argument("top")
    for o in ("table", "cells", "work"): x.add_argument("--" + o, required=True)
    x.add_argument("--fold", type=int, default=8); x.add_argument("--clk", default="clk")
    x = sp.add_parser("table"); x.add_argument("src"); x.add_argument("out")
    a = ap.parse_args(); insert(a) if a.cmd == "insert" else make_table(a.src, a.out)
