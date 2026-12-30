#!/usr/bin/env python3
"""boundary_room.py: is the upscaler of the boundary lines fast enough in every picture? (rtl/fc_plane.sv, K60-292)

With super-resolution, restoration copies the deblocked lines around a stripe boundary out of lr_bstore without asking whether they are
there. That they are rests on two things (docs/filter-chain.md):
  order: a block goes to CDEF and to lr_bconv in the same clock, so a column's boundary lines are past that point before its picture lines
         leave CDEF, whatever stalls; nothing behind it can hold the boundary lines back (u_srb's out_ready is 1);
  rate:  both upscalers run the same columns with the same overhead, and the boundary lines' (u_srb) needs fewer clocks a column for its
         lines than the picture lines' (u_sra).
This checks the rate, for every coded height up to 2,304, superblocks of 64 and 128, luma and 4:2:0 chroma. The samples a clock (NL) of the two
are read from the elaborated RTL, as fc_top builds them. A line of S samples takes ceil(S / NL) clocks.

    tools/boundary_room.py                the least room, clocks a column; exit 1 if a plane has none
    tools/boundary_room.py --selftest     that, and the same RTL with a chroma picture upscaler of 4 samples a clock, which must be refused"""
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def rates(rtl):
    """{LUMA: (NL of u_sra, NL of u_srb)} of every fc_plane under fc_top"""
    files = subprocess.run([sys.executable, ROOT / "tools" / "rtl_files.py", "fc_top"], capture_output=True, text=True, check=True).stdout.split()
    with tempfile.TemporaryDirectory() as d:
        r = subprocess.run([ROOT / "toolchain" / "oss-cad-suite" / "bin" / "verilator", "--json-only", "-Wno-fatal", "-Wno-lint", "-DSYNTHESIS", "--top-module", "fc_top",
                            "--Mdir", d, *(rtl / Path(f).name for f in files)], capture_output=True, text=True)
        if r.returncode:
            sys.exit(f"%Error: boundary_room: {r.stderr[-1500:]}")
        mods = {m["addr"]: m for m in json.loads(next(Path(d).glob("*.tree.json")).read_text())["modulesp"]}
    def param(m, name):
        v = next(s for s in m["stmtsp"] if s["type"] == "VAR" and s["name"] == name)["valuep"][0]["name"]
        return int(re.sub(r"^\d+'s?h", "0x", v), 0)
    def cells(x):
        if isinstance(x, dict):
            if x.get("type") == "CELL":
                yield x
            for v in x.values():
                yield from cells(v)
        elif isinstance(x, list):
            for v in x:
                yield from cells(v)
    got = {}
    for m in mods.values():
        if m.get("origName", m["name"]) == "fc_plane":
            nl = {c["name"]: param(mods[c["modp"]], "NL") for c in cells(m["stmtsp"]) if mods[c["modp"]].get("origName") == "sr_stream"}
            got[param(m, "LUMA")] = nl["u_sra"], nl["u_srb"]
    if set(got) != {0, 1}:
        sys.exit(f"%Error: boundary_room: fc_plane with LUMA {sorted(got)} under fc_top, expected 0 and 1")
    return got


def bands():
    """(chroma, height, superblock, first row, picture lines, boundary lines) of a column in every band that has boundary lines"""
    for sb in (64, 128):
        for h in range(8, 2305, 8):
            for r in range(0, h // 4, sb // 4):
                n = min(sb // 4, h // 4 - r); first = r == 0; last = r + n == h // 4
                for c in (0, 1):
                    row0, nb, sh = r >> c, n >> c, 12 if c else 16                      # a band comes shifted up by sh lines (lr_stream)
                    lines = 4 * nb + (0 if first else sh) - (0 if last else sh)
                    per = 8 if c else 16; k = 0
                    for ra in range(row0 - (0 if first else 2), row0 + nb - (0 if last else 2)):       # lr_bconv: is_bot, is_top
                        k += 2 * ((ra + 2 - c) % per == 0) + 2 * ((ra + 3 - c) % per == 0)
                    if k:
                        yield c, h, sb, r, lines, k


def check(rtl, say=print):
    nl = rates(rtl); least = {}
    for c, h, sb, r, lines, k in bands():
        a, b = nl[1 - c]; seg = 4 if c else 8
        p, q = lines * -(-seg // a), k * -(-seg // b)
        if c not in least or p - q < least[c][0]:
            least[c] = p - q, f"height {h}, superblocks of {sb}, band at row {r}: {lines} lines in {p} clocks, {k} boundary lines in {q}"
    for c in (0, 1):
        say(f"{'chroma' if c else 'luma'}: NL {nl[1 - c][0]} and {nl[1 - c][1]}, least room {least[c][0]} clocks a column ({least[c][1]})")
    return {("chroma" if c else "luma"): least[c][0] for c in (0, 1)}


def main():
    room = check(ROOT / "rtl"); bad = [p for p in room if room[p] <= 0]
    if bad:
        sys.exit(f"%Error: boundary_room: no room in {', '.join(bad)}: restoration could read boundary lines before they are written (rtl/fc_plane.sv, u_sra and u_srb)")
    if sys.argv[1:] == ["--selftest"]:
        with tempfile.TemporaryDirectory() as d:
            rtl = Path(d) / "rtl"; shutil.copytree(ROOT / "rtl", rtl); f = rtl / "fc_plane.sv"
            t, n = re.subn(r"(\.NL\(\(LUMA != 0\) \? \d+ : )\d+(\)\) u_sra)", r"\g<1>4\2", f.read_text())
            if n != 1:
                sys.exit("%Error: boundary_room: the planted fault found no place in fc_plane.sv")
            f.write_text(t); planted = check(rtl, lambda s: print("  planted,", s))
        if planted["chroma"] > 0 or planted["luma"] != room["luma"]:
            sys.exit(f"%Error: boundary_room: chroma at 4 samples a clock was not refused: {planted}")
    print(f"OK: {{'room_luma': {room['luma']}, 'room_chroma': {room['chroma']}}}")


main()
