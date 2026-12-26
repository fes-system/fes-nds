# Original DS machine

[nds_machine](rtl/nds_machine.sv) instantiates two [shared FES processors](https://github.com/fes-system/fes/blob/1338a23e4b88e21b76cc8f1ad7959a2e0a6f0b08/sources/misteross/cores/fes-common/rtl/arm/README.md).
Port 0 runs the ARMv5TE subset for ARM9. Port 1 runs ARMv4T for ARM7. All
RAM mapping, clock enables, arbitration, device state and rendering belong to
this family. Register definitions follow the published [GBATEK hardware descriptions](https://mgba-emu.github.io/gbatek/#ds-technical-data).
The models still need comparison with a physical DS.

## Boot and timing

The [loader](sim/image.h) checks file extents, instruction alignment, destination
bounds, RAM mirrors, overlaps and entry points before running a program. It
copies both segments and the header, initializes shared boot records, and
starts the processors in separate [original stubs](diagnostic/bootstrap.S).
The stubs set up banked stacks and ARM9 TCM, then branch to the two entries.
Images must contain directly executable ARM or Thumb code. Software using BIOS
services needs local system files. The IRQ probe uses its own synthetic ARM7
vector. The host clock seeds the RTC on reset.

A synchronous reset takes priority over clock enables. One enabled master
cycle advances ARM9. Every second enabled cycle advances ARM7 and the shared
bus. Every request has an aligned byte address. Four write strobes select
little-endian byte lanes. Zero strobes select a full word read. CPU and DMA
clients retain requests through waits. The master completes transfers at
a rising edge with `bus_ce && mem_valid && mem_ready`. ROM and save use the
same handshake with their respective signals. ROM reads are aligned words.
Backup accesses are bytes. Firmware uses a separate read-only byte port.

The shared CPU is multicycle. Instruction and data accesses use the common
bus. There are no caches, MPU checks or chip-specific pipeline timings.
[nds_bus](rtl/nds_bus.sv) lets an outstanding CPU transaction finish before
DMA takes over. The two ports alternate under contention, with slots for
audio reads. A pending grant locks the physical address even if the other
processor changes WRAM ownership. Video memories arbitrate separately.
Swap read and write beats are individually arbitrated.

## Backing store

[nds_memory](rtl/nds_memory.sv) translates both views into byte offsets.

| Offset | Capacity | Purpose |
| --- | ---: | --- |
| `000000` | 4 MiB | Mirrored main RAM |
| `400000` | 64 KiB | ARM7 local WRAM |
| `410000` | 32 KiB | WRAM split by WRAMCNT |
| `418000` | 32 KiB | ARM9 ITCM |
| `420000` | 16 KiB | ARM9 DTCM |
| `430000` | 16 KiB | ARM7 BIOS, read only |
| `434000` | 4 KiB | ARM9 high BIOS, read only |

TCM windows wrap to the size of the physical store. DMA does not see them.
ARM7 images can span the shared and local WRAM boundary. The last 2 KiB
of main RAM are reserved by the loader. No Slot-2 card is emulated.

## Devices and limits

| Block | Implemented behaviour | Open work |
| --- | --- | --- |
| [IPC](rtl/nds_ipc.sv) | IPCSYNC, two 16-word queues, disabled peeks, last-word reads, flush, sticky errors and FIFO interrupt edges | No same-cycle forwarding between queues. |
| [Interrupts](rtl/nds_io.sv) | Per-CPU IME, IE, write-one-to-clear IF, ARM7 HALT, lid, active-low keys and RCNT latches | Full machine sleep and external link ports. |
| [Timers and arithmetic](rtl/nds_aux.sv) | Four timers per CPU, prescalers, cascade, keypad IRQ, signed division and integer square root | Hardware timing comparisons, including reload races. |
| [SPI](rtl/nds_aux_spi.sv) | Touch ADC, power registers and reads from a supplied flash or built-in synthetic profile | Microphone input, variable pressure, firmware writes. |
| [DMA](rtl/nds_dma.sv) | Four channels per CPU, priority, fill, halfword and word transfers, repeat, reload, immediate, blanking, card and geometry triggers | Display FIFO demand and exact burst scheduling. Geometry requests are checked between words. |
| [Card](rtl/nds_card.sv) | Plain block reads, busy, DRQ, transfer IRQ, EXMEM controls, serial EEPROM and flash, BCD calendar and alarms | Fixed ID, approximate command and erase timing, no protected card protocol, infrared or RTC frequency output. |
| [Sound](rtl/nds_audio.sv) | Sixteen streaming PCM8/16, IMA ADPCM, square and noise voices, pan, looping, volume, bias and output routing | No capture or analog path. One buffered word per voice. Underflow holds the last sample. |
| [Wi-Fi](rtl/nds_wifi.sv) | Local register access, BB/RF control, 8 KiB memory, power, clock and compare IRQ | Offline idle state only. No radio or host network. |

The FIFO bench drives 10,000 seeded transaction pairs. The arithmetic bench
checks 4,096 divider and square root inputs. The [bus test](sim/bus.cpp)
injects memory waits and checks independent CPU requests, remaps, priority,
DMA reload and wake. [Probe](diagnostic/probe.md) exercises the same paths
from guest code. The audio mixer emits a signed stereo sample every 1,024
bus enables. The SDL runner plays the stream at 32,728 Hz. Slow host
simulation leaves gaps between sample batches.

## Video

[nds_lcd](rtl/nds_lcd.sv) advances 355 × 263 dots, six bus enables per dot,
or 560,190 bus enables per frame. HBlank rises at 1,606 on ARM9 and 1,613 on
ARM7. VBlank covers lines 192 through 261. Line 262 stays invisible. A valid
sample carries a common X and Y and one RGB555 value per physical panel. The
low five bits are red. The runner captures both panels before scaling.

[nds_video](rtl/nds_video.sv) connects nine retained VRAM banks, two engines,
palette RAM, OAM, capture and the main display FIFO. CPU memory reads stall
for a synchronous response. Display layers include text, affine, bitmap,
regular and affine objects, windows, priority, effects and master brightness.
Software must initialize its own maps, tiles, palettes and object attributes.

[Geometry](rtl/nds_video_gx.sv) takes packed and direct commands through a
FIFO. It transforms vertices, swaps lists at VBlank and feeds a scanline
Z rasterizer. [Texture sampling](rtl/nds_video_texture.sv) uses VRAM banks
A–D and texture palettes in E–G. The tests cover all seven texture formats,
including both compressed descriptor halves. [Cube](diagnostic/cube.md) checks
the FIFO, six quads, two projections and their raw pixel coverage.

The prototype holds 256 triangles per list and has a bounded scanline budget.
Projection and perspective use fixed-point approximations. Vertices outside
the clip volume may be dropped. Full clipping, lighting, shadows, fog, toon
shading, antialiasing and accurate memory contention remain open.

## DE25 integration

The [DE25 memory budget](https://github.com/fes-system/fes/blob/475c4437665a789146981b43d84df8cac152a2b9/sources/misteross/boards/de25nano/dreamcast/README.md#L435)
is 358 M20Ks before shell use. The DS has 656 KiB of VRAM alone. Main RAM,
WRAM, TCM, BIOS, card, save and firmware are external interfaces here.
A board design needs measured latency and bandwidth, a clock plan, provision
for the line buffers and polygon lists, dual-panel presentation, pen mapping
and a producer for [fes.core 2.0 and format 6](https://github.com/fes-system/fes/blob/main/docs/adr/0016-unified-core-abi-and-declarative-slots.md).
Generic Yosys checks do not establish device fit. Replace standalone CI with
the family assembly workflow when a board recipe exists. Quartus Pro timing,
package sealing and hardware acceptance at the distribution pin remain open.
