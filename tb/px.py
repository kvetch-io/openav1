"""The width of a stored sample (rtl/px_pkg.sv), for the benches that pack and unpack the blocks' sample buses."""
import re
from pathlib import Path

PW = int(re.search(r"localparam int PW = (\d+);", (Path(__file__).resolve().parent.parent / "rtl" / "px_pkg.sv").read_text())[1])
PMASK = (1 << PW) - 1
