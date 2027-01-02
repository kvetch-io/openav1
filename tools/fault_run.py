#!/usr/bin/env python3
"""fault_run.py: does a block's bench notice a wrong block? (docs/fault-runs.md, AV1-28)

    python tools/fault_run.py mv_mem                             # the bench of tb/runner.py mv_mem, 400 faults
    python tools/fault_run.py coef_top --block coef_rd --keep cq_count -n 300
    python tools/fault_run.py mv_mem --again                     # the bench was changed: only the faults it missed
    python tools/fault_run.py --changed main -j 8                # before a merge: every block of tb/faults/blocks.txt whose
                                                                 # RTL differs from main; names the changed files with no entry
    python tools/fault_run.py --benches 4                        # does every line of blocks.txt still start (fault 0 passes)? 4 at a time; exit 1 if not

Yosys puts N single faults (an inverted, stuck or swapped bit at a cell's pin) into one netlist of the block; the
environment variable MUT names the one that is live, 0 is none. One Verilator build; the bench runs unchanged, once a
fault, and is stopped at its first failure or at --limit times the clean run. The block must pass as RTL and as fault 0, or nothing
is run. A solver then looks for a difference at the block's ports for every fault the bench missed:

    visible   a difference exists, with the clock and the outputs: a GAP in the bench, or an input the block never gets
    harmless  proven by induction over the clock: the outputs can never differ
    unseen    no difference in --depth clocks from reset. NOT a proof: a deeper one may exist
    open      no answer for --depth clocks in --solve-limit seconds; the report says for how many clocks there was one

tb/faults/<block>.v, if there is one, is put into the solver's wrapper: `assign ok = ...` restricts the inputs, `assign
see_<output> = ...` says what of an output counts (write data only with a write). Before the solver's word is taken it is
asked about CONTROLS faults the bench did catch: were one of them "harmless", the wrapper would be wrong, and the tool stops.
`assign used = ...` is a rule the decoder keeps for this build and the bench does not (sr_stream: which segment size goes with NL). A caught
fault that is harmless with it and not without it acts only outside the rule: it is named, and another one is asked in its place.

A fault can be harmless only because some states are never reached, or because a register is not read then. The file may say so, and the
solver proves it (K60-292): a line `// state: a b ...` makes the block's signals a, b, ... readable in the wrapper as u_a, u_b, ...;
`assign inv = ...` is what holds in every state after a reset; `assign free_<a> = ...` is when register a may differ between the sound and
the faulted block. inv is proven for the sound block (else the tool stops); a fault is harmless if from two states that are equal but for the free registers
no output differs and the next two are such states again. P_<name> are the parameters of the top.

Arguments after -- go to the environment (NAME=VALUE), as for tb/runner.py. Results: build/faults_<block>[_tag]/ (results.tsv, report.txt).
The RTL's own $fatal checks are not in the netlist (SYNTHESIS is defined): a fault only they would see counts as missed."""
import argparse, collections, concurrent.futures as cf, json, os, re, shutil, signal, subprocess, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / "toolchain" / "oss-cad-suite" / "bin"
CONTROLS = 6
MAX_PRE = 6                                             # clocks before the state a proof starts from
CHILDREN = set()                                        # every bench and solver running, each in a process group of its own
RESETS = {"rst": 1, "aresetn": 0, "rstn": 0, "rst_n": 0}


def sh(cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, **kw)
    if r.returncode:
        sys.exit(f"fault_run: {' '.join(str(c) for c in cmd)[:200]} ended with {r.returncode}\n{(r.stdout + r.stderr)[-3000:]}")
    return r.stdout


def yosys(script, log):
    log.with_suffix(".ys").write_text(script)
    sh([BIN / "yosys", "-m", "slang", "-q", "-l", log, log.with_suffix(".ys")], cwd=log.parent)


def constants(conf, block, out):
    """The block's parameters and local parameters with their values, which the netlist has no more and benches read."""
    d = out / "json"
    sh([BIN / "verilator", "--json-only", "-Wno-fatal", "-Wno-lint", "-DSYNTHESIS", "--top-module", conf["top"], "--Mdir", d]
       + [f"-G{k}={v}" for k, v in conf["parameters"].items()] + conf["sources"])
    tree = json.loads(next(d.glob("*.tree.json")).read_text())
    mods = [m for m in tree["modulesp"] if m["type"] == "MODULE" and m.get("origName", m["name"]) == block]
    if len(mods) != 1:
        sys.exit(f"fault_run: {len(mods)} versions of module {block} under {conf['top']}; this needs exactly one")
    v = {}
    for s in mods[0]["stmtsp"]:
        if s["type"] == "VAR" and s.get("varType") in ("GPARAM", "LPARAM") and s.get("valuep") and s["valuep"][0]["type"] == "CONST":
            v[s["name"]] = (s["varType"], s["valuep"][0]["name"])
    return v


# Yosys' shift by a signed number, written as Verilog has it: its own text for these is an index outside the vector
SHIFT = "".join(f"""module \\{c} (A, B, Y);
  parameter A_SIGNED = 0; parameter B_SIGNED = 0; parameter A_WIDTH = 1; parameter B_WIDTH = 1; parameter Y_WIDTH = 1;
  localparam W = A_WIDTH > Y_WIDTH ? A_WIDTH : Y_WIDTH;
  input [A_WIDTH-1:0] A; input [B_WIDTH-1:0] B; output [Y_WIDTH-1:0] Y;
  wire _TECHMAP_FAIL_ = A_SIGNED;
  wire [W-1:0] a = A; wire [B_WIDTH-1:0] n = -B;
  generate if (B_SIGNED) begin wire [W-1:0] y = B[B_WIDTH-1] ? a << n : a >> B; assign Y = y; end
  else begin wire [W-1:0] y = a >> B; assign Y = y; end endgenerate
endmodule
""" for c in ("$shift", "$shiftx"))
# a multiplexer with one select a word: gates are AND-OR, so two selects at once give both words. Left as it is, the word that comes first in
# the text wins, and a fault that selects a second one is not seen (K60-292)
PMUX = """module \\$pmux (A, B, S, Y);
  parameter WIDTH = 1; parameter S_WIDTH = 1;
  input [WIDTH-1:0] A; input [WIDTH*S_WIDTH-1:0] B; input [S_WIDTH-1:0] S; output [WIDTH-1:0] Y;
  wire [WIDTH*S_WIDTH-1:0] w; wire [WIDTH-1:0] o; genvar i, j;
  generate for (i = 0; i < S_WIDTH; i = i + 1) begin : g_s assign w[WIDTH*i +: WIDTH] = B[WIDTH*i +: WIDTH] & {WIDTH{S[i]}}; end
  for (j = 0; j < WIDTH; j = j + 1) begin : g_b wire [S_WIDTH-1:0] c; for (i = 0; i < S_WIDTH; i = i + 1) begin : g_c assign c[i] = w[WIDTH*i + j]; end assign o[j] = |c; end endgenerate
  assign Y = |S ? o : A;
endmodule
"""


def build_netlist(a, conf, out):
    """base.il (the block without unused logic), faults.txt, mut.il (all faults, selected by port mutsel), <block>.sv"""
    b = a.block; const = constants(conf, b, out)
    g = " ".join(f"-G {k}={v}" for k, v in conf["parameters"].items())
    keep = "\n".join(f"select -assert-any w:{k}\nsetattr -set keep 1 w:{k}" for k in a.keep)
    # no enables and resets pulled into the flip-flops: the cells that makes have no source line
    o = "opt -full -nodffe -nosdff"
    clean = f"proc; flatten; {o}; memory -nomap -nordff; setundef -undriven -zero; opt_clean -purge; {o}; wreduce; opt_clean -purge; {o}; opt_clean -purge"
    hier = "" if b == conf["top"] else "--keep-hierarchy"
    yosys(f"read_slang {hier} -D SYNTHESIS --top {conf['top']} {g} {' '.join(conf['sources'])}\nhierarchy -top {conf['top']}\n"
          f"tee -o mods.txt ls\nwrite_rtlil all.il\n", out / "read.log")
    mods = [m for m in re.findall(r"^ +(\S+)$", (out / "mods.txt").read_text(), re.M) if re.split(r"[$\\]", m.strip("\\"))[0] == b]
    if len(mods) != 1:
        sys.exit(f"fault_run: yosys has modules {mods} for {b}")
    only = " ".join(f"a:src=*{o}*" for o in a.only) + (" %u" * (len(a.only) - 1) if a.only else "")
    # one module with all of it: a part kept apart (keep_hierarchy, for the card's placement) would have a fault port of its own
    ren = f"rename {mods[0]} {b}\n" if mods[0].strip("\\") != b else ""
    yosys(f"read_rtlil all.il\n{ren}hierarchy -top {b}\nsetattr -mod -unset keep_hierarchy A:keep_hierarchy\nsetattr -unset keep_hierarchy a:keep_hierarchy\n{keep}\n{clean}\nrename -top {b}\nwrite_rtlil base.il\n"
          f"tee -o stat.txt stat\nmutate -list {a.faults} -seed {a.seed} -ctrl mutsel 16 1 -o faults.txt -s src.txt {only}\n", out / "netlist.log")
    # a memory's read port without a clock has pins for enable and reset all the same: tied off, nothing to break there
    f = [l for l in (out / "faults.txt").read_text().splitlines() if not re.search(r" -port RD_(EN|CLK|ARST|SRST) ", l)]
    (out / "faults.txt").write_text("".join(re.sub(r"mutsel 16 \d+", f"mutsel 16 {k}", l) + "\n" for k, l in enumerate(f, 1)))
    (out / "shift.v").write_text(SHIFT); (out / "pmux.v").write_text(PMUX)
    (out / "params.v").write_text("".join(f"  localparam P_{k} = {v};\n" for k, v in conf["parameters"].items()))
    yosys(f"read_rtlil base.il\nscript faults.txt\ntechmap -map pmux.v t:$pmux\nwrite_rtlil mut.il\nwrite_json ports.json\n"
          # cells the Verilog writer has no words Verilator takes for
          "bwmuxmap\ntechmap -map shift.v\nopt_clean\nwrite_verilog -noattr mut.v\n", out / "faults.log")
    s = (out / "mut.v").read_text()
    s, n1 = re.subn(r"\binput \[15:0\] mutsel\s*;", "", s)
    s, n2 = re.subn(r"\bwire \[15:0\] mutsel\s*;", 'reg [15:0] mutsel; initial mutsel = 16\'($c("(getenv(\\"MUT\\") ? atoi(getenv(\\"MUT\\")) : 0)"));', s)
    m = re.search(rf"\bmodule {b}\s*\((.*?)\);", s, re.S)
    if n1 != 1 or n2 != 1 or not m:
        sys.exit(f"fault_run: the netlist's mutsel port is not where it should be ({n1}, {n2})")
    ports = [p.strip() for p in m[1].split(",") if p.strip() != "mutsel"]
    par = ", ".join(f"parameter {k} = {v}" for k, (t, v) in const.items() if t == "GPARAM")
    loc = "".join(f"  localparam {k} = {v};\n" for k, (t, v) in const.items() if t == "LPARAM" and not re.search(rf"\b{k}\b", s))
    s = s[:m.start()] + f"module {b} {f'#({par})' if par else ''} ({', '.join(ports)});\n{loc}" + s[m.end():]
    (out / f"{b}.sv").write_text("/* verilator lint_off */\n" + s)


def primary(line):
    """(file, line, text) of a fault: the shortest source range Yosys names, a cell's before a wire's declaration"""
    best = None
    for f, l0, l1 in re.findall(r"-src \S*?([\w.]+\.sv):(\d+)\.\d+(?:-(\d+)\.\d+)?", line):
        n = int(l1 or l0) - int(l0)
        k = (n, not l1)                                 # a declaration is one point without an end
        if best is None or k < best[0]:
            best = (k, f, int(l0))
    return (best[1], best[2]) if best else ("?", 0)


def describe(line):
    g = lambda k: (re.search(rf"-{k} (\S+)", line) or ["", ""])[1]
    w = g("wire")
    return f"{g('mode')} {g('port')}[{g('portbit')}]" + (f" of {w}[{g('wirebit')}]" if w else "") + (f" by bit {g('ctrlbit')}" if g("ctrlbit") else "")


def run_bench(a, env, out, i, limit):
    """One bench run with fault i, killed at its first failed test. (verdict, seconds, first message)"""
    d = out / "run" / str(i); shutil.rmtree(d, ignore_errors=True); d.mkdir(parents=True)
    t = time.time(); msg = ""; failed = False; lines = collections.deque(maxlen=40)
    p = subprocess.Popen([sys.executable, "tb/runner.py", a.bench] + ([a.module] if a.module else []), cwd=ROOT,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True, env=dict(env, TS_RUN_ONLY="1", TS_TEST_DIR=str(d), MUT=str(i)))
    CHILDREN.add(p); late = []
    def stop():
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    timer = None
    if limit:
        import threading
        timer = threading.Timer(limit, lambda: (late.append(1), stop())); timer.start()
    for l in p.stdout:
        lines.append(l)
        m = re.search(r"AssertionError: (.*)|(%Error.*|%Fatal.*|(?:Attribute|Type|Index|Key|Value|Name)Error: .*)", l)
        if m and not msg:
            msg = (m[1] or m[2] or "").strip()[:140]
        if re.search(r"cocotb\.regression\s+.*\bfailed\b", l):
            failed = True
        if failed and (msg or "cocotb.regression" not in l):
            break
    if failed:
        stop()
    rc = p.wait(); CHILDREN.discard(p)
    if timer:
        timer.cancel()
    shutil.rmtree(d, ignore_errors=True)
    v = "hung" if late else "failed" if failed else "passed" if rc == 0 else "stopped"
    if v == "stopped" and not msg:
        msg = " | ".join(x.strip() for x in list(lines)[-3:])[:200]
    return v, round(time.time() - t, 1), msg


# ---- the solver ----
def solver_model(a, out):
    j = json.loads((out / "ports.json").read_text())["modules"][a.block]["ports"]
    ins = {k: len(p["bits"]) for k, p in j.items() if p["direction"] == "input"}
    outs = {k: len(p["bits"]) for k, p in j.items() if p["direction"] == "output"}
    f = ROOT / "tb" / "faults" / f"{a.block}.v"; body = f.read_text() if f.exists() else ""
    # the signals the file reads inside the block become ports of it
    state = m[1].split() if (m := re.search(r"^\s*// state: (.*)$", body, re.M)) else []; free = re.findall(r"\bfree_(\w+)\s*=", body)
    pre = "read_rtlil mut.il\n"
    if state:
        yosys(pre + "".join(f"select -assert-any w:{x}\n" for x in state) + "expose " + " ".join(f"w:{x}" for x in state) + "\nwrite_rtlil state.il\nwrite_json state.json\n", out / "state.log")
        pre = "read_rtlil state.il\n"; j = json.loads((out / "state.json").read_text())["modules"][a.block]["ports"]
    inv = state and re.search(r"\bassign\s+inv\b", body); used = bool(re.search(r"\bassign\s+used\b", body))
    s = f"module chk({', '.join([*ins, *('see_' + o for o in outs), 'ok', *(['used'] if used else []), *(['inv', *('free_' + x for x in free)] if inv else [])])});\n"
    s += (out / "params.v").read_text() + "".join(f"  wire [{len(j[x]['bits']) - 1}:0] u_{x};\n" for x in state) + ("  output inv;\n" + "".join(f"  output free_{x};\n" for x in free) if inv else "")
    s += "".join(f"  input [{w - 1}:0] {k};\n" for k, w in ins.items()) + "".join(f"  wire [{w - 1}:0] {k}; output [{w - 1}:0] see_{k};\n" for k, w in outs.items())
    s += ("  output used;\n" if used else "") + f"  output ok;\n  {a.block} u({', '.join([*(f'.{k}({k})' for k in [*ins, *outs]), *(f'.{x}(u_{x})' for x in state)])});\n{body}\n"
    s += "".join(f"  assign see_{k} = {k};\n" for k in outs if not re.search(rf"assign\s+see_{k}\b", body))
    s += ("" if re.search(r"assign\s+ok\b", body) else "  assign ok = 1'b1;\n") + "endmodule\n"
    (out / "chk.v").write_text(s)
    # memory_collect: chk.v may have an array of its own, and setundef breaks a read port that is not collected (open-fpga-flow, cases/enx.v)
    yosys(pre + "read_slang --top chk chk.v\nhierarchy -top chk\nproc; flatten; opt_clean -purge\nmemory_collect; memory_nordff" + (f"; memory_map r:SIZE<={a.map_mem}" if a.map_mem else "") + "; async2sync\n"
          "setundef -undriven -zero; opt -fast; dffunmap; splitcells t:$dff; opt_clean -purge\nwrite_smt2 -wires chk.smt2\n", out / "smt.log")
    # Yosys' text has a function of the state for every signal; Query below writes them out a state at a time
    decl, defs, nxt, rom = {}, {}, {}, collections.defaultdict(list)
    for l in (out / "chk.smt2").read_text().splitlines():
        m = re.match(r"\((declare|define)-fun (\|[^|]*\|) \((?:\(state \|chk_s\|\)|\|chk_s\|)\) (.*)", l)
        n = re.match(r"  \(= (.*) \((\|chk#[^|]*\|) next_state\)\)", l)
        if m:
            k = 0; d = 0                                # the type: a word or a bracket
            while k < len(m[3]) and (d or m[3][k] not in " )"):
                d += {"(": 1, ")": -1}.get(m[3][k], 0); k += 1
            t, rest = m[3][:k], m[3][k:].split(" ; ")[0].strip()
            if m[1] == "define":
                defs[m[2]] = (t, rest[:-1].strip())
            else:
                decl[m[2]] = t
        elif n:
            nxt[n[2]] = n[1]
        elif c := re.match(r"  (\(= (?:\(bvand )?\(select )\((\|chk#\d+#0\|) state\)(.*?\))(?: ; .*)?$", l):
            rom[c[2]].append((c[1], c[3]))                  # a memory's contents at the start
    rom = {k: v for k, v in rom.items() if k[:-2] + "1|" not in defs}      # those nobody writes are tables: no part of the state
    nxt = {k: v for k, v in nxt.items() if k not in rom}
    assert "|chk_n ok|" in defs and (nxt or not any(k in RESETS or k == "clk" for k in ins)), "the solver's model was not understood"
    def inside(x):                                      # the registers behind a signal of the block
        seen, todo, got = set(), [f"|chk_n u.{x}|"], set()
        while todo:
            n = todo.pop()
            if n in seen: continue
            seen.add(n)
            if n in nxt: got.add(n)
            elif n in defs: todo += re.findall(r"\((\|[^|]*\|) state\)", defs[n][1])
        return got
    return dict(state=["u." + x for x in state], inv=bool(inv), used=used, free={x: inside(x) for x in free} if inv else {}, rom=rom, decl=decl, defs=defs, nxt=nxt, ins=ins, outs=outs, regs=sorted(nxt), sel=re.fullmatch(r"\((\|.*\|) state\)", defs["|chk_n mutsel|"][1])[1])


class State:
    """A clock of one copy. prev: the clock before; twin: the state it has the inputs from and, without a clock before, the registers in `shared`"""
    def __init__(s, name, fault, prev=None, twin=None, shared=()):
        s.name, s.fault, s.prev, s.twin, s.shared = name, fault, prev, twin, set(shared)


class Query:
    """What a question needs and no more, each signal of each state a symbol of its own. Registers the copies share are ONE symbol and the
    fault's number is a constant, so what the fault does not touch is the same term twice and the solver has nothing to do for it."""
    def __init__(s, M):
        s.M, s.lines, s.sym, s.asserts, s.roms = M, [], {}, [], set()

    def direct(s, n, st):
        """(symbol, its type and text or None, the signals the text names)"""
        M = s.M; y = f"{n[:-1]}@{st.name}|"; body = where = None
        if n in M["defs"]:
            t, body = M["defs"][n]; where = st
        else:
            t = M["decl"][n]
            if n in M["rom"]:                               # one symbol for all clocks and both copies, and what it holds
                y = f"{n[:-1]}@rom|"
                if y not in s.roms:
                    s.roms.add(y); s.lines.append(f"(declare-const {y} {t})"); s.asserts += [f"(assert {a}{y}{b})" for a, b in M["rom"][n]]
                return y, None, []
            if n == M["sel"]:
                return y, f"(define-fun {y} () {t} #b{st.fault:016b})", []
            if n in M["nxt"] and st.prev:
                body, where = M["nxt"][n], st.prev
            elif st.twin and (n not in M["nxt"] or n in st.shared):
                return None, None, [(n, st.twin)]
        if body is None:
            return y, f"(declare-const {y} {t})", []
        return y, (t, body), [(x, where) for x in set(re.findall(r"\((\|[^|]*\|) state\)", body))]

    def __call__(s, name, st):
        todo = [(name, st)]
        while todo:
            n, q = todo[-1]
            if (n, q.name) in s.sym:
                todo.pop(); continue
            y, text, need = s.direct(n, q)
            miss = [x for x in need if (x[0], x[1].name) not in s.sym]
            if miss:
                todo += miss; continue
            if y is None:
                y = s.sym[need[0][0], need[0][1].name]
            elif isinstance(text, tuple):
                at = need[0][1].name if need else ""
                s.lines.append(f"(define-fun {y} () {text[0]} " + re.sub(r"\((\|[^|]*\|) state\)", lambda m: s.sym[m[1], at], text[1]) + ")")
            elif text:
                s.lines.append(text)
            s.sym[n, q.name] = y; todo.pop()
        return s.sym[name, st.name]

    def port(s, n, st):
        return s(f"|chk_n {n}|", st)

    def given(s, st):                                   # what the inputs keep to
        return f"(and {s.port('ok', st)} {s.port('used', st)})" if s.M["used"] else s.port("ok", st)

    def differ(s, x, y):
        return [(k, f"(distinct {s.port('see_' + k, x)} {s.port('see_' + k, y)})") for k in s.M["outs"]]

    def text(s, goals, values=()):
        v = f"(get-value ({' '.join(values)}))\n" if values else ""
        return "(set-option :produce-models true)\n(set-logic ALL)\n" + "\n".join(s.lines + s.asserts) + f"\n(assert (or false {' '.join(goals)}))\n(check-sat)\n{v}"

def ask(a, q, name, out):
    f = out / "smt" / f"{name}.smt2"; f.parent.mkdir(exist_ok=True); f.write_text(q)
    p = subprocess.Popen([str(BIN / "bitwuzla"), str(f)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True); CHILDREN.add(p)
    try:
        r = p.communicate(timeout=a.solve_limit)[0]
    except subprocess.TimeoutExpired:
        p.kill(); p.communicate(); r = "timeout"
    CHILDREN.discard(p)
    if not a.keep_smt:
        f.unlink()
    w = r.split("\n", 1)[0].strip()
    if w not in ("sat", "unsat", "timeout"):
        sys.exit(f"fault_run: the solver answered {r[:400]!r} to {f}")
    return w, r


def legal(a, M, out):
    """Can the wrapper's `ok` hold for the whole depth after a reset? One that cannot makes every answer "no difference"."""
    rst = next((r for r in RESETS if r in M["ins"]), None); q = Query(M); x = None
    for k in range(a.depth + a.reset_clocks):
        x = State(f"a{k}", 0, x); q.asserts.append(f"(assert {q.given(x)})")
        if rst:
            q.asserts.append(f"(assert (= {q.port(rst, x)} {'true' if RESETS[rst] == (k < a.reset_clocks) else 'false'}))")
    return ask(a, q.text(["true"]), "legal", out)[0]


def reset_run(a, M, q, i):
    """The states after a reset, from any state before it, the same in both copies"""
    rst = next(r for r in RESETS if r in M["ins"]); x = y = None
    for k in range(a.reset_clocks + 1):
        x = State(f"r{k}", 0, x); y = State(f"s{k}", i, y, x, () if k else M["regs"])
        q.asserts.append(f"(assert {q.given(x)})")
        if k < a.reset_clocks:
            q.asserts.append(f"(assert (= {q.port(rst, x)} {'true' if RESETS[rst] else 'false'}))")
    return x, y


def inv_holds(a, M, out):
    """'' if the file's inv holds after a reset and from one clock to the next, else what fails"""
    q = Query(M); x, _ = reset_run(a, M, q, 0)
    if ask(a, q.text([f"(not {q.port('inv', x)})"]), "inv0", out)[0] != "unsat":
        return "after a reset"
    q = Query(M); x = State("a", 0); n = State("an", 0, x); q.asserts += [f"(assert {q.given(x)})", f"(assert {q.port('inv', x)})", f"(assert {q.given(n)})"]
    w, r = ask(a, q.text([f"(not {q.port('inv', n)})"], v := [q(f"|chk_n {k}|", s) for s in (x, n) for k in [*M["ins"], *M["state"]] if k not in ("mutsel", "clk")]), "inv1", out)
    return "" if w == "unsat" else f"from one clock to the next ({w}): " + " ".join(f"{n}={v}" for n, v in re.findall(r"\(\|chk_n ([^|]*)\| ([^()\s]+)\)", r))[:3000]


def by_state(a, M, out, i):
    """Harmless by the file's inv and free registers?"""
    of = collections.defaultdict(list)                  # register: the names it is behind
    for x, rs in M["free"].items():
        for r in rs: of[r].append(x)
    fr = lambda q, r, s: f"(or false false {' '.join(q.port('free_' + x, s) for x in of[r])})"
    def apart(q, x, y):                                 # what must not be: a register that differs and is not free
        return [f"(and (distinct {q(r, x)} {q(r, y)}) (not {fr(q, r, x)}))" if r in of else f"(distinct {q(r, x)} {q(r, y)})" for r in M["regs"]]
    q = Query(M); x, y = reset_run(a, M, q, i)
    if ask(a, q.text(apart(q, x, y)), f"{i}s0", out)[0] != "unsat":
        return False
    q = Query(M); x = State("a", 0); y = State("b", i, None, x, [r for r in M["regs"] if r not in of]); xn, yn = State("an", 0, x), State("bn", i, y)
    yn.twin = xn
    q.asserts += [f"(assert {q.given(x)})", f"(assert {q.port('inv', x)})", f"(assert {q.given(xn)})"]
    q.asserts += [f"(assert (or (= {q(r, x)} {q(r, y)}) {fr(q, r, x)}))" for r in of]
    w, r = ask(a, q.text([g for _, g in q.differ(x, y)] + apart(q, xn, yn)), f"{i}s1", out)
    return w == "unsat"


def solve(a, M, out, i):
    """(verdict, clock, outputs that differ, inputs clock by clock)"""
    rst = next((r for r in RESETS if r in M["ins"]), None)
    def unseen_by(pre):
        """Registers which, equal in both copies, stay equal in the next clock and make the outputs equal, None if there is no
        such set: from all of them, those that can come out different are left out until none can. (A register nobody reads
        may differ.) The state is any the unfaulted block reaches in `pre` clocks."""
        regs = list(M["regs"])                          # (a function a bit: splitcells in solver_model)
        end = time.time() + a.solve_limit
        while time.time() < end:
            q = Query(M); x = None
            for k in range(pre):
                x = State(f"p{k}", 0, x); q.asserts.append(f"(assert {q.given(x)})")
            x = State("a", 0, x); y = State("b", i, None, x, regs); xn, yn = State("an", 0, x), State("bn", i, y)
            q.asserts.append(f"(assert {q.given(x)})")
            goal = [f"(or false {' '.join(g for _, g in q.differ(x, y))})"] + [f"(distinct {q(r, xn)} {q(r, yn)})" for r in regs]
            w, v = ask(a, q.text(goal, goal), f"{i}p{pre}", out)
            if w == "unsat":
                return regs
            v = re.findall(r"\s(true|false)\)(?=[\s)])", v + " ")
            if w != "sat" or len(v) != len(goal) or v[0] == "true":
                return None
            regs = [r for r, d in zip(regs, v[1:]) if d == "false"]
        return None
    if unseen_by(0) is not None or M["inv"] and by_state(a, M, out, i):
        return "harmless", 0, "", ""
    def unroll(n):                                      # both copies for n clocks from one state, reset in the first of them
        q = Query(M); x = y = None; xs, ys = [], []
        for k in range(n):
            x = State(f"a{k}", 0, x); y = State(f"b{k}", i, y, x, () if k else M["regs"]); xs.append(x); ys.append(y)
            q.asserts.append(f"(assert {q.given(x)})")
            if rst:
                q.asserts.append(f"(assert (= {q.port(rst, x)} {'true' if RESETS[rst] == (k < a.reset_clocks) else 'false'}))")
        return q, xs, ys
    def search(depth):
        n = depth + a.reset_clocks; q, xs, ys = unroll(n)
        diffs = [(k, o, g) for k in range(a.reset_clocks, n) for o, g in q.differ(xs[k], ys[k])]
        names = [(k, x) for k in range(n) for x in M["ins"] if x not in ("mutsel", "clk")]
        w, r = ask(a, q.text([g for _, _, g in diffs], [q.port(x, xs[k]) for k, x in names] + [g for _, _, g in diffs]), f"{i}d{depth}", out)
        if w == "sat":
            got = re.findall(r"\s(true|false|#b[01]+|#x[0-9a-f]+)\)(?=[\s)])", r + " ")
            num = lambda s: {"true": 1, "false": 0}[s] if s in ("true", "false") else int("0" + s[1:], 0)
            if len(got) != len(names) + len(diffs):
                return w, ("visible", -1, f"({len(got)} values read, {len(names) + len(diffs)} asked)", "")
            d = [x for x, v in zip(diffs, got[len(names):]) if v == "true"]; first = d[0][0]
            tr = collections.defaultdict(list)
            for (k, x), v in zip(names, got):
                if k <= first and num(v):
                    tr[k].append(f"{x}={num(v):x}")
            return w, ("visible", first - a.reset_clocks, " ".join(o for k, o, _ in d if k == first), "; ".join(f"{k - a.reset_clocks}: {' '.join(tr[k])}" for k in range(first + 1)))
        return w, None
    def equal_at(n, regs):                              # are they equal n clocks after the reset?
        q, xs, ys = unroll(n + a.reset_clocks + 1)
        return ask(a, q.text([f"(distinct {q(r, xs[-1])} {q(r, ys[-1])})" for r in regs]), f"{i}b", out)[0] == "unsat"

    # From a reset: a difference within the first clocks? Most gaps are found there in a moment. If there is none, the longer proof:
    # its first MAX_PRE clocks have no history, so in them no output may differ (just searched), and behind them none of the
    # registers it starts from. Only then the whole depth, which is what takes long
    first = min(max(MAX_PRE, a.depth // 4), a.depth); clear = 0
    w, found = search(first)
    if w == "unsat":
        clear = first
        regs = unseen_by(MAX_PRE) if first >= MAX_PRE else None
        if regs is not None and equal_at(MAX_PRE, regs):
            return "harmless", MAX_PRE, "", ""
        if a.depth > first:
            w, found = search(a.depth)
            clear = a.depth if w == "unsat" else clear
    if w == "sat":
        return found
    return ("unseen" if w == "unsat" else "open"), clear, "", ""


def controls(caught, inside, anywhere, workers=4):
    """The solver's word on CONTROLS of the faults the bench caught, evenly spaced: (those that count, those outside the file's `used`, the
    wrong ones: harmless whatever `used` says). inside, anywhere: a fault's verdict with and without `used` (anywhere None: there is none)"""
    first = caught[::max(1, len(caught) // CONTROLS)][:CONTROLS]; rest = [i for i in caught if i not in first]
    ctl, out, bad, ids = {}, {}, [], first
    with cf.ThreadPoolExecutor(workers) as ex:
        while ids:
            got = dict(zip(ids, ex.map(inside, ids))); again = [i for i in ids if got[i] == "harmless"]
            free = dict(zip(again, ex.map(anywhere, again))) if anywhere else {}
            out.update({i: v for i, v in free.items() if v != "harmless"}); ctl.update({i: v for i, v in got.items() if i not in out})
            bad += [i for i in again if i not in out]
            if bad or len(out) > CONTROLS: break        # (a `used` that shuts out more than it lets in is no rule: main)
            ids = [rest.pop(len(rest) // 2) for _ in range(min(len(rest), len(first) - len(ctl)))]
    return ctl, out, bad


def selftest():
    """controls() with verdicts made up: what must stop the tool does, and a fault outside `used` does not"""
    caught = list(range(1, 61)); n = 0
    def case(what, want, inside, anywhere):
        nonlocal n
        ctl, out, bad = controls(caught, inside, anywhere); got = (len(ctl), len(out), len(bad)); n += got == want
        print(f"{'ok  ' if got == want else 'FAIL'} {what}: (count, outside, wrong) {got}, expected {want}")
    vis = lambda i: "visible"; harm = lambda i: "harmless"; one = lambda i: "harmless" if i == 11 else "visible"
    case("all visible", (6, 0, 0), vis, None)
    case("one harmless, the file has no `used`", (6, 0, 1), one, None)
    case("one harmless with `used`, visible without it: another in its place", (6, 1, 0), one, vis)
    case("one harmless with `used` and without it", (6, 0, 1), one, one)
    case("`used` shuts everything out", (0, 12, 0), harm, vis)
    sys.exit(print(f"{'OK' if n == 5 else '%Error'}: {{'cases': {n}}}") or n != 5)


def entries():
    """blocks.txt: (files of rtl/, arguments) of every line"""
    for l in (ROOT / "tb" / "faults" / "blocks.txt").read_text().splitlines():
        if l.strip() and l[0] != "#":
            f, args = l.split(":", 1); yield f, args.split()


def benches(workers):
    """Every line of blocks.txt as far as fault 0 (--start). A run that cannot start says so and ends with 1, but only to whoever starts it:
    three of them could not for weeks (K60-292)"""
    def one(i, f, r):
        k = r.index("--") if "--" in r else len(r)
        cmd = [sys.executable, __file__, *r[:k], "-n", "1", "--start", "--tag", f"bench{i}", *r[k:]]
        p = subprocess.Popen(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True); CHILDREN.add(p)
        o = p.communicate()[0]; CHILDREN.discard(p)
        good = p.returncode == 0 and "fault 0 passed" in o
        print(f"{'ok  ' if good else 'FAIL'} {f}: " + (next(l for l in o.splitlines() if "fault 0 passed" in l) if good else "\n     ".join(o.strip().splitlines()[-6:])), flush=True)
        return good
    runs = [e for e in entries() if not e[1][0].endswith(".py")]; own = [f for f, r in entries() if r[0].endswith(".py")]
    with cf.ThreadPoolExecutor(workers) as ex:
        got = list(ex.map(lambda x: one(x[0], *x[1]), enumerate(runs)))
    print(f"not tried, a script of its own: {', '.join(own) or 'none'}\n{'OK' if all(got) else '%Error'}: {{'entries': {len(got)}, 'started': {sum(got)}}}")
    sys.exit(not all(got))


def changed(ref, rest):
    """The runs blocks.txt has for the files of rtl/ that differ from ref"""
    files = {Path(f).name for f in sh(["git", "diff", "--name-only", ref, "--", "rtl"], cwd=ROOT).split()}
    runs, known = [], set()
    for f, args in entries():
        known |= set(f.split())
        if files & set(f.split()):
            runs.append(args)
    print(f"{len(files)} files of rtl/ differ from {ref}; no fault run for: {' '.join(sorted(files - known)) or 'none of them'}", flush=True)
    bad = []
    for r in runs:
        k = r.index("--") if "--" in r else len(r)
        tool = [] if r[0].endswith(".py") else [__file__]           # a block with a script of its own around this one (tools/recon_replay.py)
        if subprocess.run([sys.executable, *tool, *r[:k], *rest, *r[k:]], cwd=ROOT).returncode:
            bad.append(" ".join(r))
    sys.exit("fault_run: NO RESULT from " + "; ".join(bad) if bad else 0)


def ended(*_):
    """Stopped from outside: no bench and no solver may run on without us."""
    for p in list(CHILDREN):
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    os._exit(143)


def main():
    signal.signal(signal.SIGTERM, ended); signal.signal(signal.SIGINT, ended)
    if len(sys.argv) > 2 and sys.argv[1] == "--changed":
        changed(sys.argv[2], sys.argv[3:])
    if sys.argv[1:2] == ["--benches"]:
        benches(int(sys.argv[2]) if len(sys.argv) > 2 else 4)
    if sys.argv[1:] == ["--selftest"]:
        selftest()
    argv, envs = (sys.argv[1:sys.argv.index("--")], sys.argv[sys.argv.index("--") + 1:]) if "--" in sys.argv else (sys.argv[1:], [])
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("bench", help="the top tb/runner.py builds"); p.add_argument("module", nargs="?", help="its test module (default test_<bench>)")
    p.add_argument("--block", help="the module that gets the faults (default: the top), instantiated once under it")
    p.add_argument("-n", "--faults", type=int, default=400); p.add_argument("--seed", type=int, default=1); p.add_argument("-j", "--workers", type=int, default=4)
    p.add_argument("--only", action="append", default=[], help="faults only in this source file, or file:line (more than once)")
    p.add_argument("--keep", action="append", default=[], help="a signal inside the block that the bench reads")
    p.add_argument("--limit", type=float, default=4, help="a run is hung after this many times the clean run's time, plus 10 s")
    p.add_argument("--depth", type=int, default=16); p.add_argument("--reset-clocks", type=int, default=2)
    p.add_argument("--solve-limit", type=float, default=60); p.add_argument("--keep-smt", action="store_true"); p.add_argument("--no-solve", action="store_true")
    p.add_argument("--map-mem", type=int, default=0, metavar="N", help="the solver gets memories of up to N words as flip-flops: for a block where yosys' SMT2 writer sees a loop through an array")
    p.add_argument("--again", action="store_true", help="same netlist and build, only the faults the bench missed last time")
    p.add_argument("--solve-only", action="store_true", help="no bench run: the solver on the faults missed last time")
    p.add_argument("--start", action="store_true", help="only whether the run can start: the netlist, its build and fault 0")
    p.add_argument("--controls", help="ask the solver first about these caught faults, not about some evenly spaced ones")
    p.add_argument("--ids", help="only these faults, e.g. 3,17"); p.add_argument("--tag", default="")
    a = p.parse_args(argv); a.block = a.block or a.bench; t0 = time.time()
    tag = "faults" + (f"_{a.tag}" if a.tag else "") + (f"_{a.block}" if a.block != a.bench else "")
    out = ROOT / "build" / f"faults_{a.block}{'_' + a.tag if a.tag else ''}"
    # the netlist is no use to anybody's compiler cache
    env = dict(os.environ, TS_BUILD_TAG=tag, CCACHE_DISABLE="1", **dict(e.split("=", 1) for e in envs))
    res = out / "results.tsv"; again = a.again or a.solve_only or bool(a.ids)
    run = lambda **e: subprocess.run([sys.executable, "tb/runner.py", a.bench] + ([a.module] if a.module else []), cwd=ROOT, env=dict(env, **e), capture_output=True, text=True)
    old = {}
    if again:
        if not res.exists():
            sys.exit(f"fault_run: no {res}: a full run first")
        old = {int(x[0]): x[1:] for x in (l.split("\t") for l in res.read_text().splitlines())}
    else:
        shutil.rmtree(out, ignore_errors=True); out.mkdir(parents=True)
        r = run(TS_SHOW="1")
        if r.returncode:
            sys.exit(r.stdout + r.stderr)
        conf = json.loads(r.stdout.strip().splitlines()[-1])
        shutil.rmtree(conf["build_dir"], ignore_errors=True)
        build_netlist(a, conf, out)
    net = {"TS_NETLIST": f"{a.block}={out / (a.block + '.sv')}"}
    faults = [l for l in (out / "faults.txt").read_text().splitlines() if l.startswith("mutate")]
    t1 = time.time()
    if not again:
        # the RTL itself, in a build of its own; then the netlist
        if not a.start:
            rtl = run(TS_BUILD_TAG=tag + "_rtl"); shutil.rmtree(conf["build_dir"] + "_rtl", ignore_errors=True)
            if rtl.returncode:
                sys.exit(f"fault_run: the RTL does not pass its bench\n{(rtl.stdout + rtl.stderr)[-2000:]}")
        r = run(TS_BUILD_ONLY="1", **net)
        if r.returncode:
            sys.exit(f"fault_run: the netlist does not build\n{(r.stdout + r.stderr)[-3000:]}")
    env.update(net); t2 = time.time()
    if not a.solve_only:
        v, clean, msg = run_bench(a, env, out, 0, None)
        if v != "passed":
            sys.exit(f"fault_run: fault 0 (none) {v}: {msg}. The netlist or the bench is wrong, no fault was run")
        print(f"{a.block}: {len(faults)} faults, netlist {t1 - t0:.0f} s, build {t2 - t1:.0f} s, fault 0 passed in {clean} s", flush=True)
        if a.start:
            sys.exit(0)
    ids = [int(x) for x in a.ids.split(",")] if a.ids else [i for i in range(1, len(faults) + 1) if not again or old[i][0] == "passed"]
    got = dict(old)
    if not a.solve_only:
        with cf.ThreadPoolExecutor(a.workers) as ex:
            for i, r in zip(ids, ex.map(lambda i: run_bench(a, env, out, i, a.limit * clean + 10), ids)):
                got[i] = [r[0], str(r[1]), r[2].replace("\t", " "), "", "", "", ""]
        v = run_bench(a, env, out, 0, None)[0]
        if v != "passed":
            sys.exit(f"fault_run: fault 0 {v} after the runs")
    save = lambda: res.write_text("".join("\t".join([str(i), *got[i]]) + "\n" for i in sorted(got)))
    save(); t3 = time.time()
    miss = [i for i in ids if got[i][0] == "passed"]
    if miss and not a.no_solve:
        M = solver_model(a, out)
        if M["inv"] and (e := inv_holds(a, M, out)):
            sys.exit(f"fault_run: inv of tb/faults/{a.block}.v does not hold {e}")
        caught = [int(x) for x in a.controls.split(",")] if a.controls else [i for i in sorted(got) if got[i][0] == "failed"]
        ctl, outside, bad = controls(caught, lambda i: solve(a, M, out, i)[0], (lambda i: solve(a, dict(M, used=False), out, i)[0]) if M["used"] else None, a.workers)
        if outside:
            print("caught by the bench outside the file's `used`: " + ", ".join(f"{i} ({v} without it)" for i, v in outside.items()), flush=True)
        # a difference the solver finds says that the wrapper lets something through; where it finds none (too deep, or too hard for it),
        # at least the wrapper's rules must not contradict each other
        if bad or len(outside) > CONTROLS or not any(v == "visible" for v in ctl.values()) and legal(a, M, out) != "sat":
            sys.exit(f"fault_run: the solver's wrapper is wrong (tb/faults/{a.block}.v, build/faults_{a.block}/chk.v): of faults the bench caught it says {ctl}, outside `used` {outside}")
        print("controls, caught by the bench: " + ", ".join(f"{i} {v}" for i, v in ctl.items()), flush=True)
        with cf.ThreadPoolExecutor(a.workers) as ex:
            for i, (v, k, o, tr) in zip(miss, ex.map(lambda i: solve(a, M, out, i), miss)):
                got[i][3:] = [v, str(k), o, tr]
        save()
    t4 = time.time()
    # ---- the report ----
    n = collections.Counter(x[0] for x in got.values()); s = collections.Counter(x[3] or "not asked" for x in got.values() if x[0] == "passed")
    L = [f"{a.block} in the bench of {a.bench}: {len(got)} faults (seed {a.seed}) on {len({primary(f) for f in faults})} source lines: caught {n['failed'] + n['hung'] + n['stopped']} "
         f"({n['failed']} failed, {n['hung']} hung, {n['stopped']} stopped the simulator), missed {n['passed']}: " + ", ".join(f"{c} {k}" for k, c in s.most_common()),
         f"visible: a difference within {a.depth} clocks of a reset exists. unseen: none in {a.depth} clocks, which is no proof that there is none. harmless: proven."]
    by = collections.defaultdict(list)
    for i, x in got.items():
        if x[0] == "passed":
            by[primary(faults[i - 1])].append(i)
    order = ["visible", "open", "", "unseen", "harmless"]
    for want in order:
        for (f, l), ii in sorted(by.items()):
            ii = [i for i in ii if got[i][3] == want]
            if not ii:
                continue
            src = ROOT / "rtl" / f; text = src.read_text().splitlines()[l - 1].strip()[:130] if src.exists() and l else ""
            L.append(f"\n{want or 'not asked'}  {f}:{l}  {text}")
            for i in ii:                                # (the inputs of one example a line; all are in results.tsv)
                x = got[i]; L.append(f"   {i:4d} {describe(faults[i - 1])}" + (f"   clock {x[4]}: {x[5]}" + (f"\n        {x[6][:400]}" if i == ii[0] else "") if want == "visible"
                                     else f"   none in {x[4]} clocks" if want in ("open", "unseen") else ""))
    for i in sorted(got):
        if got[i][0] == "stopped":
            L.append(f"stopped  {i} {describe(faults[i - 1])} {primary(faults[i - 1])}: {got[i][2]}")
    L.append(f"\ncost: netlist {t1 - t0:.0f} s, builds {t2 - t1:.0f} s, {0 if a.solve_only else len(ids)} runs {t3 - t2:.0f} s, solver {t4 - t3:.0f} s on {a.workers} workers")
    (out / "report.txt").write_text("\n".join(L) + "\n"); print("\n".join(L))


if __name__ == "__main__":
    main()
