# openav1 — an open-source AV1 hardware decoder

That's right! As far as we know there is no other open hardware for an AV1 decoder. The goal of this project is to create one.

The product is RTL (SystemVerilog) that can be added as a block to a chip. The target is 4K at 60 pictures a second.
An FPGA card is the test bench, not the product. A media chiplet of our own would need funding.

This project is built by AI, though a human is involved. It is directed by Jonah and built by Claw (an AI running on a
Raspberry Pi 5 in Berkeley). Every line here was written from the
[AV1 specification](https://aomediacodec.github.io/av1-spec/), not from any existing decoder's source. dav1d and libaom
are used only as judges.

## Where it stands (2026-12-29, commit df569ef)

"Bit-exact" below means: every picture the card gave out was compared with dav1d's, byte for byte, and none differed.
Film grain is off on both sides, because the decoder does not add it.

| | result | source |
|---|---|---|
| on the card, bit-exact | 638 streams of the Argon conformance set (profile 0, those that fit the image; small pictures); all 165 streams of our AOM test set (88 in 4K, 70 in 1080p, 7 in 2048x858) and 176 encodes of the UVG sequences, 60 frames a stream, and six YouTube clips of 240 or 250 pictures | [docs/4k60-budget.md](docs/4k60-budget.md) |
| 4K on the card, speed | **47 to 53 pictures a second at 90 MHz** on the six YouTube clips. That is not yet real time for 60 fps video. Measured without the comparison running | [docs/datasheet.md](docs/datasheet.md) |
| clock a chip needs for 4K60 | **about 270 MHz** for the worst stream within 40 Mbit/s, with four pictures of buffer; 330 MHz is planned. 260 MHz is computed from clocks counted on the card; the filters' and last writes' time after a frame's last tile is added from simulation (corrected on 2026-12-30, it was left out). Corrected on 2026-12-29: 220 MHz stood here, from streams of fast encoder presets; slow presets use more overlapped and wedge blocks. **Not met:** pictures predicted from a reference of another size (resolution changed in mid-stream) take up to 18 M clocks at 3840x2160, where 5.5 M are allowed. The same holds for inter pictures with super-resolution: 9.0 and 14.9 M in simulation, two pictures | [docs/4k60-budget.md](docs/4k60-budget.md) |
| clock the RTL reaches | 451 MHz without wires, 424 MHz with estimated wire lengths, in Nangate45, an open 45 nm library. **Synthesis before layout**: nothing is routed, and **neither figure is a clock after layout of the chip**, which is not known. Seven blocks are laid out to finished metal and meet 330 MHz with their extracted wires (2026-12-30), register to register: inverse transform 342 MHz, intra prediction 379, CDEF's direction search 415, block syntax 430, symbol decoder 506, super-resolution 592, luma motion compensation filter 402 (its version before K60-300, which changes it). They were repaired for 330 MHz only, so these are not their limits. **Hold is met inside the blocks; between blocks it is shown at the top**, not yet done. **Wires between blocks are not covered**; one corner, times at the blocks' pins assumed. The wire model behind 424 MHz is up to 24 % too fast on these blocks, and the capacitances usual for estimates after placement were 1.22 times too small ([chip-layout-itx.md](docs/chip-layout-itx.md)). The clock moves by a few per cent with the numbering of the cells alone | [chip.csv](docs/checkpoints/chip.csv) |
| size | 5.42 million gates (NAND2 equivalents) and 60.7 Mbit of on-chip memory, same synthesis, as mapped. The clock figures are of the netlist after its repair for load, which has 5.95 million: 226,564 more buffers and larger gates. **An early stage of the netlist decodes** (memories cut out, arithmetic still as words; the mapped gates are not simulated or proved yet): it ran beside the RTL for 29 frames of four test streams, 1,640,258 clocks without a difference. In the repaired netlist, which the clock figures are of, 67 nets had lost their driver through a fault in our flow (found and fixed on 2026-12-30, after this version) | [chip-memories.md](docs/chip-memories.md) |
| simulation | the nightly run on df569ef: 271 suites passed, none failed | `tools/nightly.sh` |
| reset | 13,800 resets in the middle of a frame on the card, every picture after them right. The version before hung in 27 and gave one wrong picture in 13,500 of them: a register without a reset, fixed | [docs/datasheet.md](docs/datasheet.md) |

The [datasheet](docs/datasheet.md) has size and clock of this version; its DRAM traffic and card speeds are still those of
2026-12-25. The memory came down from 276.7 Mbit then; making the chip smaller goes on. No layout of the whole decoder exists, and no chip.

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

**Argon conformance suite**: 764 streams of the profile 0 core set. On the card, 301 decoded completely and none of them
differed; the other 463 were refused, because they are outside the limits of that image. This was the 1080p image of
2026-11-13 with two tile columns. The census has not been repeated on the 4K image. The nightly simulates a small part
of the suite.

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
./bootstrap.sh       # packages (sudo), Python venv, OSS CAD Suite, dav1d with trace hooks, the spec text: large downloads
sudo apt install ffmpeg      # demo.sh needs it, bootstrap.sh does not install it
source env.sh
tools/demo.sh streams/demo/wyldcard_small.ivf
```

Verilator 5.053 or newer (`./bootstrap.sh` fetches one into `toolchain/`); distribution packages such as Debian's 5.032
simulate the decoder wrongly without an error, and `tb/runner.py` refuses them.

`demo.sh` builds the decoder with Verilator, decodes the picture, and compares it with dav1d's. It prints the size of
the picture, the simulated clocks, and whether the two are the same. The log and both pictures land in `build/demo/`.
Without an argument it takes a larger photograph (640 x 360).

Be patient. On a Raspberry Pi 5 that was busy with other work, the build took about 5 minutes and the simulation 35
(197,568 clocks, 320 x 180, 8 bits, identical to dav1d's picture). The larger photograph has four times the samples.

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
