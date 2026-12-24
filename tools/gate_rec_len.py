#!/usr/bin/env python3
"""gate_rec_len.py <cocotb log>: the clock cycles a passing one-test simulation ran, from the SIM TIME of its summary line
(dec_host's clock is 10 ns; the VCD holds one more rising edge than whole periods). bin/gate_record.sh compares the
recording's length with it. Prints nothing when the log has no single PASS line."""
import re
import sys

m = re.findall(r"\*\* test_\S+\s+PASS\s+([0-9.]+)\s", open(sys.argv[1], errors="replace").read())
if len(m) == 1:
    print(int(float(m[0])) // 10 + 1)
