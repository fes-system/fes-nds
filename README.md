# fes-nds

A native Nintendo DS core in development for [FES](https://github.com/fes-system/fes).
The first target is the original DS on DE25-Nano.

Two original programs already talk through the RTL in host simulation. ARM9
requests an input sample. ARM7 enters Thumb, reads the buttons and pen state,
and replies. ARM9 draws both panels through the DS tile and palette registers.
The bars, left to right, show A, X and pen-down. This capture has A and the pen
pressed.

![Raw simulated DS panels with the first and third bars lit](.github/panels.png)

Verilator runs the DS peripherals and Unicorn executes the instructions.
The simulation starts at each program's entry point. There is no CPU RTL,
cartridge boot, game support or board package yet.

## Run locally

On Debian 13 the complete tool set is available as packages.

```sh
apt-get install make g++ verilator pkg-config libunicorn-dev binutils-arm-none-eabi yosys
make -C cores/fes-nds test diagnostic synth
```

| Target | What it checks |
| --- | --- |
| `test` | Verilator lint, concurrent FIFO traffic, interrupts, LCD timing, scrolling, tile flips, palette banks and display swapping. Only Make, Verilator and a C++17 compiler are needed. |
| `diagnostic` | Assembles both programs and checks every pixel on both panels for all eight A, X and pen combinations. Writes the unscaled sample above to `cores/fes-nds/build/panels.ppm`. |
| `synth` | Yosys checks hierarchy, logic and the six generic memories before technology mapping. |

See the [machine design and limits](cores/fes-nds/README.md) for the register
coverage, timing assumptions, shared processor plan and DE25 memory budget.
All guest programs and artwork are original. No game, BIOS or firmware images
are included.

Licensed under [GPL-3.0-or-later](LICENSE).
