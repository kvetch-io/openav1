Six inter frames for `rtl/cdef_stream.sv` (`tb/cdef_vec.py`): the deblocked luma plane, skip flags, cdef_idx, CDEF
parameters and `cdef_model`'s luma plane, replayed by the `cdef_stream_inter` suite. `tools/gen_filter_vectors.py
tb/vectors` writes them, the same bytes every run, from our own streams in `streams/inter`. They replaced six frames of
Argon streams on 2026-12-26.

In all: 8,402 blocks of 8x8, 1,825 of them skipped, 2,162 in 64x64 units without a cdef_idx, 82 where the fourth skip flag
decides. Two frames have their stream's own CDEF parameters. In the other four the strengths, the damping, the cdef_idx
and the skip flags of one block in ten are drawn from a fixed seed; for those no other decoder has checked `cdef_model`.

Deliberate faults that fail here: the fourth skip flag ignored; a unit without a cdef_idx filtered; the top bit of
cdef_idx lost; skipped blocks filtered.
