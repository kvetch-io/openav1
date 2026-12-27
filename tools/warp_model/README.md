K60-275: a clock model of warped prediction (request, line ring, both filter passes, both lanes) and the scripts around it.
Working tools, run from a scratch directory that holds `warpmodel`, the block lists and the parameters:

- `gm.py`: global motion parameters of each frame; `mkblk.py`: block lists from `tools/mc_census.py` and those parameters
- `warpmodel.cpp` (`g++ -O2 -std=c++17`): `warpmodel <list> lat= rate= ring= interleave= fetch=8|65|64 pair=1|2|3 hrows= dump=1`
- `val.py`, `all.py`: the model against a card run's counters, and the candidates over a whole clip
- `warp_split.py`: clocks per warped 8x8 by step, from a simulation's `pred_probe.txt` (PRED_PROBE=1)
- `fit.py`: does every warped 64x64 fit the 72 x 72 patch buffer; how often do two neighbours read the same rows
- `dramrun.py`: a dumped address trace through the DRAM model of commit 3bb8171 (`dram_model.py`)

The model has one fitted constant (`lat`). It leaves out the skew of local warps and any gap between the 8x8s of a shared patch.
