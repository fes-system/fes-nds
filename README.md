# fes-nds

A native Nintendo DS core in development for [FES](https://github.com/fes-system/fes).
The first target is the original DS on DE25-Nano.

The Verilator runner executes both guest programs on FES ARM processor RTL.
It boots a plain dual-program `.nds` image and models the machine in a single
clock domain. The host supplies backing storage, keys, pen and clock settings,
and collects the two panel streams and stereo samples. Simulation is much
slower than real time. A sealed development package has run original
homebrew on DE25. There is no qualified game list yet.

| [Beacon](cores/fes-nds/diagnostic/touch.md) | [Cube](cores/fes-nds/diagnostic/cube.md) | Input panels | [Ribbons](cores/fes-nds/diagnostic/ribbons9.S) |
| --- | --- | --- | --- |
| ![Beacon game after scoring one point](.github/beacon.png) | ![Solid cube rendered by the geometry engine](.github/cube.png) | ![ARM9 and ARM7 panel labels, A and pen down](.github/panels.png) | ![Two scanline DMA curves](.github/ribbons.png) |

These are unscaled captures from original test programs. [Probe](cores/fes-nds/diagnostic/probe.md)
tests both IRQ stacks, sleep, timers, TCM, card transfers, DMA and IPC.
[Capacity](cores/fes-nds/diagnostic/capacity9.S) compares the declared
card size with four boot records and two replies from the cartridge.
It also checks aligned and unaligned reads at the trimmed end of the image.
The upper and lower panels encode the size in different colors.
[The EEPROM test](cores/fes-nds/diagnostic/save.md) boots twice to check that
a save made through ARM7 serial I/O survives a process restart.
[Loopback](cores/fes-nds/diagnostic/loopback9.S) checks stereo capture
in RAM while the speaker output stays muted.
The [flash guest](cores/fes-nds/diagnostic/save.md#flash-detection-and-recovery)
identifies a flash chip, programs its final page and leaves damaged data
untouched. The [clock program](cores/fes-nds/diagnostic/clock9.S) sets and rolls back a leap
date and tests the ARM7 interrupt line.
The [Overload test](cores/fes-nds/diagnostic/overload9.S) submits more
triangles than the prototype can hold and measures missed scanlines.
[Parquet](cores/fes-nds/diagnostic/parquet9.S) fills one list with triangles
and one with quad strips. Both LCDs show the result. The
[checker](cores/fes-nds/sim/parquet.py) also accepts unscaled FV56 captures.
The [geometry DMA guest](cores/fes-nds/diagnostic/gxdma9.S) measures a
112-word burst while the FIFO cannot drain. It checks the two-word tail
and completion interrupt after VBlank.
The [depth test](cores/fes-nds/diagnostic/wdepth.md) uses ARM9 display
capture to compare Z and W buffering in both draw orders.
[Kites](cores/fes-nds/README.md#kites) compares unfiltered, antialiased and
outlined faces, then magnifies the second kite on the lower display.
[Ribbons](cores/fes-nds/diagnostic/ribbons9.S) drives two scrolling
backgrounds with different DMA operations on every visible scanline.
[Regatta](cores/fes-nds/README.md#regatta) sets different sprite budgets
on the two LCDs. Hold **A** to reverse the wind and watch which boats
still have pennants.
[Sync](cores/fes-nds/diagnostic/sync9.S) shortens and lengthens
consecutive frames. It verifies skipped and repeated scanline interrupts
on both processors.
[The lid test](cores/fes-nds/README.md#lid-and-system-sleep) sleeps
mid-scan, saves a checkpoint and checks wake-up after a restart.

The [DE25 session simulation](boards/de25nano/nds/README.md) runs the same
machine through an Avalon host port, external memory bridge and the shared
FES video, audio and memory window RTL. It uploads five original images,
grants and releases capture memory, and recovers from a bridge reset.
It checks both Cube screens against the direct run and verifies Beacon's
stereo response to a touch. No physical board is required to run the tests.

The [DE25 board diagnostic](boards/de25nano/nds/README.md#board-diagnostic)
stages the HPS-first project with Bank B memory, a scanout endpoint and
stereo audio. The standalone tests use a simulated memory controller
and a synthetic Platform Designer graph. The [native recipe](fes/core.toml)
builds a DE25 Linux computer from the assembled sources. An initial
[hardware run](boards/de25nano/nds/README.md#first-hardware-run) verified
buttons, pen input, raw frames and a save across two launches. The
distribution build still needs its own qualification.

## Run locally

Install the tools on Debian 13. Point `FES_ROOT` at a FES checkout containing
the [shared processor](https://github.com/fes-system/fes/tree/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/misteross/cores/fes-common/rtl/arm).
For a standalone build, the following commands fetch the revision used by CI
from the repository root.

```sh
apt-get install git make g++ python3 verilator libsdl2-dev binutils-arm-none-eabi yosys tcl
export FES_ROOT="$PWD/build/fes"
mkdir -p build
printf 'owner: fes-nds local build\npurpose: shared CPU dependency\nwhen: after simulation\n' > build/OWNER
git init "$FES_ROOT"
git -C "$FES_ROOT" sparse-checkout set sources/misteross/cores/fes-common sources/misteross/boards/de25nano sources/libmister-runtime/src/native sources/libmister-runtime/tools
git -C "$FES_ROOT" fetch --filter=blob:none --depth=1 https://github.com/fes-system/fes 7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f
git -C "$FES_ROOT" checkout --detach FETCH_HEAD
cd cores/fes-nds
make machine
build/machine/Vnds_machine build/touch.nds --play
```

With a family checkout at `FES/out/dev/fes-nds`, the Makefile finds FES
automatically. Use `build/cube.nds` for the geometry demo. Input is sampled
once per guest frame. SDL events are processed throughout simulation, so
a short tap registers for one frame. Pause, step and quit take effect at
frame boundaries. On a busy host a single frame can take several seconds.

| DS control | Host |
| --- | --- |
| D-pad | Arrow keys |
| A / B / X / Y | Z / X / A / S |
| L / R | Q / W |
| Select / Start | Backspace / Return |
| Pen | Left mouse button on the lower panel |
| Simulated microphone blow | Hold M |
| Close lid / quit | Hold L / press Escape |
| Pause or resume / advance one frame | Space / period |

## Headless checks

The [family workflow](https://github.com/fes-system/fes/blob/main/docs/native-core-repos.md)
assembles this repository at the FES revision pinned in `fes/core.toml`.
In the assembled tree, run these checks from `sources/misteross`.

```sh
python3 -m unittest -v tests.test_nds_identity
make sim-fes-nds sim-fes-nds-native
```

The second target runs the [native driver simulation](boards/de25nano/nds/README.md#native-driver-simulation)
in a temporary directory. Both simulation targets run again in nightly CI
once the family is pinned.

For standalone checks, run these in `cores/fes-nds`. The tests use no vendor files.

```sh
make test diagnostic synth board-guest
build/machine/Vnds_machine build/cube.nds --frames 3 --capture build/sample.ppm
```

- `test` lints the complete machine and checks the loader, peripherals, memory arbitration, audio, video, backup devices and offline Wi-Fi registers.
- `diagnostic` builds sixteen images, inspects all the headers and runs fifteen tests on the guest processors. It writes the three raw 256 × 384 PPM captures under `build/`.
- `synth` runs generic Yosys hierarchy, memory and structural checks. This check gives no board fit or timing evidence.
- `board-guest` boots Beacon through the board transport, loader and display path.

### Optional BIOS checks

[Services](cores/fes-nds/diagnostic/services9.S) exercises the installed
[BIOS interrupt handlers](https://mgba-emu.github.io/gbatek/#ds-interrupts)
on both CPUs. Unlike Probe, it leaves the interrupt vectors alone. It uses
the normal callbacks at ARM9 DTCM + 0x3FFC and ARM7 address 0x0380FFFC.
Each CPU calls division from ARM state and square root from Thumb state,
waits for one VBlank interrupt in each state and verifies the callback
counts and stack pointer after returning.

From `cores/fes-nds`, point the optional check at a private directory with
your `bios7.bin`, `bios9.bin` and `firmware.bin` as described under
`--system` below.

```sh
NDS_SYSTEM_DIR="/path/to/system files" make check-system
```

The check boots `build/services.nds` twice, once with memory stalls.
Both screens must be solid green on frame 3. This test exercises BIOS
calls after direct entry. The normal CI run needs no system files.

## Scripted controls

For repeatable headless input, supply `--frames N` and one or more
`--at FRAME,HEXKEYS[,X,Y]` arguments in increasing frame order. Frames
start at 1. Each argument replaces the entire state until the next change.
Decimal X and Y press the pen on the lower panel. Omitting them lifts it.
For example, the following run presses Beacon’s first target on frame 2,
releases it on frame 4 and holds B to reset the score on frame 7.

```sh
build/machine/Vnds_machine build/touch.nds --frames 8 --at 2,0,64,64 --at 4,0 --at 7,2
```

The hexadecimal mask uses bits 0 through 13 for A, B, Select, Start, Right,
Left, Up, Down, R, L, X, Y, lid closed and simulated blowing, respectively.
The diagnostic compares the raw result of a scripted pen press with the
guest game test.

## Continuing a run

Use a private checkpoint to try a different sequence of inputs without
waiting for the guest to boot again. From `cores/fes-nds` on Linux, run

```sh
build/machine/Vnds_machine build/touch.nds --frames 2 --at 2,0,64,64 --checkpoint build/tap.ndsstate
build/machine/Vnds_machine build/touch.nds --resume build/tap.ndsstate --frames 1 --capture build/next.ppm
```

The second command captures frame 3. Both `--frames` and `--at` count from
the start of the new invocation. Headless runs retain the last input
until the next change. The SDL window samples its own inputs. The guest
clock, RAM, processor state, synthetic microphone sequence, stalls and
backup chip contents survive the restart. A sleeping guest also retains
its last complete display and the partial scan in progress. Checkpoint
format `FES-NDS-4` includes both external GX lists, so a transfer can
resume between beats. Cartridge saves are unchanged.

**Load only checkpoints you made yourself.** They include private guest
data and use Verilator's internal representation. The runner compares the
executable (via `/proc/self/exe`), ROM, BIOS, firmware and save size before
restoring. Use the same binary, system files and chip size. The checksum
detects accidental corruption. It provides no authentication. To avoid
rolling back newer progress, an existing `--save` file must match the
checkpoint. Omit `--save` to try an earlier state with volatile backup.

## Private software tests

After `make machine`, run `build/inspect "/path/to/library"` for a read-only
check of the `.nds` files in one directory. The tool reads the first 512
bytes of each file and checks the same address, length, overlap and entry
rules as the loader. It reports aggregate counts without listing titles.
An accepted layout says nothing about the program's ability to run.

The runner takes a local image as its first argument. The default headless
run lasts two frames. Use `--frames N` to change it, `--stalls` for deterministic
memory waits and `--trace` to count I/O reads and writes by address. The
first trace line identifies the selected backup chip, its size in bytes
and whether writes go to a file or volatile memory. Verify this selection
before investigating a stalled boot. A blank EEPROM and a blank flash
chip can both return erased bytes while interpreting different address
widths and write commands.

The trace also reports ROM words, save bytes, nonzero audio samples and the
number of distinct colours on each raw panel for every frame. To distinguish
a long startup copy from a guest waiting for an interrupt, it counts accepted
main RAM writes and distinct 4 KiB pages written during that frame. A zero
exit status means the run ended without a detected CPU fault. A stalled or
blank program can still exit successfully.

Each `GX frame` trace line reports the largest active list during that
frame (`front max`), visible triangles discarded when the building list
was full (`rejected`) and scanlines that ran out of drawing time (`late`).
The counters start over each frame, even when the guest leaves the status
bits set. A frame spans the list swap at vertical blank, so its maximum
can include both lists. A zero count for both kinds of loss does not
guarantee accurate rendering.

- `--system DIR` reads a 16 KiB `bios7.bin`, 4 KiB `bios9.bin` and 256 KiB
  `firmware.bin` from that directory. The firmware supplies the user profile,
  touch calibration and SPI reads. Entry still uses the original direct-start
  stub. Firmware menu boot and protected card protocols are outside this path.
- `--save PATH` enables a raw backup file. An existing image selects the size.
  For a new file, set `--save-size` in bytes. Supported EEPROM sizes are
  512, 8192 and 65536 (default). Flash sizes are 262144, 524288 and 1048576.
  Choose the right chip for the program. There is no title database. A changed
  save is committed on a normal exit. The runner takes a short advisory
  lock on the parent directory while checking and replacing the file.
  If another run has saved different progress or deleted the original,
  the later commit fails. Use separate files to keep both runs.
  Without `--save`, writes are volatile.
- Use private paths for all software, system files, saves, captures and logs.
  Keep them out of source control.

See the [machine design and limits](cores/fes-nds/README.md) for what is
implemented and what still needs hardware comparison.

Licensed under [GPL-3.0-or-later](LICENSE).
