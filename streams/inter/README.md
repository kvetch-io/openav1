# The inter-frame test streams

All pictures are generated. None comes from a camera or a film.

- `inter_*` and `inter2*`: smooth coloured noise (`streams/synth/natural_8bit.y4m`, which is not a photograph despite its
  name), moved by `tools/gen_y4m_motion.py` or `gen_y4m_warp.py`; and textured diamonds (`tools/gen_y4m_diamonds.py`).
- `inter_spin_8bit`, `inter_spin_10bit`: the same noise turning by 1.3 to 4.2 degrees a frame. `tools/gen_spin_streams.sh <dir>` makes
  both and compares each with the file here (seeds 2 and 3, spins 2.2 and 3, aomenc of libaom 3.3.0). Some warped 64x64s fit the filter's
  patch, others are cut to 32x32 (`rtl/warp_strip.sv`, K60-275); the nightly's `TS_NEED_WARP` asks for a minimum of each.
- `inter_gm_8bit`, `inter_gm_10bit`: a drawn scene with edges (`tools/gen_y4m_scene.py`), turning. Global motion in all five inter frames, 122 and
  123 blocks, none of them a local warp. In the `inter_spin` pair every warped block is local: libaom finds global motion by corners, and noise has
  none. The same script makes them; `TS_NEED_WARP` asks for the global set-ups too (`rtl/warp_setup.sv`, K60-290).
- `mf_*`, `seg_*`, `te4_*`, `inter_walls_10bit`: leaves against a sky (`tools/gen_y4m_foliage.py`). `tools/gen_foliage_streams.sh <dir>` makes all
  ten and compares each with the file here. It needs aomenc of libaom 3.3.0; another version writes other bytes.

**`mf_tall` and `mf_tall128` have header fields set afterwards: they are not an encoder's output.** For these pictures the
encoder turned the deblocking filter off in most frames. `tools/set_filter_hdr.py` wrote other levels into the frame
headers. The tile data is as encoded. The model and dav1d agree on every shown picture of both
(`tools/xcheck_inter.py`).

`inter_walls_10bit` gives block state to the filters' unit tests (`tools/gen_filter_vectors.py`); no suite decodes it whole.

## What each of the other nine is for

Each deliberate fault below was put into the decoder, and the clip failed with it (2026-12-26). The unchanged decoder passes
all nine.

| Clip | Picture | Fault put in | How the clip fails |
|---|---|---|---|
| `mf_tall` | 128x704, two tile columns | the motion field's loader does not wait: it fills a band the engines still need | frame 2 stands still; frame 3 stops on an assertion; frame 6: 92,110 samples differ |
| | | engines do not wait for the band (slow loads) | assertion, frames 2 to 4 |
| `mf_tall1c` | 128x704, one column | engines do not wait for the band (slow loads) | assertion, frames 2 to 4 |
| `mf_tall128` | 256x768, 128-pixel superblocks | the same loader fault | frames 1 to 3: stands still in frame 2 |
| | | the per-4x4 store keeps 64 rows instead of 128 | assertion |
| `mf_small` | 192x128 | the motion field reads as empty | frame 3: 12,965 samples |
| `seg_tall` | 128x704 | the segment map's loader does not wait | frame 4: 65,955 samples; frames 2 and 3 pass |
| | | wrong minimum when the segment id is predicted | frame 2 |
| `seg_tall_nomf` | 128x704, no motion field | engines do not wait for the band (slow loads) | assertion, frames 2 and 3 |
| | | wrong minimum when the segment id is predicted | frame 2 |
| `seg_tall128` | 256x768, 128-pixel superblocks | the segment map's loader does not wait | frame 3: 153,945 samples |
| `te4_tall` | 256x768, four columns | BUG-35 put back | frame 3: 13 samples of U; frame 5: 4 samples; frame 4 passes |
| | | BUG-78 put back | frame 7, the only one of frames 2 to 7 that shows it |
| | | the CDFs are saved from the wrong engine | frame 0: 309 of 1,501 rows |
| | | the per-4x4 store keeps 64 rows instead of 128 | assertion, frames 1 to 3 |
| `te4_flat` | 256x256, four columns | CDEF filters a 64x64 unit that has no index, in the 8 pixels after an engine border | frame 1: 344 samples (`te4_tall` passes with it) |
| | | in those 8 pixels CDEF reads the skip flags and the index of the block to the left | frame 1: 551 samples; frame 3: 923 |

## The clips of 2026-12-26 against the ones before

Eight clips replaced older ones of the same names. Counts are from the streams themselves (`tools/stream_features.py`).
The first two columns are sums over the eight old clips and over the nine new ones. The last names the clip with the most
among those that run through the whole decoder.

| Counted | Old | New | Most in |
|---|---|---|---|
| CDEF units of 64x64, skipped | 478 | 105 | `inter_obmc` 59 |
| Blocks of 64x64 | 225 | 33 | `inter_obmc` 116 |
| Blocks of 32x32 | 1,473 | 752 | `mf_tall1c` 181 |
| Chroma transforms 8x8 | 1,799 | 258 | `te4_flat` 80 |
| Chroma transforms 4x8 and 8x4 | 1,599 | 218 | `inter_obmc` 50 (4x8), `mf_tall128` 47 (8x4) |
| Chroma transforms 16x16 | 107 | 83 | `inter_obmc` 71 |
| Smooth chroma modes, all three | 2,751 | 892 | `te4_tall` 134 (SMOOTH) |
| Filter intra blocks | 9,074 | 4,059 | `mf_tall128` 925 |
| Local warp blocks | 11,338 | 5,325 | `te4_tall` 1,547 |
| Wiener units, luma | 99 | 27 | `mf_tall128` 18 |
| Transform types 4 to 8 | 13,938 | 6,754 | `mf_tall128` 2,805 |

The new pictures have fewer smooth areas, so there are fewer large blocks, chroma transforms above 4x4 and smooth chroma
modes. No tool is missing from the nightly for it. One value is: a V deblocking level of 5, which only the old `mf_small`
had. The new `mf_small` does not deblock V.
