# fes-nds

A native Nintendo DS core in development for [FES](https://github.com/fes-system/fes).
The first target is the original DS on DE25-Nano.

The Verilator runner executes both guest programs on FES ARM processor RTL.
It boots a plain dual-program `.nds` image and models the machine in a single
clock domain. The host supplies backing storage, keys, pen and clock settings,
and collects the two panel streams and stereo samples. Simulation is much
slower than real time. There is no FPGA package or qualified game list yet.

| [Beacon](cores/fes-nds/diagnostic/touch.md) | [Cube](cores/fes-nds/diagnostic/cube.md) | Input panels |
| --- | --- | --- |
| ![Beacon game after scoring one point](.github/beacon.png) | ![Solid cube rendered by the geometry engine](.github/cube.png) | ![ARM9 and ARM7 panel labels, A and pen down](.github/panels.png) |

These are unscaled captures from original test programs. The [fourth program](cores/fes-nds/diagnostic/probe.md)
tests both IRQ stacks, sleep, timers, TCM, card transfers, DMA and IPC.

## Run locally

Install the tools on Debian 13. Point `FES_ROOT` at a FES checkout containing
the [shared processor](https://github.com/fes-system/fes/tree/1338a23e4b88e21b76cc8f1ad7959a2e0a6f0b08/sources/misteross/cores/fes-common/rtl/arm).
For a standalone build, the following commands fetch the revision used by CI
from the repository root.

```sh
apt-get install git make g++ python3 verilator libsdl2-dev binutils-arm-none-eabi yosys
export FES_ROOT="$PWD/build/fes"
mkdir -p build
printf 'owner: fes-nds local build\npurpose: shared CPU dependency\nwhen: after simulation\n' > build/OWNER
git init "$FES_ROOT"
git -C "$FES_ROOT" sparse-checkout set sources/misteross/cores/fes-common/rtl/arm
git -C "$FES_ROOT" fetch --filter=blob:none --depth=1 https://github.com/fes-system/fes 1338a23e4b88e21b76cc8f1ad7959a2e0a6f0b08
git -C "$FES_ROOT" checkout --detach FETCH_HEAD
cd cores/fes-nds
make machine
build/machine/Vnds_machine build/touch.nds --play
```

With a family checkout at `FES/out/dev/fes-nds`, the Makefile finds FES
automatically. Use `build/cube.nds` for the geometry demo. Hold keys or the
mouse through a simulated frame. A short tap can fall between input polls.

| DS control | Host |
| --- | --- |
| D-pad | Arrow keys |
| A / B / X / Y | Z / X / A / S |
| L / R | Q / W |
| Select / Start | Backspace / Return |
| Pen | Left mouse button on the lower panel |
| Close lid / quit | Hold L / press Escape |

## Headless checks

Run these in `cores/fes-nds`. The tests use no vendor files.

```sh
make test diagnostic synth
build/machine/Vnds_machine build/cube.nds --frames 3 --capture build/sample.ppm
```

- `test` lints the complete machine and checks the loader, peripherals, memory arbitration, audio, video, backup devices and offline Wi-Fi registers.
- `diagnostic` builds four images and checks guest results on both CPUs. It writes the three raw 256 × 384 PPM captures under `build/`.
- `synth` runs generic Yosys hierarchy, memory and structural checks. Technology mapping, placement, timing, sealing and board testing remain open.

## Private software tests

The runner takes a local image as its first argument. The default headless
run lasts two frames. Use `--frames N` to change it, `--stalls` for deterministic
memory waits and `--trace` to count I/O reads and writes by address. A zero
exit status means the run ended without a detected CPU fault. A stalled or
blank program can still exit successfully.

- `--system DIR` reads a 16 KiB `bios7.bin`, 4 KiB `bios9.bin` and 256 KiB
  `firmware.bin` from that directory. The firmware supplies the user profile,
  touch calibration and SPI reads. Entry still uses the original direct-start
  stub. Firmware menu boot and protected card protocols are outside this path.
- `--save PATH` enables a raw backup file. An existing image selects the size.
  For a new file, set `--save-size` in bytes. Supported EEPROM sizes are
  512, 8192 and 65536 (default). Flash sizes are 262144, 524288 and 1048576.
  Choose the right chip for the program. There is no title database. A changed
  save is committed on a normal exit. Without `--save`, writes are volatile.
- Use private paths for all software, system files, saves, captures and logs.
  Keep them out of source control.

See the [machine design and limits](cores/fes-nds/README.md) for what is
implemented and what still needs hardware comparison.

Licensed under [GPL-3.0-or-later](LICENSE).
