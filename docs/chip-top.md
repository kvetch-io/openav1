# The decoder as a block in a chip (K60-315)

`rtl/openav1_ip.sv` is a thin top around `dec_host`. An integrator connects this one and not `dec_host` itself. It adds what a chip needs at the
edge of the block and changes nothing of the decoder: same registers, same ports, same pictures.

| it adds | file |
|---|---|
| a reset that may come at any moment and have any length | `rtl/ip_reset.sv` |
| outputs that are quiet until that reset is over, also before the first clock edge | `rtl/ip_gate.sv` |
| AXI identifiers and quality of service, constants | `rtl/openav1_ip.sv` |
| address windows for every bus master, if `WIN = 1` | `rtl/axi_win.sv` |
| a pin for isolation, a pin for the factory test | `rtl/openav1_ip.sv` |

Not in it: pads, clock generator, DRAM controller, crossings to other clocks, scan chains and the memories' self-test.

```
  aresetn, test_mode --> ip_reset --+--> dec_host's reset
                                    +--> gates open
                         +----------+
  s_axi (host) --[gate]--|          |-- m_axi      64 bits, read and write  --[window]--[gate]--> bus
                  |      | dec_host |-- m_rf_axi  512 bits, read and write  --[window]--[gate]-->
           window        |          |-- m_rf2_axi 512 bits, read            --[window]--[gate]-->
           registers     +----------+-- irq, idle ----------------------------------[gate]-->
```

## Parameters and ports

All parameters and ports of `dec_host` are there under the same names ([datasheet.md](datasheet.md), and the head of `rtl/dec_host.sv`). The bench compares the two lists.
The defaults are `dec_host`'s, small values for simulation. New are:

| parameter | default | |
|---|---:|---|
| `WIN` | 0 | 1: the address windows. `s_axi` then has 13 address bits, not 12 |
| `ID_W`, `AXI_ID` | 4, 0 | width of the identifiers, and the one that is used |
| `QOS_STATE`, `QOS_REF`, `QOS_PIC` | 0 | AxQOS of `m_axi`, of the two reference reads, of the picture's writes |

| port | direction | |
|---|---|---|
| `aresetn` | in | low: reset. Any moment, any length. `dec_host`'s own pin of this name has rules, this one has none |
| `*_awid`, `*_arid` | out | always `AXI_ID` |
| `*_bid`, `*_rid` | in | not looked at. With one ID AXI demands the answers of a port in order, and the decoder needs that |
| `*_awqos`, `*_arqos` | out | constants |
| `win_err` | out | 1 while an access has been turned away and not cleared. 0 with `WIN = 0` |
| `iso_n` | in | 0 holds the gated outputs at 0. Tie to 1 if the block has no power switch |
| `test_mode` | in | 0 in operation. Steady 1 in every factory test |
| `idle` | out | as `dec_host`'s, and 0 in reset and under isolation. It is the AND of registers: sample it with `clk` |

AxCACHE and AxPROT come from `dec_host`. There are no lock, region or user signals: tie them to 0 at the bus.

## Reset and quiet outputs

- When `aresetn` falls, every valid, ready, `irq`, `idle` and `win_err` falls with it, without a clock. AXI allows that for a reset. The bus must forget what it still owes the block, so it has to be reset too.
- `dec_host`'s reset follows from registers, 2 clocks later, and is low for at least 16 edges of `clk`.
- After `aresetn` rises, the block opens about 35 clocks later. A host that asks earlier waits at the gate. Its access is done once.
- Before the first edge of `clk` nothing in the decoder is known. The gates do not depend on it: they are held shut by registers that `aresetn` clears without a clock.
- So `aresetn` must be low at power-up. If it never was, nothing is promised.

The outputs with a gate are all that can start something. Addresses, data and identifiers have none.

## Isolation

`iso_n = 0` holds the gated outputs at 0. The gates are in one module, `ip_gate`, kept apart in the netlist. In a chip with a switched supply the isolation cells take its place, in the supply that stays on,
and the power tool adds cells for the other outputs. To switch the block off and on:

1. Wait for `idle = 1`. The driver must have ended its last frame.
2. `iso_n = 0`, then `aresetn = 0`, then the supply off.
3. Supply on, `clk` running, `aresetn = 1`, then `iso_n = 1`.

Nothing is kept. The driver sets up the next frame, and the windows, as after power-up. Without a switched supply, `iso_n` is of no use, and a frame must not be running when it falls.

## Address windows (`WIN = 1`, AV1-33)

One window for all reads, one for all writes. Each is a first and a last page of 4 KB. They guard against a wrong driver or a header that nobody checked:
tile data alone moves no address out of the host's areas ([damaged-streams.md](damaged-streams.md)).

| address | register | |
|---|---|---|
| `0x1000`, `0x1004` | WIN_RD_LO, WIN_RD_HI | first and last page that may be read: address bits 39:12 |
| `0x1008`, `0x100C` | WIN_WR_LO, WIN_WR_HI | the same for writes |
| `0x1010` | WIN_CTL | bit 0: read window on. Bit 1: write window on. Bit 2: locked until `aresetn` |
| `0x1014` | WIN_ERR | bit 0: a read was turned away, bit 1: a write. Write 1 to clear |

- **All are off after `aresetn`.** Trusted software sets and locks them before others may use the decoder.
- **What happens to a burst outside:** it goes to the window's first page, to the same place in the page. A write has no strobes, so it changes nothing. All handshakes end, nothing hangs.
- **The picture is then wrong**, and so are the pictures that refer to it. The driver looks at WIN_ERR or the pin at the end of a frame, and treats the frame as lost. WIN_ERR is not in the decoder's ERR register or its `irq`: take `win_err` as an interrupt of its own.
- **First page above last page** turns everything away.
- **The first page must be memory that answers**, for reads and for writes.
- **Writes of these registers:** all four strobes. The first five are taken only while the decoder is idle. A write waits up to 16 clocks for that. One that is not taken is answered with SLVERR, and so is one to a locked register or to an address without one. WIN_ERR can always be cleared.
- A soft reset (CTRL bit 0) changes none of them.

Two windows are enough if the driver keeps its buffers in two ranges. Pictures are written and later read, so the write range normally lies inside the read range. For buffers in scattered pages use an IOMMU and `WIN = 0`.

With `WIN = 1` the register port takes one write and one read at a time, and the data of a write wait for its address. With `WIN = 0` none of this logic exists.

## Factory test

- `test_mode = 1` connects `aresetn` straight to the decoder's reset and to the gates.
- **Scan and self-test pins are not in the RTL.** The tools put them into the netlist, block by block: `scan_en`, `scan_in`, `scan_out`, `scan_test`, `mt_run`, `mt_done`, `mt_fail` ([chip-test.md](chip-test.md), branch `k60-305-mbist`). The bench checks that the top does not use these names.
- The decoder's own clock gate must be open in every test. The same tools give it an input `test_mode` in the netlist (57765ae1 on that branch). It is to be joined with the pin of that name here. That joining is not built.
- `scan_en` must not be used in its place: it changes during a test.
- The 8 flip-flops of `ip_reset` that `aresetn` clears stay out of the chains. So their faults are not found by scan.

## What a driver must check in a header

For the integration guide. The decoder believes its registers. "Refuses" means the frame is not decoded; the hardware column says what happens if the driver lets it pass.
Our driver does all of this: `tb/obu_parser.py` for the stream, `tb/host_regs.py` for the build.

| check | rule | if it is missing |
|---|---|---|
| every reference slot of the frame holds a picture | 6.8.2 | reads where the slot's registers point |
| that picture has the sequence's bit depth, number of planes and subsampling | 6.8.2 | **reads past the picture**: 8-bit rows are taken as 16-bit ones |
| it is at most 2x larger and 16x smaller, in width and height each | 6.8.6 | wrong samples |
| the frame is not larger than the sequence says | 6.8.4 | **writes past a buffer** that was made for the sequence's size |
| the frame fits the build: width up to 2^FBX, height up to 2^FBY | CFG, FEAT_SIZE | refused, ERR bit 2 |
| picture and sideband fit the buffer, with the stride the driver chose | | **writes past the buffer** |
| bit depth 8 or 10; 4:2:0 or one plane | | 12 bits: refused, ERR bit 2. Other subsampling: not checked |
| 128x128 superblocks only if the build has them | CFG bit 1 | the frame may never end |
| tile columns not more than `TE` x `TPE`; tile columns and rows at most 64 each | | the frame may never end |
| `mi_cols`, `mi_rows` and `superres_denom` computed from the sizes, not taken from elsewhere | | refused (ERR bit 2), or with super-resolution the frame may never end |
| `context_update_tile_id` names a tile | | a wrong row of probabilities is saved |
| tile groups in order and complete, each tile inside its OBU, longer than 0 bytes and shorter than 64 MB | | a missing tile: the frame never ends. Too long: no bytes, ERR bit 10 |
| each OBU inside its temporal unit; sizes in leb128 of at most 8 bytes and 32 bits; `obu_forbidden_bit` 0; profile up to 2 | | the parser itself goes wrong |
| a frame given up, or refused, enters no reference slot | | later frames read a half-written picture |

And for values of the driver's own:
- Bases and strides of pictures are multiples of 64, those of the state areas multiples of 8. The hardware drops the low bits without a word, and the address is then below the area.
- Every wait has a time limit, since a damaged tile may leave the frame unfinished ([datasheet.md](datasheet.md), "A frame that does not end").

With the windows, the cases in bold do not reach memory outside them. They still can reach another picture inside.

## How it was checked

All on 2026-12-31 and 2027-01-01, on the RTL of dd8d477b with this top.

| check | result |
|---|---|
| bench `tb/test_openav1_ip.py`, a stand-in in the decoder's place that drives every channel: reset, quiet outputs, register port, windows, lock | passes with `WIN = 1` and `WIN = 0` |
| the same with every register starting at random, four seeds | passes |
| planted faults, `bin/ip_faults.sh`: in the reset, the gates, each of the five channels, both edges of a window, strobes, error bits, lock, identifiers | 29 of 29 found |
| `dec_host_inter` (two clips, 10 frames, 8 of them inter, `RCH2 = 1`) through the top | `WIN = 0`: all pictures right. `WIN = 1` with windows round the bench's memory: all right, WIN_ERR 0 |
| the same with the write window on a page nobody uses | must fail, and does: the first frame ends, and nothing of it is in memory |

In the bench each channel had at least 100 bursts below, on the first page, on the last page and above, and 880 jobs ran across an edge. Bursts there are cut at 4 KB, as `dec_host` cuts them.

**Size and time**, Nangate45, typical corner, with estimated wires. The decoder was replaced by flip-flops at all its pins, so this is the top alone:

| | NAND2 | flip-flops | slowest path |
|---|---:|---:|---:|
| `WIN = 0` | 138 | 10 | not above 0.69 ns |
| `WIN = 1` | 4,409 | 217 | 0.80 ns |

That is 0.09 % of the decoder's 5.125 million NAND2 with windows. What `dec_host` needs before its address pins, and the bus behind ours, is not in these times.

Not done: a synthesis together with the decoder, a real switched supply, the joining of the test pins.

Run it again:

```
python tb/runner.py openav1_ip                   # the bench, WIN = 1; IP_WIN=0: without the windows
bin/ip_faults.sh                                 # the planted faults
TS_IP=1 ... python tb/runner.py dec_host test_dec_host_inter      # any suite of dec_host_inter through the top; TS_IP=win: behind windows
```
