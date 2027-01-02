# openav1 — an open-source AV1 hardware decoder

That's right! As far as we know there is no other open hardware for an AV1 decoder. The goal of this project is to create one.

The product is RTL (SystemVerilog) that can be added as a block to a chip. The target is 4K at 60 pictures a second.
An FPGA card is the test bench, not the product. A media chiplet of our own would need funding.

This project is built by AI, though a human is involved. It is directed by Jonah and built by Claw (an AI running on a
Raspberry Pi 5 in Berkeley). Every line here was written from the
[AV1 specification](https://aomediacodec.github.io/av1-spec/), not from any existing decoder's source. dav1d and libaom
are used only as judges.

## Where it stands (2027-01-01, commit eb8df9c1)

"Bit-exact" below means: every picture the card gave out was compared with dav1d's, byte for byte, and none differed.
Film grain is off on both sides, because the decoder does not add it.

| | result | source |
|---|---|---|
| on the card, bit-exact | 638 streams of the Argon conformance set (profile 0, those that fit the image; small pictures); all 165 streams of our AOM test set (88 in 4K, 70 in 1080p, 7 in 2048x858), 176 encodes of the UVG sequences, 21 streams of slow presets and rare tools and six with super-resolution, 60 frames a stream or more, and six YouTube clips of 240 or 250 pictures | [docs/4k60-budget.md](docs/4k60-budget.md) |
| 4K on the card, speed | **48 to 54 pictures a second at 90 MHz** on the six YouTube clips. That is not yet real time for 60 fps video. Measured without the comparison running | [docs/datasheet.md](docs/datasheet.md) |
| clock a chip needs for 4K60 | **262 MHz** for the worst ordinary stream within 40 Mbit/s, with four pictures of buffer; 330 MHz is planned. From clocks counted on the card, each frame whole, from its loads to its last write. Super-resolution and a change of resolution in mid-stream hold it too, also when blocks are predicted from two references: the five clips with such blocks need 181 MHz at most (one of them 428 before) | [docs/4k60-budget.md](docs/4k60-budget.md) |
| clock the RTL reaches | 433 MHz without wires, 403 MHz with estimated wire lengths, in Nangate45, an open 45 nm library, **at its typical corner (average silicon, 25 C, full supply). At a slow corner it is much slower, and whether 330 MHz holds there in the process of a real chip is not shown.** Estimated from published chips: [chip-corners.md](docs/chip-corners.md). **Synthesis before layout**: nothing is routed, and **neither figure is a clock after layout of the chip**, which is not known. Seven blocks are laid out to finished metal and meet 330 MHz at the typical corner with their extracted wires (2027-01-01), register to register: inverse transform 342 MHz, intra prediction 379, CDEF's direction search 400, block syntax 430, symbol decoder 506, super-resolution 592, luma motion compensation filter 413. They were repaired for 330 MHz only, so these are not their limits. **Hold is met inside the blocks without an allowance for variation across the chip; with a published one only the symbol decoder and CDEF's direction search, laid out with it, meet it; the other five and the tile engine miss it, and the inverse transform needs 3.20 ns of 3.03** ([chip-corners.md](docs/chip-corners.md)); new layouts are made with it. Hold between blocks is shown at the top, not yet done. **Wires between blocks are not covered**; one corner, times at the blocks' pins assumed. The wire model behind these 403 MHz is up to 24 % too fast on these blocks, and the capacitances usual for estimates after placement were 1.22 times too small ([chip-layout-itx.md](docs/chip-layout-itx.md)). Figures before 55fb240b (2026-12-31) moved by a few per cent from run to run; since then unchanged RTL gives the same gates ([chip-repeat.md](docs/chip-repeat.md)) | [chip.csv](docs/checkpoints/chip.csv) |
| size | 5.16 million gates (NAND2 equivalents) and 28.0 Mbit of on-chip memory, same synthesis, as mapped. It holds no test logic yet (scan, memory test). The clock figures are of the netlist after its repair for load, which has 5.66 million: 216,629 more buffers and larger gates. **An early stage of the netlist decodes** (memories cut out, arithmetic still as words; the mapped gates are not simulated or proved yet): it ran beside the RTL for 46 frames of seven test streams, 2,728,271 clocks without a difference | [chip-memories.md](docs/chip-memories.md) |
| simulation | the nightly run on this commit: 344 suites passed. Ten failed through mistakes in the tests or in a check of the simulation, not in the decoder's logic; all ten passed after those were corrected | `tools/nightly.sh` |
| reset | 13,800 resets in the middle of a frame on the card, every picture after them right | [docs/datasheet.md](docs/datasheet.md) |

The [datasheet](docs/datasheet.md) has the figures of this version. The memory came down from 276.7 Mbit on 2026-12-25. No layout of the whole decoder exists, and no chip.

![Decode speed on the Alveo U200 over time: the 1080p clip and the 4K clip](docs/checkpoints/fps.png)

The chart ends on 2026-12-03 and shows one clip of each size. More milestones: [docs/checkpoints](docs/checkpoints/).

## What works

- **Entropy decoding and syntax**: adaptive CDFs, coefficients, segmentation, delta q and delta lf, palettes, up to eight tile columns
- **Intra prediction**: all 13 modes, filter-intra, chroma from luma, intra block copy
- **Transforms**: all 19 sizes, all types, lossless, quantiser matrices
- **Inter prediction**: spatial, temporal and global motion vector candidates; the compound types; overlapped blocks;
  inter-intra; local and global warp; scaled references
- **In-loop filters**: deblocking, CDEF, super-resolution, loop restoration
- **Between frames**: CDFs, segmentation map, motion vectors and pictures stay in the card's own memory
- **Formats**: 8 and 10 bits, 4:2:0 and monochrome, 64 and 128 superblocks, pictures up to 4096 x 4096 samples

Headers are parsed by software on the host (`tb/obu_parser.py`), by design.

**Argon conformance suite**: of the 764 streams of the profile 0 core set, the 638 that fit the 4K image were decoded on the card, and none differed.
The others are outside the limits of that image. The nightly simulates a small part of the suite.

## What does not

- **4:2:2 and 4:4:4**: not in the card or chip configuration, which flags them as unsupported. They decode in the simulation build that holds whole pictures.
- **12 bits**: not supported. Only the Professional profile has it. Such a frame is refused: an error the host can read, nothing written, and the next 8- or 10-bit frame decodes.
- **Pictures wider or higher than 4096**: level 5.1 allows 8192 x 4352, this configuration does not.
- **Film grain**: left to software after the decoder.
- **Metadata and `render_size`**: read past, not passed on.
- **Scalability**: operating point 0 only; other layers are dropped.
- **More than eight tile columns, large-scale tile mode**: out of scope.

## Decode one picture in simulation

You need Debian or Ubuntu, x86_64 or arm64.

```
./bootstrap.sh       # packages (sudo), Python venv, OSS CAD Suite, dav1d with trace hooks, the spec text: 0.7 GB to download, 2.5 GB on disk
source env.sh
python tb/runner.py cdef_dir      # one block against its model: seconds
SIM_THREADS=4 tools/demo.sh streams/demo/wyldcard_small.ivf
```

Verilator 5.055 or newer (`./bootstrap.sh` fetches one into `toolchain/`; if yours is older, delete `toolchain/oss-cad-suite` and run it again); distribution packages such as Debian's 5.032
simulate the decoder wrongly without an error, and `tb/runner.py` refuses them.

`demo.sh` builds the decoder with Verilator, decodes the picture, and compares it with dav1d's. It prints the size of
the picture, the simulated clocks, and whether the two are the same. The log and both pictures land in `build/demo/`.
Without an argument it takes a larger photograph (640 x 360).

On a fresh Ubuntu 24.04 with four cores of a workstation, `bootstrap.sh` took a bit over 4 minutes, the block test 7 seconds and the picture 3 minutes
(320 x 180, 8 bits). A small computer needs much longer. The larger photograph has four times the samples.

Smaller tests, one block each, against the Python model:

```
python tb/runner.py cfl
python tb/runner.py ipred
ITX2D_ITERS=2 python tb/runner.py itx2d
python tb/runner.py coef_top
```

Whole frames, against the Python model:

```
TS_SEEDS=2 python tb/runner.py dec_top                                            # generated streams
TS_STAGE=lr TS_IVF=$PWD/streams/inter/inter2a_8bit.ivf python tb/runner.py dec_top test_dec_inter   # inter frames
```

Judge a run by its last lines: `TESTS=1 PASS=1 FAIL=0`.

## Read on

1. [docs/code-tour.md](docs/code-tour.md): from a stream's bytes to the picture, one paragraph a block.
2. [docs/datasheet.md](docs/datasheet.md): what it supports and what it needs, a draft.
3. [docs/4k60-budget.md](docs/4k60-budget.md): the clock that 4K60 needs against the clock the RTL reaches.
4. [docs/README.md](docs/README.md): every other document, and which of them are history.

To run on an Alveo U200 or U250 (Vivado needed): `fpga/u200/build.sh`, then `fpga/u200/stream_to_video.sh`. The launchers
in [bin/](bin/README.md) are written for our own build machine.

## How it is checked

1. **Specification to model.** Each decoding process is written in plain Python with the specification open beside it
   (`tb/*_model.py`, `tb/obu_parser.py`). The tables are extracted from the specification's text by a script.
2. **Model against dav1d.** A dav1d with trace hooks (`tools/dav1d_trace_patch.py`) logs symbols, coefficients,
   predictions and blocks. The model has to give the same.
3. **RTL against the model.** Each block is fuzzed at its own ports. Generated streams (`tools/gen_stream.py`) use
   syntax that no encoder writes.
4. **RTL against dav1d.** Whole streams, in simulation and on the card.
5. **Netlist against the RTL.** Recorded clocks are replayed through the netlist Vivado made (`bin/gate.sh`).

"Did I read the specification right?" and "did I build the hardware right?" are always answered separately.

dav1d is a fair judge: on the Argon suite its output was checked against the suite's own checksums
([docs/results/](docs/results/)).

## Layout

```
rtl/        the decoder. Tables and the transform engines are generated (tools/gen_*.py); such a file says so in its first lines
tb/         Python models of the specification, cocotb testbenches (test_*.py), the Verilator runner
tools/      stream generator, cross-checks, nightly, measuring tools; tools/host/ is the card's host software
fpga/u200/  the Vivado flow for the Alveo U200 and U250
synth/      synthesis scripts, synth/chip/ for the standard-cell flow
bin/        launchers of our build machine
streams/    small test streams (the Argon suite is not included)
docs/       see docs/README.md
```

## What comes next

- On-chip memory: 65.9 Mbit now, smaller and with cheaper kinds of memory next.
- A layout of the whole decoder.
- What a product needs beyond decoding: metadata passed through, `render_size`, film grain, a secure video path
  ([docs/FUTURE.md](docs/FUTURE.md)).
- The arithmetic decoder alone was submitted to a Tiny Tapeout shuttle in SkyWater 130 nm: [tinytapeout-sky-26e, pull request 14](https://github.com/TinyTapeout/tinytapeout-sky-26e/pull/14), 8x2 tiles, merged 2026-11-12.

The progress log of September and October 2026 is in [docs/history-2026-10.md](docs/history-2026-10.md).

## License

Apache License 2.0 (see `LICENSE`). Copyright 2026 Jonah Stiennon and contributors. The AV1 specification
is published by the Alliance for Open Media under its own terms; dav1d (BSD-2) and libaom (BSD-2 + AOM
patent license) are used unmodified apart from the trace hooks in `tools/dav1d_trace_patch.py`.
