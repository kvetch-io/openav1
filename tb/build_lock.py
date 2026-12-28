"""One build folder, one user (WF-109): tb/runner.py holds a lock on build/<x> for the build and the run, and a second run that wants the
same folder stops at once and names it and the process that has it. Two runs of one suite in one worktree wrote one folder on
2026-12-28: the linker of the first met an archive the second was writing.

flock on build/.locks/<x>, outside the folder, so that whoever removes the folder does not take the lock with it. The kernel drops it when the
last process that has it open ends: nothing is left behind by a killed job. The simulation has it too, so it stays while an orphan runs."""
import fcntl
import os
import subprocess
import sys
from pathlib import Path


def holders(path):
    """the processes that have the lock file open, but for this one"""
    out = []
    for p in Path("/proc").glob("[0-9]*"):
        try:
            if int(p.name) != os.getpid() and any(os.path.realpath(f) == str(path) for f in (p / "fd").iterdir()):
                out.append((int(p.name), (p / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace").strip()[:120]))
        except OSError:
            continue
    return sorted(out)


class BuildLock:
    def __init__(self, build_dir):
        self.dir = Path(build_dir)
        self.path = (self.dir.parent / ".locks" / self.dir.name).resolve()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.fd = None

    def _take(self, how, path=None):
        fd = os.open(path or self.path, os.O_RDWR | os.O_CREAT, 0o666)
        try:
            fcntl.flock(fd, how)
            return fd
        except BlockingIOError:
            os.close(fd)

    def stop(self, why="is in use"):
        who = "; ".join(f"pid {p} ({c})" for p, c in holders(self.path)) or "a process that is not to be seen from here"
        sys.exit(f"%Error: tb/runner.py: the build folder {self.dir} {why}: {who}. Wait for it, or give this run a TS_BUILD_TAG of its own.")

    def alone(self):
        """for a run in the folder itself, and for TS_BUILD_ONLY"""
        self.fd = self._take(fcntl.LOCK_EX | fcntl.LOCK_NB)
        if self.fd is None:
            self.stop()
        self._children()

    def shared(self, build, stale):
        """for runs with a folder of their own (TS_TEST_DIR: shards). They come one by one through the build, which the first may have to do; build:
        does it, stale(): there is something to build"""
        gate = self._take(fcntl.LOCK_EX, str(self.path) + ".build")            # waits: held only for a build by a run of this kind
        self.fd = self._take(fcntl.LOCK_EX | fcntl.LOCK_NB)
        if self.fd is None:
            self.fd = self._take(fcntl.LOCK_SH | fcntl.LOCK_NB)
            if self.fd is None:
                self.stop()
            if stale():
                self.stop("has to be built again and runs are using it")
        build()
        try:
            fcntl.flock(self.fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:                                                 # (going from one kind to the other lets go for an instant)
            self.stop()
        os.close(gate)
        self._children()

    def _children(self):
        """what the runner starts from here on keeps the lock open as well"""
        init, fd = subprocess.Popen.__init__, self.fd

        def with_lock(p, *a, **k):
            k["pass_fds"] = (*k.get("pass_fds", ()), fd)
            init(p, *a, **k)
        subprocess.Popen.__init__ = with_lock
