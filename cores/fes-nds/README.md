# Original DS machine

[nds_machine](rtl/nds_machine.sv) instantiates two [shared FES processors](https://github.com/fes-system/fes/blob/4c6e5119cf4ae74e873cbb19bebdf23749af3ab9/sources/misteross/cores/fes-common/rtl/arm/README.md).
Port 0 runs the ARMv5TE subset for ARM9. Port 1 runs ARMv4T for ARM7. All
RAM mapping, clock enables, arbitration, device state and rendering belong to
this family. Register definitions follow the published [GBATEK hardware descriptions](https://mgba-emu.github.io/gbatek/#ds-technical-data).
The models still need comparison with a physical DS.

## Boot and timing

The [loader](sim/image.h) checks file extents, instruction alignment, destination
bounds, RAM mirrors, overlaps and entry points before running a program. It
copies both segments and the header, initializes shared boot records, and
starts the processors in separate [original stubs](diagnostic/bootstrap.S).
The stubs set up banked stacks, power the display engines and configure ARM9
TCM, then branch to the two entries.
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

The shared CPU is multicycle. Instruction and data accesses outside the
[private ARM9 memories](rtl/nds_tcm.sv) use the common bus.
There are no caches, MPU checks or chip-specific pipeline timings.
[nds_bus](rtl/nds_bus.sv) lets an outstanding CPU transaction finish before
DMA takes over. The two ports alternate under contention, with slots for
audio playback and capture. A pending grant locks the physical address even
if the other processor changes WRAM ownership. Video memories arbitrate separately.
A processor reserves its writable RAM or video port from a swap read
through the matching write. The bus test races two swap requests against
a pending DMA transfer and injects stalls between the beats.

## Backing store

[nds_memory](rtl/nds_memory.sv) translates both views into byte offsets.

| Offset | Capacity | Purpose |
| --- | ---: | --- |
| `000000` | 4 MiB | Mirrored main RAM |
| `400000` | 64 KiB | ARM7 local WRAM |
| `410000` | 32 KiB | WRAM split by WRAMCNT |
| `430000` | 16 KiB | ARM7 BIOS, read only |
| `434000` | 4 KiB | ARM9 high BIOS, read only |

The 32 KiB ITCM and 16 KiB DTCM have their own synchronous RAM arrays.
Their virtual regions wrap at the physical size. Load mode redirects writes
while letting reads reach the underlying map. DMA cannot address these
arrays. ARM9 can execute from ITCM and access DTCM while DMA uses its
external bus. The guest probe verifies overlap during a main RAM fill.
ARM7 images can span the shared and local WRAM boundary. The last 2 KiB
of main RAM are reserved by the loader. No Slot-2 card is emulated.

## Devices and limits

| Block | Implemented behaviour | Open work |
| --- | --- | --- |
| [IPC](rtl/nds_ipc.sv) | IPCSYNC, two 16-word queues, disabled peeks, last-word reads, flush, sticky errors and FIFO interrupt edges | No same-cycle forwarding between queues. |
| [Interrupts](rtl/nds_io.sv) | Per-CPU IME, IE, write-one-to-clear IF, ARM7 HALT, lid, active-low keys and RCNT latches | Full machine sleep and external link ports. |
| [Timers and arithmetic](rtl/nds_aux.sv) | Four timers per CPU, prescalers, cascade, keypad IRQ, signed division and integer square root | Hardware timing comparisons, including reload races. |
| [SPI](rtl/nds_aux_spi.sv) | Touch ADC, signed microphone input, gain, power registers and reads from a supplied flash or built-in synthetic profile | Analog behaviour, variable pressure, firmware writes. |
| [DMA](rtl/nds_dma.sv) | Four channels per CPU, priority, fill, halfword and word transfers, repeat, reload, immediate, blanking, visible line start, display FIFO, card, Wi-Fi IRQ and geometry triggers | Hardware burst scheduling. Geometry requests are checked between words. |
| [Card](rtl/nds_card.sv) | Plain block reads, busy, DRQ, transfer IRQ, EXMEM controls, serial EEPROM and flash with busy polling, BCD calendar and alarms | Fixed ID, approximate command and erase timing, no protected card protocol, infrared or RTC frequency output. |
| [Sound](rtl/nds_audio.sv) | Sixteen streaming PCM8/16, IMA ADPCM, square and noise voices, pan, looping, volume, bias, output routing and two 8/16-bit capture channels | Analog path and exact capture timing. One buffered word per voice. Underflow holds the last sample. |
| [Wi-Fi](rtl/nds_wifi.sv) | Local register access, BB/RF control, 8 KiB memory, power, clock and compare IRQ | Offline idle state only. No radio or host network. |

The FIFO bench drives 10,000 seeded transaction pairs. The arithmetic bench
checks 4,096 divider and square root inputs. The [bus test](sim/bus.cpp)
injects memory waits and checks independent CPU requests, remaps, priority,
DMA reload and wake. [Probe](diagnostic/probe.md) exercises the same paths
from guest code. The audio mixer emits a signed stereo sample every 1,024
bus enables. The SDL runner plays the stream at 32,728 Hz. Slow host
simulation leaves gaps between sample batches. The signed 12-bit microphone
input uses zero for silence. Holding M in the runner injects pseudorandom
samples without opening a recording device.

The [save test](diagnostic/save.md) checks two 128-byte page writes, readback
and a second boot on an unchanged file. The serial model streams writes to
the backing store and uses 8,192 bus cycles for the page or status write
busy interval. Erase waits for the last accepted byte.

## Video

[nds_lcd](rtl/nds_lcd.sv) advances 355 × 263 dots, six bus enables per dot,
or 560,190 bus enables per frame. HBlank rises at 1,606 on ARM9 and 1,613 on
ARM7. VBlank covers lines 192 through 261. Line 262 stays invisible. A valid
sample carries a common X and Y and one RGB555 value per physical panel. The
low five bits are red. The runner captures both panels before scaling.

[nds_video](rtl/nds_video.sv) connects nine retained VRAM banks, two engines,
palette RAM, OAM, capture and the main display FIFO. CPU memory reads stall
for a synchronous response. Display layers include text, affine, bitmap,
regular and affine objects, windows, priority, BG and OBJ mosaic, effects
and master brightness. Display DMA supplies four words per eight pixels,
starting on the next frame and stopping at VBlank. The bus bench verifies
a complete main-memory frame with memory waits.
Software must initialize its own maps, tiles, palettes and object attributes.

[Geometry](rtl/nds_video_gx.sv) takes packed and direct commands through a
FIFO. It transforms vertices, clips convex polygons against six planes,
swaps lists at VBlank and feeds a scanline Z rasterizer. The
[visibility test](rtl/nds_video_box.sv) runs all six faces of a bounding
box through the transform and clip stages without adding them to the
polygon list. Tests include a box that encloses the entire view volume
and one that intersects it without a corner inside.

[Lighting](rtl/nds_video_light.sv) transforms normal and light vectors and
combines up to four enabled lights with the active material and shininess
table. [Texture sampling](rtl/nds_video_texture.sv) uses VRAM banks
A–D and texture palettes in E–G. The tests cover all seven texture formats,
including both compressed descriptor halves. [Cube](diagnostic/cube.md) checks
the FIFO, six quads, two projections and their raw pixel coverage.

The prototype holds 256 triangles per list and has a bounded scanline budget.
Clipping, projection and perspective use fixed-point approximations.
Lighting precision, shadows, fog, toon shading, antialiasing and accurate
memory contention remain open.

## DE25 integration

The [DE25 memory budget](https://github.com/fes-system/fes/blob/475c4437665a789146981b43d84df8cac152a2b9/sources/misteross/boards/de25nano/dreamcast/README.md#L435)
is 358 M20Ks before shell use. The DS has 656 KiB of VRAM alone. Main RAM,
WRAM, BIOS, card, save and firmware are external interfaces here.
A board design needs measured latency and bandwidth, a clock plan, provision
for the line buffers and polygon lists, dual-panel presentation, pen mapping
and a producer for [fes.core 2.0 and format 6](https://github.com/fes-system/fes/blob/main/docs/adr/0016-unified-core-abi-and-declarative-slots.md).
Generic Yosys checks do not establish device fit. Replace standalone CI with
the family assembly workflow when a board recipe exists. Quartus Pro timing,
package sealing and hardware acceptance at the distribution pin remain open.
