#!/usr/bin/env python3
"""recon_replay.py: recon_top alone on recorded ports, and its fault run (AV1-31, docs/fault-runs.md)

    python tools/recon_replay.py                             # record every stream of RECORDINGS, then the fault run over all of them
    python tools/recon_replay.py --record [name ...]         # only the recordings (all, or these)
    python tools/recon_replay.py --faults [-n 200] [-j 4]    # only the fault run, on the recordings that are there
    python tools/recon_replay.py --faults --from list1         # goes on at this recording with the faults still missed

recon_top has no bench of its own, and a decoder run for every fault is too slow. So one decoder run a stream writes recon_top's ports down
clock by clock (tb/runner.py dec_host with RECON_REC, a module bound into recon_top), and recon_top alone is driven with the recorded
inputs (tb/runner.py recon_replay, tb/test_recon_replay.py): every output is compared in every clock, an address or data only with its enable.
The faults missed on one recording run on the next one.

After a change of recon_top the recordings are void: the clocks are others. A full run makes them again; --faults refuses older ones.
Results: build/recon_replay/ (recordings), build/faults_recon_top/ (tools/fault_run.py; found.tsv: the recording that caught each fault)."""
import argparse, concurrent.futures as cf, hashlib, json, os, re, shutil, subprocess, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
W = ROOT / "build" / "recon_replay"
sys.path.insert(0, str(ROOT / "tools"))
import rtl_files                                                         # noqa: E402

# the decoder's build: the chip's reconstruction, small pictures; and the parameters dec_top gives recon_top then (the recorder checks them)
CFG = dict(FBX=10, FBY=10, ITX_LANES=2, FRAME_URAM=1, FRAME_WIN=5, FRAME_WIN2=3, TS_POOL=10, SB128=1, TE=2, REF_RING=8, PK10=1, RCH2=1, HW8=2, ITX_UNROLL=1)
PAR = dict(FBX=10, FBY=10, ITX_LANES=2, ITX_UNROLL=1, IP_LANES=4, ML2R=6, ML2C=8, FRAME_WIN=5, REF_RING=8, HW8=2, PK10=1, RCH2=1, NBQ=4)
ARGON = ROOT / "streams/argon/profile0_core/streams"
RECORDINGS = json.loads((ROOT / "tb/faults/recon_streams.json").read_text())
SLOW = ("hdr", "rh", "ihdr", "ref_slot", "ref_planes", "ref_dims", "ref_scales", "cur_planes")      # inputs that change once a frame or block
# outputs that mean something only with an enable
ENABLE = [("fb2_", "fb2_we"), ("fb4_", "fb4_we"), ("fb16_", "fb16_we"), ("fb4c_", "fb4c_we"), ("fb4d_", "fb4d_we"), ("mi_blk_", "mi_blk_we"), ("mi_tx_", "mi_tx_we"),
          ("mi_cd_mask", "mi_cd_we"), ("mi_cd_idx", "mi_cd_we"), ("mi_cd_", "(mi_cd_we || mi_cd_clr)"), ("m_axi_ar", "m_axi_arvalid"), ("m_axi2_ar", "m_axi2_arvalid"),
          ("fb_", "fb_re")]
LANES = {"fb4_wdata": 4, "fb4c_wdata": 4, "fb16_wdata": 16}              # data with an enable a sample


def sources():
    return rtl_files.Tree(ROOT).files("recon_top")


def state(name):
    """What a recording belongs to: recon_top's RTL, this file with the build in it, and its stream and frames."""
    h = hashlib.sha256(json.dumps({k: v for k, v in RECORDINGS[name].items() if k != "for"}, sort_keys=True).encode())
    for f in sorted(map(str, sources())) + [__file__]:
        h.update(Path(f).read_bytes())
    return h.hexdigest()[:16]


def put(name, text):
    """Written only when it is another text, so that make does not build again."""
    if not (W / name).exists() or (W / name).read_text() != text:
        (W / name).write_text(text)


def generate():
    """recon_rec.sv, bound into the decoder's recon_top, and recon_replay.sv, a top around recon_top alone, from the port list Yosys reads"""
    g = " ".join(f"-G {k}={v}" for k, v in PAR.items())
    (W / "ports.ys").write_text(f"read_slang --keep-hierarchy -D SYNTHESIS --top recon_top {g} {' '.join(map(str, sources()))}\nselect recon_top\nwrite_json -selected ports.json\n")
    subprocess.run([ROOT / "toolchain/oss-cad-suite/bin/yosys", "-m", "slang", "-q", "ports.ys"], cwd=W, check=True)
    m = next(v for k, v in json.loads((W / "ports.json").read_text())["modules"].items() if "recon_top" in k)
    P = {k: (p["direction"], len(p["bits"])) for k, p in m["ports"].items()}
    slow = list(SLOW); assert all(k in P for k in slow)
    ins = [k for k, (d, _) in P.items() if d == "input" and k not in ("clk", "rst", *slow)]
    outs = [k for k, (d, _) in P.items() if d == "output"]
    width = lambda l: sum(P[k][1] for k in l)
    pad = lambda n: (n + 31) // 32 * 32
    IW, SW, OW = width(ins) + 1, width(slow), width(outs)
    enables = {w for _, e in ENABLE for w in re.findall(r"\w+", e)}; assert all(k in outs for k in enables), sorted(enables - set(outs))
    mask = {k: next(e for p, e in ENABLE if k.startswith(p)) for k in outs if k not in enables and any(k.startswith(p) for p, _ in ENABLE)}
    RDY = "o_blk_ready"; nr = P[RDY][1]                                  # the one unpacked port
    val = lambda k: "{" + ", ".join(f"{k}[{i}]" for i in range(nr)) + "}" if k == RDY else k

    def see(k):
        if k in LANES:
            p = k.split("_")[0]
            return "{" + ", ".join(f"({p}_we && {p}_be[{i}]) ? {k}[{10 * i} +: 10] : 10'd0" for i in reversed(range(LANES[k]))) + "}"
        return f"({mask[k]}) ? {val(k)} : '0" if k in mask else val(k)
    assert all(P[k][1] == 10 * n for k, n in LANES.items())
    port = lambda k: f"logic {k} [0:{nr - 1}]" if k == RDY else f"logic [{P[k][1] - 1}:0] {k}"
    sees = "".join(f"    wire [{P[k][1] - 1}:0] see_{k} = {see(k)};\n" for k in outs)
    every = ins + slow + outs
    VI, VS, VO = "{rst, " + ", ".join(ins) + "}", "{" + ", ".join(slow) + "}", "{" + ", ".join("see_" + k for k in outs) + "}"
    par = ", ".join(f"parameter int {k} = {v}" for k, v in PAR.items()); con = ", ".join(f".{k}({k})" for k in PAR)
    sums = "".join(f"            if (see_{k} != vo[{width(outs[i + 1:])} +: {P[k][1]}]) $display(\"clock %0d {k}: %h, recorded %h\", n, see_{k}, vo[{width(outs[i + 1:])} +: {P[k][1]}]);\n" for i, k in enumerate(outs))
    put("recon_rec.sv", f"""// written by tools/recon_replay.py: recon_top's ports, clock by clock, into recon_ports.bin
/* verilator lint_off */
module recon_rec #({", ".join(f"parameter int {k} = 0" for k in PAR)}) (input logic clk, input logic rst,
{("," + chr(10)).join("    input " + port(k) for k in every)});
{sees}    logic [{pad(IW) - 1}:0] vi, qi; logic [{pad(SW) - 1}:0] vs, qs; logic [{pad(OW) - 1}:0] vo, qo; logic [31:0] f; int fd, n;
    assign vi = {pad(IW)}'({VI}); assign vs = {pad(SW)}'({VS}); assign vo = {pad(OW)}'({VO});
    initial begin
        if ({" || ".join(f"{k} != {v}" for k, v in PAR.items())}) $fatal(1, "recon_rec: dec_top builds recon_top with other parameters than tools/recon_replay.py");
        n = 0; fd = $fopen("recon_ports.bin", "wb");
    end
    always @(posedge clk) begin
        f = {{29'd0, n == 0 || vo != qo, n == 0 || vs != qs, n == 0 || vi != qi}};
        $fwrite(fd, "%u", f); if (f[0]) $fwrite(fd, "%u", vi); if (f[1]) $fwrite(fd, "%u", vs); if (f[2]) $fwrite(fd, "%u", vo);
        qi <= vi; qs <= vs; qo <= vo; n <= n + 1;
    end
    final $fclose(fd);
endmodule
bind recon_top recon_rec #({con}) u_rec (.clk, .rst, {", ".join("." + k for k in every)});
""")
    put("recon_replay.sv", f"""// written by tools/recon_replay.py: recon_top alone, its inputs from +ports=<recording>; every output compared, clock by clock
/* verilator lint_off */
module recon_replay #({par}) (input logic clk, output logic [31:0] n, output logic bad, output logic fin, output logic [31:0] first);
    logic rst;
{"".join(f"    {port(k)};{chr(10)}" for k in every)}{sees}`ifdef FLAT_PORTS
    wire [{nr - 1}:0] flat_rdy; always_comb for (int i = 0; i < {nr}; i++) {RDY}[i] = flat_rdy[{nr - 1} - i];
`endif
    recon_top #({con}) u_rc (.clk, .rst, {", ".join("." + k for k in every if k != RDY)},
`ifdef FLAT_PORTS
        .{RDY}(flat_rdy));
`else
        .{RDY});
`endif
`ifndef SYNTHESIS
    logic [{pad(IW) - 1}:0] vi; logic [{pad(SW) - 1}:0] vs; logic [{pad(OW) - 1}:0] vo, wo; logic [31:0] f; int fd, r; string path; logic have;
    assign {VI} = vi[{IW - 1}:0]; assign {VS} = vs[{SW - 1}:0]; assign wo = {pad(OW)}'({VO});
    initial begin
        vi = '0; vs = '0; vo = '0; n = 0; bad = 0; fin = 0; first = 0; have = 0;
        if (!$value$plusargs("ports=%s", path)) $fatal(1, "recon_replay: no +ports="); fd = $fopen(path, "rb"); if (fd == 0) $fatal(1, "recon_replay: cannot open %s", path);
    end
    // the record of clock n holds what the ports were at its rising edge: driven after the edge before, compared at the edge
    always @(negedge clk) if (!fin) begin
        r = $fread(f, fd);
        if (r != 4) begin fin = 1; have = 0; end
        else begin
            f = {{<<8{{f}}}};
            if (f[0]) begin r = $fread(vi, fd); vi = {{<<8{{vi}}}}; end
            if (f[1]) begin r = $fread(vs, fd); vs = {{<<8{{vs}}}}; end
            if (f[2]) begin r = $fread(vo, fd); vo = {{<<8{{vo}}}}; end
            have = 1;
        end
    end
    always @(posedge clk) if (have) begin
        n <= n + 1;
        if (wo != vo && !bad) begin bad <= 1; first <= n;
{sums}        end
    end
`endif
endmodule
""")


def run(cmd, log, **env):
    with open(log, "w") as f:
        return subprocess.run([str(c) for c in cmd], cwd=ROOT, stdout=f, stderr=subprocess.STDOUT, env=dict(os.environ, **{k: str(v) for k, v in env.items()})).returncode


def record(names, workers):
    W.mkdir(parents=True, exist_ok=True); generate()
    env = dict(CFG, RECON_REC=W / "recon_rec.sv", TS_BUILD_TAG="recon_rec"); bench = [sys.executable, "tb/runner.py", "dec_host", "test_dec_host_inter"]
    if run(bench, W / "build.log", TS_BUILD_ONLY=1, **env):
        sys.exit(f"recon_replay: the decoder with the recorder does not build: {W / 'build.log'}")

    def one(name):
        r = RECORDINGS[name]; d = W / "run" / name; shutil.rmtree(d, ignore_errors=True); d.mkdir(parents=True); t = time.time()
        ivf = ARGON / r["stream"] if "/" not in r["stream"] else ROOT / r["stream"]
        rc = run(bench, W / f"{name}.log", TS_RUN_ONLY=1, TS_TEST_DIR=d, TS_IVF=ivf, **r.get("env", {}), **env)
        if rc == 0:
            os.replace(next(d.rglob("recon_ports.bin")), W / f"{name}.bin"); (W / f"{name}.state").write_text(state(name))
        shutil.rmtree(d, ignore_errors=True)
        print(f"{name}: " + (f"recorded in {time.time() - t:.0f} s, {(W / f'{name}.bin').stat().st_size / 1e6:.1f} MB" if rc == 0 else f"FAILED, {W / name}.log"), flush=True)
        return rc
    with cf.ThreadPoolExecutor(workers) as ex:
        if any(list(ex.map(one, names))):
            sys.exit("recon_replay: a recording failed")


def faults(a, rest):
    names = list(RECORDINGS)
    old = [n for n in names if not (W / f"{n}.state").exists() or (W / f"{n}.state").read_text() != state(n)]
    if old:
        sys.exit(f"recon_replay: no recording of this RTL for {', '.join(old)}: --record first")
    out = ROOT / "build" / "faults_recon_top"; found = out / "found.tsv"
    names = names[names.index(a.go_on):] if a.go_on else names
    for name in names:
        again = name != names[0] or bool(a.go_on)
        cmd = [sys.executable, "tools/fault_run.py", "recon_replay", "--block", "recon_top", "--only", "recon_top.sv", "-n", a.faults_n, "-j", a.workers, "--no-solve", *(["--again"] if again else []), *rest,
               "--", f"RR_SV={W / 'recon_replay.sv'}", f"TS_PLUSARGS=+ports={W / name}.bin", "SIM_FAST=1", "SIM_THREADS=1"]
        had = {l.split("\t")[0] for l in found.read_text().splitlines()} if again and found.exists() else set()
        if subprocess.run([str(c) for c in cmd], cwd=ROOT).returncode:
            sys.exit(f"recon_replay: the fault run on {name} ended with an error")
        res = [l.split("\t") for l in (out / "results.tsv").read_text().splitlines()]; new = [r for r in res if r[1] != "passed" and r[0] not in had]
        with open(found, "a" if again else "w") as f:
            f.writelines(f"{r[0]}\t{name}\t{r[3]}\n" for r in new)
        print(f"== {name}: {len(new)} more caught, {sum(r[1] == 'passed' for r in res)} of {len(res)} still missed", flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--record", nargs="*", metavar="NAME"); p.add_argument("--faults", action="store_true"); p.add_argument("--from", dest="go_on", choices=list(RECORDINGS))
    p.add_argument("-n", dest="faults_n", type=int, default=200); p.add_argument("-j", dest="workers", type=int, default=4)
    a, rest = p.parse_known_args()
    if a.record is not None or not a.faults:
        record(a.record or list(RECORDINGS), a.workers)
    if a.faults or a.record is None:
        faults(a, rest)


if __name__ == "__main__":
    main()
