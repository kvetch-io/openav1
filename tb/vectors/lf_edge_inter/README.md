Edge-decision vectors for `rtl/lf_edge.sv` from six inter frames (`tb/lf_edge_vec.py`), replayed by the `lf_edge_inter`
suite. `tools/gen_filter_vectors.py tb/vectors` writes them, the same bytes every run, from our own streams in
`streams/inter`. They replaced six frames of Argon streams on 2026-12-26.

One frame (`inter_walls_10bit` frame 4) has its stream's own deblocking parameters. In the other five the parameters,
the segment ids and the per-block deltas are drawn from a fixed seed. The expected results are `lf_model`'s; for the drawn
frames no other decoder has checked them.

Deliberate faults that fail here: edges inside a skipped inter block filtered; the per-plane deltas not used; the mode
delta given to intra blocks (the old frames passed with this one); one mode delta for both modes; one segment feature for
all; the deltas not scaled by the level.
