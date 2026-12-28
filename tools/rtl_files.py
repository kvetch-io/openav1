#!/usr/bin/env python3
"""The RTL files a module needs, in compile order (WF-106). No list by hand: the order is the image's (fpga/u200/build.sh --sources,
the one list), the choice follows the source text: every `package::` and every instantiated module, and what those need in turn.

    tools/rtl_files.py <module | file> ...   the files for these tops, one a line, from the repository root
    tools/rtl_files.py --image               the image's rtl files (without the FPGA shell)
    tools/rtl_files.py --check               the list itself: no file twice, every file there, a package in front of its users,
                                             nothing dec_host needs left out, and every other rtl file's needs met

A file outside rtl/ (a probe of tb/, a variant to try) is read for what it needs and not printed; a module it declares is taken
from it, not from rtl/. Modules in rtl/ that the image does not have (bench tops, frame_mem) come after the image's.
Used by tb/runner.py, tools/lockstep.sh and tools/lint_all.sh; --check is the nightly suite source_list, and bin/nightly_run.sh's
first step."""
import re, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

class BadList(Exception):
    pass

def text(f):
    """a file without its comments and strings"""
    return re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"', " ", f.read_text(errors="replace"), flags=re.S)

def declared(t):
    return re.findall(r"^\s*(?:\(\*.*?\*\)\s*)?(?:module|package|interface)\s+(?:automatic\s+)?(\w+)", t, re.M)

def used(t):
    """(packages, names in the place of a module in an instantiation: also types of functions, keywords)"""
    return (set(re.findall(r"\b([A-Za-z]\w*)\s*::", t)),
            set(re.findall(r"\b(\w+)\s*#\s*\(", t)) | set(re.findall(r"\b(\w+)\s+(?:\\\S+\s|\w+)\s*(?:\[[^\]]*\]\s*)?\(", t)))

class Tree:
    def __init__(self, root=ROOT):
        self.root, self.rtl = Path(root), Path(root) / "rtl"
        p = subprocess.run([str(self.root / "fpga" / "u200" / "build.sh"), "--sources"], capture_output=True, text=True)
        image = [Path(x) for x in p.stdout.split()]
        self.image = [f for f in image if f.parent == self.rtl]
        if p.returncode or len(self.image) < 50:
            raise BadList(f"fpga/u200/build.sh --sources gives no list: {p.stderr.strip()[-200:]}")
        twice = sorted({f.name for f in image if image.count(f) > 1})
        if twice:
            raise BadList(f"fpga/u200/build.sh lists twice: {' '.join(twice)}")
        gone = [str(f.relative_to(self.root)) for f in image if not f.is_file()]
        if gone:
            raise BadList(f"fpga/u200/build.sh lists files that are not there: {' '.join(gone)}")
        # modules the image takes from elsewhere (frame_mem: synth/vivado/frame_mem_pr.sv stands in for the simulation's)
        self.shell = {n for f in image if f not in self.image for n in declared(text(f))}
        self.order = self.image + sorted(set(self.rtl.glob("*.sv")) - set(self.image))
        self.text = {f: text(f) for f in self.order}
        self.home = {}                               # name -> the file that declares it
        for f in self.order:
            for n in declared(self.text[f]):
                if n in self.home:
                    raise BadList(f"{n} is declared in {self.home[n].name} and in {f.name}")
                self.home[n] = f

    def needs(self, f, home):
        """the files f uses by name"""
        packages, modules = used(self.text[f])
        for p in sorted(packages):
            if p.endswith("_pkg") and p not in home:
                raise BadList(f"{f.name} uses {p}, which no file of rtl/ declares")
        return {home[n] for n in packages | modules if n in home} - {f}

    def files(self, *tops):
        """the rtl files for these tops (module names or paths), in compile order"""
        home, todo, seen = dict(self.home), [], set()
        for t in tops:
            f = Path(t) if str(t).endswith((".sv", ".v")) else self.rtl / f"{t}.sv"
            f = f if f.is_absolute() else Path.cwd() / f
            if not f.is_file():
                raise BadList(f"no {t}")
            if f not in self.text:
                self.text[f] = text(f)
                home.update((n, f) for n in declared(self.text[f]))
            todo.append(f)
        while todo:
            f = todo.pop()
            if f not in seen:
                seen.add(f); todo += self.needs(f, home)
        return [f for f in self.order if f in seen]

    def check(self):
        """what is wrong with the image's list, one line each"""
        bad, place = [], {f: i for i, f in enumerate(self.image)}
        need = self.files("dec_host")
        bad += [f"dec_host needs {f.name}, which fpga/u200/build.sh does not list" for f in need
                if f not in place and not self.shell.issuperset(declared(self.text[f]))]
        for f in self.image:
            for n in sorted(used(self.text[f])[0] & set(self.home)):
                if place.get(self.home[n], -1) > place[f]:
                    bad.append(f"{self.home[n].name} is listed behind {f.name}, which uses it")
        for f in self.order:
            try:
                self.files(f.stem)
            except BadList as e:
                if str(e) not in bad:
                    bad.append(str(e))
        return bad

def main(a):
    if not a or a[0] in ("-h", "--help"):
        sys.exit(__doc__)
    try:
        t = Tree()
        if a == ["--check"]:
            bad = t.check()
            if bad:
                raise BadList("\n%Error: tools/rtl_files.py: ".join(bad))
            print(f"OK: {{source_list: {len(t.image)} files of the image, {len(t.order) - len(t.image)} others}}")
            return
        out = t.image if a == ["--image"] else t.files(*a)
    except BadList as e:
        sys.exit(f"%Error: tools/rtl_files.py: {e}")
    print("\n".join(str(f.relative_to(ROOT)) for f in out))

if __name__ == "__main__":
    main(sys.argv[1:])
