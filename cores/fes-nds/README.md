# Original DS machine

[nds_io](rtl/nds_io.sv) connects two independent CPU ports to a single clock.
Port 0 belongs to ARM9 and port 1 to ARM7. One `ce` advances the peripheral
bus by one cycle. The wrapper supplies an aligned byte address, write data
and four byte enables. A zero write mask requests a read. Each port samples
read data just before an edge with `ce && hit`. A held request repeats on
each enabled cycle. The synchronous reset takes priority even during a pause.

The register definitions and timing come from published hardware descriptions
in [GBATEK](https://mgba-emu.github.io/gbatek/#ds-technical-data). The models
below still need comparison with a physical DS.

## What runs

| Block | Implemented behaviour | Limits |
| --- | --- | --- |
| [IPC](rtl/nds_ipc.sv) | IPCSYNC nibbles and requests, two 16-word queues, disabled peeks, last-word reads, sender flush, sticky errors and FIFO interrupt edges | Data transfers use whole words. Both ports see pre-edge occupancy. A simultaneous sender flush clears the queue and read history. |
| [Interrupts and keys](rtl/nds_io.sv) | Per-CPU IME, IE and write-one-to-clear IF, display and IPC sources, KEYINPUT, ARM7 EXTKEYIN and lid-open IRQ | A new event wins over a simultaneous clear. Pen-down is the input from the future touch controller. No coordinates or keypad IRQ yet. |
| [LCD](rtl/nds_lcd.sv) | Shared VCOUNT, independent DISPSTAT compares and IRQ enables, 355 × 263 dots, six bus cycles per dot | Read-only VCOUNT. Compare interrupts sample at line boundaries. Mid-line compare writes change the live flag only. |
| [Video](rtl/nds_video.sv) | Both mode 0 BG0 text layers, 4 bits per pixel, 32 × 32 tiles, 16 palettes, transparent index zero, scroll, flips, LCD power and panel swap | Only VRAM A at A BG offset zero and C at B BG. CPU writes to palette and VRAM use halfwords or words. Readback of those memories, bus contention and other layers are absent. |

The FIFO event equations follow [DS IPC](https://mgba-emu.github.io/gbatek/#ds-inter-process-communication-ipc).
In particular, acknowledging a pending interrupt while its condition remains
true leaves it cleared. The [FIFO test](sim/fifo_random.h) compares both ports
to independent software queues for 10,000 seeded transaction pairs.

The [LCD timing](https://mgba-emu.github.io/gbatek/#ds-video-stuff) gives
2,130 bus cycles per line and 560,190 per frame. Visible pixels end after
1,536 cycles. HBlank status rises at 1,606 on ARM9 and 1,613 on ARM7.
VBlank status includes lines 192 through 261. Line 262 stays invisible with
the flag clear. The [video test](sim/test.cpp) checks these boundaries and
each visible pixel before and after a screen swap.

A map fetch, tile fetch and palette fetch share six cycles per pixel. The
two engines work in parallel. On a valid sample, `pixel_x` and `pixel_y`
identify the same point on both physical panels. The low five bits of each
15-bit colour are red. Memory contents at reset are unspecified. Software
must initialize the tiles, maps and palette entries it uses.

## Host diagnostic

[ARM9](diagnostic/arm9.S) runs at `0x02000000` and [ARM7](diagnostic/arm7.S)
at `0x03800000`. The [driver](sim/diagnostic.cpp) uses Unicorn's ARM946
and TI925T models. The TI925T executes the ARMv4T instructions used here.
Each has a private code page. The driver alternates bounded instruction
batches, advances the RTL on memory-mapped accesses and then clocks an
entire frame after setup. Instruction counts, execution timing and main RAM
arbitration cannot be inferred from this run. The separate bus bench drives
same-cycle accesses.

## Shared processors

The [native family rules](https://github.com/fes-system/fes/blob/main/docs/native-core-repos.md#parts-that-several-families-share)
place reusable processor RTL and standalone tests in FES under
`sources/misteross/cores/fes-common/{rtl,sim}/<part>`. Address decoding,
clock enables, arbitration and DS devices belong here.

Start with an ARM7TDMI there. The existing Dreamcast
[AICA sound CPU](https://github.com/fes-system/fes/blob/475c4437665a789146981b43d84df8cac152a2b9/sources/misteross/cores/fes-common/rtl/sh4/fes_aica_arm_boot.sv)
has useful banked-register and shift logic. Its external address is 24 bits,
its interrupt input is FIQ only and it deliberately faults on entry to Thumb.
The [AICA status register test](https://github.com/fes-system/fes/blob/475c4437665a789146981b43d84df8cac152a2b9/sources/misteross/boards/de25nano/dreamcast/sim/fes_aica_arm_spsr_tb.sv)
illustrates exception and stall cases worth testing independently.

The first substitution should run the same ARM7 program against RTL with the
ARM9 still modeled. Check full addresses, ARM to Thumb and back, byte lanes,
and identical replies under inserted waits. Add architectural exception,
banking and IRQ return tests in the shared part. ARM946E-S needs its own
ARMv5TE behaviour, separate fetch and data paths, CP15, caches and tightly
coupled memories. Both processors need independent instruction and cycle tests.

## DE25 feasibility

The first hard constraint is storage. The [DS memory inventory](https://mgba-emu.github.io/gbatek/#ds-technical-data)
lists 656 KiB VRAM, 96 KiB WRAM, 60 KiB of caches and tightly coupled RAM,
4 KiB of palettes and object attributes, and 248 KiB for 3D geometry.
That totals 1,064 KiB before the 4 MiB main RAM or output buffering. Even
perfect packing in the [DE25's 358 M20Ks](https://github.com/fes-system/fes/blob/475c4437665a789146981b43d84df8cac152a2b9/sources/misteross/boards/de25nano/dreamcast/README.md#L435)
would yield only 895 KiB. The [HDMI partial reconfiguration slot](https://github.com/fes-system/fes/blob/475c4437665a789146981b43d84df8cac152a2b9/sources/misteross/boards/de25nano/hdmi_pr_shell/README.md)
has a smaller budget and a 100 MHz clock.

Keep CPU-local memories and active video banks close to their consumers.
Prototype external main RAM and geometry storage with contention from DMA,
both CPUs and video. Measure worst-case request latency and missed line
deadlines before choosing a board layout. Two captured 16-bit surfaces at
256 × 192 and about 59.83 Hz alone cost about 11.8 MB/s of writes. Keep
them separate until presentation so the pen always targets the lower LCD.

A board candidate still needs the remaining memory maps, timers, DMA, touch
SPI, sound, 2D layers, 3D engine and a homebrew loader. The first package
should use [fes.core 2.0 and format 6](https://github.com/fes-system/fes/blob/main/docs/adr/0016-unified-core-abi-and-declarative-slots.md).
Add the family contract and replace standalone CI with FES assembly once a
real producer exists. Quartus Pro timing, package sealing and hardware
acceptance at the distribution pin remain open.
