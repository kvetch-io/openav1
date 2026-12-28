#!/usr/bin/env bash
# ref_cache_faults.sh <outdir>: ref_cache.sv with one mistake planted in each copy, <outdir>/<name>.sv (K60-281). The benches must fail on every
# one: tb/runner.py takes a copy with TS_NETLIST=ref_cache=<file> (the unit bench, or dec_host with REF_CACHE).
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)/rtl/ref_cache.sv; o=$1; mkdir -p "$o"
f() {  # name, sed script
  sed "$2" "$src" > "$o/$1.sv"
  [ "$(diff "$src" "$o/$1.sv" | grep -c '^>')" = 1 ] || { echo "ref_cache_faults.sh: $1 does not change one line of $src" >&2; exit 1; }
}
f noclear  "s/if (rst || clear || bad || sick) val/if (rst || bad || sick) val/"                      # lines live through a frame start
f noreset  "s/if (rst || clear || bad || sick) val/if (clear || bad || sick) val/"                     # and through a soft reset
f neither  "s/if (rst || clear || bad || sick) val/if (bad || sick) val/"                               # through both: a host that resets before every frame hides either of the two
f oneway   "s/if (rst || clear || bad || sick) val <= '0;/if (rst || bad || sick) val <= '0; else if (clear) for (int s = 0; s < (1 << SB); s++) val[s] <= val[s] \& (WAYS'(1) << (WAYS - 1));/"   # a frame start misses the last way
f oneway0  "s/if (rst || clear || bad || sick) val <= '0;/if (rst || bad || sick) val <= '0; else if (clear) for (int s = 0; s < (1 << SB); s++) val[s] <= val[s] \& WAYS'(1);/"   # a frame start misses the first way, the one a small picture fills
f early    "s/^        if (pop) begin if (hd.hit) d_q <= dmem\[hd.a\]; else dmem\[hd.a\] <= m_rdata; end/        if (pop \&\& hd.hit) d_q <= dmem[hd.a]; begin fill_v <= pop \&\& !hd.hit; fill_a <= hd.a; if (fill_v) dmem[fill_a] <= p_q; end/"   # a line can be read before its beat is in
sed -i "s/^    logic         d_hit;/    logic         d_hit, fill_v; logic [SB+WB-1:0] fill_a;/" "$o/early.sv"
f keepbad  "s/if (rst || clear || bad || sick) val/if (rst || clear) val/"   # a failed line stays
sed -i "s/sick ? 2'b10 : 2'b00/2'b00/" "$o/keepbad.sv"
f tagbit   "s/vv\[w\] \&\& t1\[w\*TW +: TW\] == l1\[LW-1:SB\]/vv[w] \&\& t1[w*TW +: TW-1] == l1[LW-2:SB]/"                    # the address's top bit is not compared
f foldlive "s/set_of(b_line, fold_q)/set_of(b_line, fold)/"                                               # the index changes while lines are valid: two lines of one tag in a set
f foldlow  "s/return l\[SB-1:0\] ^ (f ? SB'(l >> 5)/return (f ? '0 : l[SB-1:0]) ^ (f ? SB'(l >> 5)/"       # the fold in the place of the low bits: tag and set do not give the line back
f order    "s/assign m_rready = hd_v \&\& !hd.hit;/assign m_rready = 1'b1;/"                              # a beat taken before its turn
f nobyp    "s/assign t1 = .*/assign t1 = t_q;/"                                                            # tags written a clock or two ago are not seen
ls "$o"
