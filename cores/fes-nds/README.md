# Original DS machine

[nds_machine](rtl/nds_machine.sv) instantiates two [shared FES processors](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/misteross/cores/fes-common/rtl/arm/README.md).
Port 0 runs the ARMv5TE subset for ARM9. Port 1 runs ARMv4T for ARM7. All
RAM mapping, clock enables, arbitration, device state and rendering belong to
this family. Register definitions follow the published [GBATEK hardware descriptions](https://mgba-emu.github.io/gbatek/#ds-technical-data).
The models still need comparison with a physical DS.

## Boot and timing

The [loader](sim/image.h) checks file extents, instruction alignment, destination
bounds, RAM mirrors, overlaps and entry points before running a program. It
copies both segments and the header, initializes shared boot records, and
starts the processors in separate [original stubs](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/libmister-runtime/src/native/de25_nds_bootstrap.S).
The stubs set up banked stacks, power the display engines and configure ARM9
TCM, then branch to the two entries.
Images must contain directly executable ARM or Thumb code. Software using BIOS
services needs local system files. The IRQ probe uses its own synthetic ARM7
vector. The host clock seeds the RTC on reset.

A synchronous reset takes priority over clock enables. While awake, one
enabled master cycle advances ARM9. Every second enabled cycle advances ARM7 and the shared
bus. Every request has an aligned byte address. Four write strobes select
little-endian byte lanes. Zero strobes select a full word read. CPU and DMA
clients retain requests through waits. The master completes transfers at
a rising edge with `bus_ce && mem_valid && mem_ready`. ROM and save use the
same handshake with their respective signals. ROM backing reads are aligned
words. A plain [B7 read](https://mgba-emu.github.io/gbatek/#ds-cartridge-protocol)
may start on any byte and wraps within its initial 4 KiB page. For
unaligned reads, the first backing word primes a three-byte buffer.
Each following word completes one guest word and replaces the buffer.
This costs one extra backing read per command. The card bench stalls
each beat on both CPU ports and checks all four alignments for 4-byte,
512-byte and 16 KiB transfers. SanDisk-specific alignment is unmodeled.

The plain [ROM ID](https://mgba-emu.github.io/gbatek/#ds-cartridge-protocol)
uses manufacturer `C2h` and the size byte in the host's direct boot
record at `027FF801h`. The loader samples this byte on a completed
staging write. A sparse diagnostic that omits it gets the 8 MiB code.
A trimmed card can report a larger physical capacity than its uploaded
byte count. Reads remain bounded by the uploaded image.

[Capacity](diagnostic/capacity9.S) reads the [header capacity](https://mgba-emu.github.io/gbatek/#ds-cartridge-header)
and computes the expected ID on ARM9. It checks all four words at
`027FF800h`, `027FF804h`, `027FFC00h` and `027FFC04h` before reading the
cartridge through commands `90h` and `B8h`. The 4,194,815-byte image
ends with `NDS-FES` at offset `004001F8h`. Three `B7h` reads check
the last three bytes with padding, a word spanning the boundary and
a word past the end. Both panels stay red on a mismatch or missing
response. On success each panel encodes the returned size byte in two
color components. The [checker](sim/capacity.py) verifies all five
replies and 98,304 pixels on the second frame with memory stalls.

`make build/capacity.nds` declares a trimmed 32 MiB card. Its size byte
is `1Fh` and it turns the top panel green and the bottom panel blue.
To check that the host follows the header, set byte `14h` in a copy
of that image to `09h` (64 MiB) and run
`python3 sim/capacity.py build/machine/Vnds_machine copy.nds 0x3f`.
The two native colors must be `13E0h` and `7C04h`. The latter test
requires a host that stages the declared capacity.

Backup accesses are bytes. Firmware uses a separate read-only byte port.

The shared CPU is multicycle. Instruction and data accesses outside the
[private ARM9 memories](rtl/nds_tcm.sv) use the common bus.
There are no caches, MPU checks or chip-specific pipeline timings.
[nds_bus](rtl/nds_bus.sv) lets an outstanding CPU transaction finish before
DMA takes over. The two ports alternate under contention, with slots for
audio playback and capture. A pending grant locks the physical address even
if the other processor changes WRAM ownership. Video memories arbitrate separately.
A processor reserves its writable RAM or video port from a swap read
through the matching external write. In TCM load mode the ARM9 can read
through to RAM or video and write privately. In that case the port is
free as soon as the read completes. The bus test races two swaps against
DMA, stalls individual beats and checks the next fetch and a competing
ARM7 access after a private swap write.

ARM9 reads of peripheral registers, palettes and OAM take effect on the
bus tick. ARM9 consumes the registered value on the next enabled master
edge, before another bus tick. A queued DMA cannot block that reply.
This extra edge can delay a following access. ARM9 VRAM reads use the
existing registered bank data directly, preserving the fetch cadence of
code in LCDC mode. ARM7, DMA, RAM and TCM use their direct return paths.
The bus test covers FIFO side effects, a stopped reply, simultaneous
DMA startup, reset and a contended video swap.

The ARM7 and its DMA controller present the next request before the free
master edge between bus enables. [Wi-Fi RAM](rtl/nds_wifi.sv) reads both
halfwords on this edge so a store followed by a load through the mirrored
address sees the new value. The local baseband port uses the same timing.
The bus test reads adjacent words through both the processor and DMA.

## Backing store

[nds_memory](rtl/nds_memory.sv) translates both views into byte offsets.

| Offset | Capacity | Purpose |
| --- | ---: | --- |
| `000000` | 4 MiB | Mirrored main RAM |
| `400000` | 64 KiB | ARM7 local WRAM |
| `410000` | 32 KiB | WRAM split by WRAMCNT |
| `430000` | 16 KiB | ARM7 BIOS, read only |
| `434000` | 4 KiB | ARM9 high BIOS, read only |

The 32 KiB ITCM and 16 KiB DTCM share the private ARM9 port. Its
[address decoder](rtl/nds_tcm.sv) maps them to disjoint ranges of one
12,288-word store. Each virtual region wraps at its own physical size.
When both regions overlap,
[ITCM takes priority for data accesses](https://documentation-service.arm.com/static/5e8e3ee588295d1e18d3aa82#page=56).
Load mode allows writes to a region while letting reads reach the next
eligible memory. In ITCM load mode a data load can read DTCM at the
same address. DMA cannot address these
arrays. ARM9 can execute from ITCM and access DTCM while DMA uses its
external bus. The guest probe verifies overlap during a main RAM fill.
ARM7 images can span the shared and local WRAM boundary. The last 2 KiB
of main RAM are reserved by the loader. No Slot-2 card is emulated.

After an ITCM fetch, ARM9 normally executes for one enabled tick with
no memory request. The private port uses that tick to read the next word.
For a Thumb instruction in the low half it reads the same word again.
The following fetch can complete in one tick if it still maps to the
sampled ITCM word. Multiply writeback and external data waits leave the
private RAM outputs intact, so the prediction survives those cycles.
The next fetch checks the current mapping and word address. A redirect
to a different word takes the usual two ticks. Reset, another fetch or
an intervening private data access discards the prediction. No
speculative access reaches the shared bus.

The low 30 bits occupy one 12,288-word memory. A second memory packs the
upper two bits of each of the three 16 KiB regions into 4,096 six-bit rows.
Each physical read samples both memories. A store completes on the first enabled
edge and commits a merged word on the next clock, even across a pause or
guest reset. An access to the same word receives the forwarded result.
An access to another region at the same offset also receives the whole
updated six-bit row to preserve the other regions on consecutive writes.
The [TCM bench](sim/tcm.cpp) checks these collisions, all pairs of byte
masks, sequential ARM and Thumb fetches, self-modifying stores, resets,
stalls, load mode, fetch priority and remapping against a byte-addressed
reference.

## Lid and system sleep

Closing the lid sets EXTKEYIN bit 7. Software enters sleep by writing
`C0h` to [ARM7 HALTCNT](https://mgba-emu.github.io/gbatek/#4000301h---nds7---haltcnt---low-power-mode-control-rw).
The model freezes both CPUs, DMA, timers and the LCD and mutes audio.
The RTC keeps time. ARM7 wakes the system on an enabled lid-open
interrupt (IE bit 22), [KEYCNT match](https://mgba-emu.github.io/gbatek/#1014110ah---cfg11_twlmode_hid_irq-r)
(bit 12) or [RTC interrupt](https://mgba-emu.github.io/gbatek/#ds-real-time-clock-rtc)
(bit 7, routed through RCNT). X, Y and the touch pen do not count as
KEYCNT inputs. IF records these events even with IE masked. IME gates
IRQ delivery only. The separate `80h` HALT command waits on ARM7 alone.
Wake timing and ARM9 behavior still need hardware comparison.

[ARM7](diagnostic/lid7.S) waits for the lid to close and sleeps on
visible line 24. [ARM9](diagnostic/lid9.S) maintains a heartbeat in
main RAM. ARM7 checks that the timer and heartbeat pause, verifies IF22,
acknowledges it once, then checks that time and the heartbeat resume.
The [test](sim/lid.py) verifies the held blue screen, zero samples and
stable CPU and wait counters across a checkpoint. Both LCDs turn green
after wake, or red on guest error.

```sh
make build/machine/Vnds_machine build/lid.nds
python3 sim/lid.py build/machine/Vnds_machine build/lid.nds
```

Host frames continue through sleep so scripted input or the SDL L key
can reopen the lid. In the following run, the lid closes on frame three
and opens on frame five.

```sh
build/machine/Vnds_machine build/lid.nds --frames 6 --at 3,1000 --at 5,0 --stalls
```

## Power management

ARM7 writes [power register 0](https://mgba-emu.github.io/gbatek/#ds-power-management-device)
through SPI. The last bit of the data byte commits the setting. The two
backlight controls follow the physical panels across a display swap.
An unlit panel appears black. Capture into VRAM continues normally.

Stereo output models the built-in speakers. ARM7 POWCNT2 bit 0 gates
them. The amplifier mute bit works while the amplifier is enabled.
The original DS can still produce faint sound with the amplifier disabled.
The model uses one sixty-fourth of the signal for that case. These
controls leave the mixer and guest audio capture running.

Setting power bit 6 stops guest execution until reset, even if an enabled
lid interrupt arrives. The host retains the last complete frame and can
still issue STOP. The [loader test](sim/loader.cpp) holds the data of an
ARM9 write across shutdown, releases the write during STOP, checks
readback and boots Probe. The incomplete page write and flash erase
checks still apply.

## Devices and limits

| Block | Implemented behaviour | Open work |
| --- | --- | --- |
| [IPC](rtl/nds_ipc.sv) | IPCSYNC, two 16-word queues, disabled peeks, last-word reads, flush, sticky errors and FIFO interrupt edges | No same-cycle forwarding between queues. |
| [Interrupts](rtl/nds_io.sv) | Per-CPU IME, IE, write-one-to-clear IF, ARM7 HALT, system sleep, lid, keypad and RTC wake, active-low keys, RCNT latches and RTC input polling | Wake timing, other wake sources and external link ports. |
| [Timers and arithmetic](rtl/nds_aux.sv) | Four timers per CPU, prescalers, cascade, keypad IRQ, signed division and integer square root | Hardware timing comparisons, including reload races. |
| [SPI](rtl/nds_aux_spi.sv) | Touch ADC, TSC2046 PENIRQ at SPI byte boundaries, signed microphone input, gain, power registers and reads from a supplied flash or built-in synthetic profile | Analog behaviour, variable pressure, firmware writes. |
| [DMA](rtl/nds_dma.sv) | Four channels per CPU, priority, fill, halfword and word transfers, repeat, reload, immediate, blanking, visible line start, display FIFO, card, Wi-Fi IRQ and geometry bursts of up to 112 words | Hardware burst timing. |
| [Card](rtl/nds_card.sv) | Plain block reads, busy, DRQ, transfer IRQ, EXMEM controls, serial EEPROM and flash with identification, sleep and busy polling, BCD calendar, alarms and periodic interrupts | Fixed manufacturer and flags, approximate command and erase timing, no protected card protocol, infrared or clock drift correction. |
| [Sound](rtl/nds_audio.sv) | Sixteen streaming PCM8/16, IMA ADPCM, square and noise voices, pan, looping, volume, bias, output routing and two 8/16-bit capture channels | Analog path and exact capture timing. Two buffered words per voice. Underflow holds the last sample. |
| [Wi-Fi](rtl/nds_wifi.sv) | Local register access, BB/RF control, 8 KiB memory, power, clock and compare IRQ | Offline idle state only. No radio or host network. |

The built-in SPI profile uses [one-based screen points](https://mgba-emu.github.io/gbatek/#touchscreen-position).
The two records map LCD pixels (0,0) and (254,190) to ADC readings
(256,256) and (3812,3676). The last pixel on each axis extrapolates one
step. The SPI test reads both settings copies, checks their CRCs and
converts all 256 X and 192 Y values back to screen coordinates. The
host must stage the same profile in the direct-start settings copy.

The FIFO bench drives 10,000 seeded transaction pairs. The arithmetic bench
checks 4,096 divider and square root inputs. It also restarts each unit on
its final busy cycle and checks that the results are available when an
ARM9 timer and ARM7 SPI request simultaneous interrupts. Neither calculator
raises a completion interrupt. The [bus test](sim/bus.cpp)
injects memory waits and checks independent CPU requests, remaps, priority,
DMA reload and wake. [Probe](diagnostic/probe.md) exercises the same paths
from guest code.

Each ARM9 [geometry FIFO request](https://mgba-emu.github.io/gbatek/#gxfifo-access-via-dma)
starts a burst of up to 112 words. The bus test crosses the half-full
threshold, interrupts a burst with higher-priority HBlank DMA, and checks
that a full FIFO delays the final write and completion IRQ.

The [guest test](diagnostic/gxdma9.S) blocks the geometry engine with a
pending swap and primes the FIFO with 120 direct COLOR commands. DMA0
sends 114 words in packed command and parameter pairs. At scanline 96 the
guest expects 56 new queue entries, an enabled DMA channel and no interrupt.
The final two words must transfer after the swap. Both panels turn green
when the guest sees the completion flag and an idle engine.

The sound arbiter visits the 16 readers and two capture writers in pairs.
It skips either idle member of a busy pair and holds a pending transfer
until the bus accepts it. The [sound bench](sim/audio.cpp) checks PCM16
at timer reload 0xfffc on each channel in isolation, then on four even
or four odd channels together. Each voice needs a word every 16 bus
enables for the final sample and busy flag to agree with the timer.
Memory waits and heavier contention can still delay a sample.

Loopback tests [both capture units](https://mgba-emu.github.io/gbatek/#ds-sound-capture)
through the shared memory bus. [ARM7](diagnostic/loopback7.S) loops two
16-byte test patterns on channels 0 and 2, one per mixer. Channel 1 clocks
64 PCM16 samples into the left buffer while channel 3 clocks 128 PCM8
samples into the right. Master volume stays at zero after the mixers.
[ARM9](diagnostic/loopback9.S) accepts any starting phase, then checks
each recorded sample in order, including wraparound, and the guard words
at both ends of each buffer. Both LCDs turn green on success or red on
a mismatch. The [runner](sim/green.py) checks for exactly 64 capture
writes, no extra writes in the next frame and silence at the speakers.

Each 32-clock mixer pass snapshots the sample, volume, divider and pan
of all 16 channels together with shared routing and volume, capture addition
bits and paired channel enables. This prevents a single ARM7 control write from muting a routed
channel halfway through a mix or changing only one of two simultaneous
captures. A control write arriving after the snapshot can reach the
speakers one DAC tick later. Stopping or restarting a channel during the
pass cannot apply its new gain or pan to the previous stream's sample.

For [direct capture](https://mgba-emu.github.io/gbatek/#ds-sound-capture)
each pass retains the even channel and the sum of its pair. The capture
timer selects the requested value, so a recording started after a mixer
snapshot can use addition on its first sample. The [audio bench](sim/audio.cpp)
starts both recorders at every phase with a 32-enable sample period. It
checks PCM8 and PCM16, the negative-pair and overflow cases, and separate
modes on the two recorders. Sub-sweep sample timing still needs hardware
comparison.

The audio mixer emits a signed stereo sample every 1,024
bus enables. The SDL runner plays the stream at 32,728 Hz. Slow host
simulation leaves gaps between sample batches. The signed 12-bit microphone
input uses zero for silence. Holding M in the runner injects pseudorandom
samples without opening a recording device. The [ARM7 test](diagnostic/mic7.S)
starts a conversion while M is held and another as soon as it is
released. The first returns the expected noise sample. The second must
read the ADC midpoint before another audio tick occurs.

The [RTC guest](diagnostic/clock9.S) sets a leap date over serial GPIO and
rolls it back, checks PM encoding and tests the RCNT interrupt gate. ARM9
checks the snapshots after IPC. Both panels stay red on a mismatch or a
missing reply. Success turns the upper panel cyan (RGB555 `7FE0h`) and
the lower panel magenta (`7C1Fh`). The simulator checks the RAM signatures
in frame one and every pixel in frame two with `--clock --stalls`.

ARM7 can poll the [RTC interrupt pin](https://mgba-emu.github.io/gbatek/#ds-serial-port)
on RCNT bit 2 (SI). Select [GPIO](https://mgba-emu.github.io/gbatek/#sio-general-purpose-mode)
with bits 15–14 set to `10` and clear direction bit 6. The pin reads low
while the RTC asserts its output. Bit 8 enables falling-edge interrupts
independently of polling. The [bus test](sim/bus.cpp) counts two falling
edges in 2,048 reads with interrupts enabled and again with them masked.
Output mode reads back the latch. Electrical contention is unmodeled.

The [card bench](sim/card.cpp) uses an accelerated clock to exercise
rollovers, simultaneous alarms, output latches and frequency modes.
Serial calendar and time writes follow
[S-35190A table 12](https://www.ablic.com/en/doc/datasheet/real_time_clock/S35190A_E.pdf#page=23).
An invalid date such as April 31 becomes May 1. Invalid seconds carry
into the next minute on the first tick and can trigger alarms.
The adjustment register retains its value. The model seeds a new
calendar on each cold boot.

The [save test](diagnostic/save.md) checks two 128-byte page writes, readback
and a second boot on an unchanged file. The [flash guest](diagnostic/save.md#flash-detection-and-recovery)
uses a 24-bit address and checks both matching and damaged records on later
boots. The model buffers one page until chip deselection. The busy
interval for a page or status write is at least 8,192 bus cycles.
Page writes and erases remain busy until the backing store accepts
the last byte.

## Video

[nds_lcd](rtl/nds_lcd.sv) normally advances 355 × 263 dots at six bus enables per dot,
or 560,190 bus enables per frame. HBlank rises at 1,606 on ARM9 and 1,613 on
ARM7. VBlank covers lines 192 through 261. Line 262 stays invisible. A valid
sample carries a common X and Y and one RGB555 value per physical panel. The
low five bits are red. The runner captures both panels before scaling.

Either CPU can set the [next scanline](https://melonds.kuribo64.net/comments.php?id=245)
with a halfword write to VCOUNT or a word write to DISPSTAT. Both current
and target lines must be in the [202–212 synchronization window](https://mgba-emu.github.io/gbatek/#dispstatvcount).
Both CPUs see the new line together at the boundary, with independent
compare interrupts. The model accepts a write through the final bus enable
and favors ARM9 in a tie. These collision rules are unverified. Byte writes
and changes outside that window are unmodeled. The simulator still advances
560,190 bus slots per host frame and validates pixels at the actual LCD wrap.

[Sync](diagnostic/sync9.S) advances from line 202 to 212 on ARM9, then
repeats lines 202 through 212 on ARM7 during the next VBlank. Both CPUs
check the counter at each jump. Both must see no interrupt on the skipped
line 205, then one on each visit to 205 in the longer frame. Two green
screens on the third scan confirm that both programs finished.

[nds_video](rtl/nds_video.sv) connects nine retained VRAM banks, two engines,
palette RAM, OAM, capture and the main display FIFO. CPU memory reads stall
for a synchronous response. The two ports arbitrate before the VRAM
banks. The free master edge after a VRAM address registers the combined
bank data for the next bus enable. This separates bank selection from CPU
instruction decode. ARM7 can read VRAM and WRAM status and use banks C
and D as work RAM. Only this mapping accepts byte writes to VRAM. ARM9
writes require complete halfwords, including in LCDC mode.
ARM9 alone addresses the display engine and GX registers. The bus test
checks both replies under contention and across a stalled VRAM read,
then checks byte stores to C and D and readback after reassignment.

Display layers include text, affine, bitmap,
regular and affine objects, windows, priority, BG and OBJ mosaic, effects
and master brightness. Display DMA supplies four words per eight pixels,
starting on the next frame and stopping at VBlank. A word already granted
can finish across VBlank. Queued display words lose eligibility on that edge.
The bus bench verifies a complete main-memory frame with memory waits and
checks both cases at the last burst, including the completion interrupt.
Software must initialize its own maps, tiles, palettes and object attributes.

Each engine reads back DISPCNT bit 7 immediately. Setting it during
visible output makes the panel white on the third following line start.
Repeating a set bit leaves that deadline alone. Clearing it restores
the picture at the next pixel or cancels a pending blank. This follows
the [NITRO programming manual, pages 56–57](https://www.scribd.com/document/52151943/NDS-NITRO-Programming-Manual-V1-44).
The model treats cycles 0–1535 of rows 0–191 as visible and applies
blanking writes outside that interval immediately. The exact boundary
needs hardware comparison. Only the panel output is gated. Fetch and
capture continue internally.

The last cycle of line 262 samples the capture enable including a write
to its high byte on that cycle. Clearing it on this edge leaves VRAM
untouched. Master brightness expands each RGB555 channel by one bit
and applies the [six-bit adjustment](https://mgba-emu.github.io/gbatek/#400006ch---nds9---master_bright---16bit---master-brightness-updown)
before reducing to the panel format. Earlier composition still uses
five-bit channels. A visible 3D BG0 pixel over a selected second target
uses its own blend weights ahead of the brightness effect. This includes
opaque pixels, which retain their color. An intervening layer that is
not selected as the second target prevents this blend. See the NITRO
Programming Manual, table 5-17.

3D BG0 can also blend inside a window with effects disabled. The window can
still hide BG0. This implements the [window exception described in GBATEK](https://mgba-emu.github.io/gbatek/#ds-3d-final-2d-output)
as a working assumption pending comparison with an original DS.

The two memory ports in each [VRAM bank](rtl/nds_video_bank.sv) read on
the bus enable and commit writes on the following master edge. Each word
uses three ten-bit lanes for the low 15 bits of each halfword. A fourth
lane packs the high bits of four adjacent words into one byte. When
capture and CPU writes share an entry, both changes are merged. Capture
wins a collision on the same halfword. Bank tests cover both collisions
and unrelated halfwords sharing the high-bit array.

The bank, background, palette, sprite and raster interfaces require at least one free
master edge between bus enables. The machine supplies this spacing through
its phase divider. Each [palette](rtl/nds_video_palette.sv) reads a CPU
word on the enabled edge and reads the pixel word on the next edge.
Halfword stores merge with the previous CPU word on that second edge.
A matching renderer address selects the saved word, so the old colour
survives a simultaneous write and any further pause. The [palette test](sim/video_palette.cpp)
checks both response times and all four write masks.

The [background engine](rtl/nds_video_bg.sv) registers the scrolled or
affine coordinates between bus enables. This separates coordinate
multiplication from bitmap and tile address selection. Backgrounds and
textures latch the combined VRAM replies on that same free edge. A map
or texture index can then select the next fetch without a combinational
path between banks. The video bench checks a map in B selecting tiles in D.

The vertical [window comparators](https://mgba-emu.github.io/gbatek/#ds-window-glitches)
see only the low eight bits of the scanline. Each window latches its
top and bottom matches during blanking as well as visible lines. For
example, a window covering rows 1 through 8 opens at line 257, so the
first visible row is already inside. A bottom match at line 259 can
close it before row zero. Disabling the window during blanking avoids
the early match. The model samples bounds and enable bits just before
column zero prefetch, with the bottom edge winning a tie. On lines 202–212
it compares those samples against the line actually entered, so skipped
lines never trigger a match and repeated lines can trigger again. Exact
write timing needs a hardware comparison.

A window that reaches the right edge (end X = 0) stays open into
HBlank. Moving its end in HBlank can expose the next line from X = 0
until the new end. Waiting three bus clocks into the next line lets
the old window close first (NITRO Programming Manual, §5.6.1, note 2).
The video bench compares those writes on both panels over a scrolling
5 × 3 mosaic. Its grid stays anchored to the screen through clipping
and background wrap. Writes during column-zero prefetch still need
comparison with a physical DS.

Each engine keeps [live BG2 and BG3 origins](https://mgba-emu.github.io/gbatek/#internal-reference-point-registers).
At HBlank they advance by the signed PB and PD steps before DMA runs.
A reference write updates that axis immediately. Partial writes merge with
the programmed register. The next frame reloads both axes from those
registers. For [vertical mosaic](https://mgba-emu.github.io/gbatek/#lcd-io-mosaic-function),
the engine holds the first row's affine origin while the live position
keeps advancing. HBlank changes to PB and PD take effect at the next
step. A reference write replaces that axis in both positions. The video
bench checks changing steps across four-line blocks. This interaction
with mid-block writes still needs comparison with a physical DS.

[Ribbons](diagnostic/ribbons9.S) programs two repeated, fixed-destination
HBlank DMAs. On the upper LCD, DMA0 varies the X step over a 64-row
cycle. On the mirrored lower LCD, DMA1 replaces the X reference with a
quadratic curve. Both backgrounds wrap around a 128 × 128 direct-color
bitmap. The [pixel test](sim/ribbons.py) uses a closed-form position
for each row and checks both LCDs after four frames with memory stalls.

```sh
make build/machine/Vnds_machine build/ribbons.nds
python3 sim/ribbons.py build/machine/Vnds_machine build/ribbons.nds
```

Each sprite engine shares one RAM between its current scanline
and the one under construction. Within an affine object's destination
area, a sample outside its source image is transparent. It still carries
mosaic state for color and OBJ windows, just like a transparent texel.
The video bench compares a double-size 8 × 8 object to the equivalent
16 × 16 bitmap padded with transparent pixels on both engines.

Each engine samples [DISPCNT bit 23](https://mgba-emu.github.io/gbatek/#ds-video-bg-modes--control)
when it starts building the next row. Setting it reserves HBlank and
reduces the [sprite budget](https://wiki.dshack.org/wiki/General%20Hardware%20Restrictions)
from 2,124 to 1,530 cycles. Normal objects cost one cycle per pixel.
Affine objects cost ten setup cycles and two per destination pixel,
including double-size fields. Overlap and transparency do not refund time.
The model charges two cycles for a skipped entry or a horizontally clipped
field, plus the cost of its on-screen pixels. Negative X wraps at 512.
Exact clipping costs and mid-row control changes need hardware tests.
The engine prefetches the next OAM entry while drawing the current
object. After startup, setting bit 23 keeps the row's effective OAM and
tile reads inside the visible period. HBlank writes then affect the
following evaluation. The model does not restrict CPU access to OAM
or reproduce the exact tick of each access within a scanline.

The line buffer erases each pixel after scanout and forwards writes
when adjacent sprites overlap at the same destination. A register holds
the first pixel so prefetch can overlap the last two draws. The free clock
after a tile read latches its data alongside the prior pixel. Phase 1
uses the window result directly and saves the resolved color for palette
lookup in phase 5. This keeps tile decoding and extended palette addresses
on separate clock edges. Immediately
after reset the first display row has no sprites. Its evaluation of
row 1 still starts late to clear uninitialized RAM and can end early
under load. Normal scheduling includes the line 262 preload for row 0.

OAM fetches concurrent with a CPU write
consume the original entry. The rasterizer uses free edges for horizontal
neighbor reads so each rolling row has one read port and one write port.

[Geometry](rtl/nds_video_gx.sv) takes packed and direct commands through a
FIFO. It transforms vertices, clips convex polygons against six planes,
swaps lists at VBlank and feeds a scanline Z rasterizer. The
[FIFO bench](sim/geometry_fifo.cpp) checks forwarding into empty and
single-entry queues, pointer wrap, a full queue and pauses. The
[visibility test](rtl/nds_video_box.sv) runs all six faces of a bounding
box through the transform and clip stages without adding them to the
polygon list. Tests include a box that encloses the entire view volume
and one that intersects it without a corner inside.

The geometry dividers use the first free master clock after each bus
enable. A long pause allows just one internal step. Vertex projection
computes 16 bits in eight bus enables and the clipping ratio computes
24 bits in twelve. The triangle area reciprocal takes 13 enables for
25 bits. Its last bit feeds the list write on an enabled edge. These
operations retain the original one-bit shift and subtract datapaths.
The [video bench](sim/video.cpp) checks time to idle, polygon counts
and pauses for unclipped and clipped faces.

The [matrix unit](rtl/nds_video_matrix.sv) streams one word per enabled
cycle into an inactive slot. Each projection and texture matrix has
three slots so a saved matrix can survive repeated updates to the active
one. Position, direction and clip each alternate between two slots.
Reset selects identity matrices. Short loads supply the missing fourth
column from identity, independent of the previous slot contents.

Thirteen arrays request MLAB storage. Four 32 × 32 arrays hold projection,
texture and direction rows. Four 16 × 32 arrays hold position and clip
rows. Four more 16 × 32 arrays provide the transposed position copy and
multiply operand. Each of these twelve arrays has one clocked write and
one clocked read. The preceding bus enable fetches the next row or column.
At a matrix change, that read selects the first entries of the new slot.
A separate 64 × 32 array keeps one clocked write and an asynchronous
read so the CPU still sees the active slots on the same MMIO access.

The modelview stack keeps one position and one direction element per
word in a single-port 512 × 64 memory. Saving a modelview
slot takes 16 enabled cycles after command acceptance. Restoring it takes
16 cycles to read the pair and 16 to recompute the clip matrix. The
registers publish the new clip and direction matrices together. The
[stack test](sim/video_matrix.cpp) checks distinct position and direction
values, mode changes, short forms, saved slots under repeated updates,
stack errors, readback while busy and paused clocks. Reset retains stored
words. An interrupted save can leave a partly updated modelview slot.
Only restore a slot whose latest save completed.

GXSTAT bit 14 stays high from issue until the last pending PUSH or POP
completes, including time in the FIFO. STORE and RESTORE can keep the
matrix unit busy without moving the stack pointer. For packed commands
we treat PUSH as issued once all earlier parameters have arrived. This
boundary is a model assumption. See the [NITRO manual, section 6.2.16](https://www.scribd.com/document/52151943/NDS-NITRO-Programming-Manual-V1-44)
for the status flag and the [polling tests](sim/video.cpp) for queue
replacement, a full FIFO, clock stalls and reset.

The machine leaves at least one free master clock between bus enables.
On that edge the matrix unit registers the low 44 bits of each signed
product. It adds all four before discarding the 12 fractional bits.
This keeps the command latency and the carries into the integer part.
The arithmetic test covers negative values, overflow and fractional sums.
The synthesis check verifies four signed 32 × 32 multipliers.

[Lighting](rtl/nds_video_light.sv) transforms normal and light vectors and
combines up to four enabled lights with the active material and shininess
table. [Texture sampling](rtl/nds_video_texture.sv) uses VRAM banks
A–D and texture palettes in E–G. The tests cover all seven texture formats,
including both compressed descriptor halves. [Cube](diagnostic/cube.md) checks
the FIFO, six quads, two projections and their raw pixel coverage.

A polygon whose clipped vertices all project to one coordinate
can emit a single fragment. The geometry engine checks the smallest
vertex W against [DISP_1DOT_DEPTH](https://problemkaputt.de/gbatek.htm#ds3ddisplaycontrol)
in either depth mode. Bit 13 of POLYGON_ATTR bypasses that cutoff. The
first projected vertex supplies color, depth and texture coordinates.
A zero reciprocal in the existing triangle record marks this case.
The video bench checks the cutoff, both depth modes, a textured dot, a
quad that qualifies only at vertex four and a regular one-pixel triangle.

For a single-sided dot the geometry engine checks
[vertex winding](https://mgba-emu.github.io/gbatek/#ds-3d-polygon-definitions-by-vertices)
before rounding to whole pixels. The last triangle of the fan uses the
existing area multipliers with nine fractional bits per coordinate.
An exact projection needs only a nonzero signed area. For an inexact
projection the engine requires an absolute determinant of at least
8192 in those units so truncation cannot reverse the result. Clipped
dots, collinear vertices and ambiguous windings still require both
faces enabled. The bench checks both winding orders, a strip, unequal
W and an example where truncation alone would choose the wrong face.

A triangle with one repeated XYZW position and two distinct
screen positions draws a [line segment](https://mgba-emu.github.io/gbatek/#ds-3d-polygon-definitions-by-vertices)
even when both POLYGON_ATTR face bits are clear. A horizontal or vertical
segment occupies at least one pixel and bypasses the dot cutoff.
The existing edge tests select a one-pixel band. The triangle record
holds the reciprocal of the longer axis length so the same interpolator
can shade the segment. The bench checks all three repeated pairs, the
four face masks, sloped lines and a full-width color and depth gradient.
The first walk around the input face checks the three original XYZW
positions for equality. Coincident intersections during clipping cannot
turn an ordinary triangle into a line. If clipping leaves four vertices
for a segment, its fan emits just one span. The bench checks all six
clip planes, rejection at the far plane and opposite endpoints outside
the view. Segments remain unsmoothed. Endpoint coverage and
interpolation use the prototype's pixel-center convention.

Only banks E through G can drive the texture palette. The sampler
registers each expanded channel after palette selection and compressed
interpolation on the free edge. A pause holds that palette result.
Modulation and decal consume the saved channels on the original enabled
edge. The rasterizer latches the shaded source, destination and blend
controls together. It blends and writes the row once on the next free
edge, even during a pause. A test changes a toon entry at that boundary
and checks the colors on both sides of the change.

With DISP3DCNT bit 14 set, the [rear plane](https://mgba-emu.github.io/gbatek/#ds-3d-rear-plane)
reads color and one-bit alpha from texture slot 2 and depth and fog
from slot 3. CLEAR_COLOR still supplies the polygon ID. CLRIMAGE_OFFSET
at 0x04000356 scrolls the 256 × 256 image, independently of VIEWPORT.
The rasterizer samples the mode and offsets at the start of each row
it builds, two lines before display.

The idle texture port reads depth and color pairs on alternating enables
2 through 257. The rasterizer shifts the destination X coordinate to
handle odd offsets without an extra fetch. Row writes follow on enables
4 through 259, before the first depth test. Register clears still run
on enables 0 through 255. The video bench checks both wrap boundaries,
transparency, fog, foreground depth and switching back to a solid rear
plane. Exact behavior of mid-row register or VRAM changes is unverified.

[Polygon sorting](rtl/nds_video_fx_order.sv) keeps clipped fans together,
draws opaque groups first and supports automatic or manual translucent
ordering. The rasterizer applies depth and polygon-ID tests, translucent
blending, wireframe and shadow masks. Four rolling rows supply neighbors
for [edge marking and fog](rtl/nds_video_fx.sv). Reset invalidates all four
slots. On the first frame GX is transparent on lines 0 and 1 because
rendering starts with line 2. Unbuilt neighbors use the current rear-plane
ID and depth for edge comparisons. On the first free edge
after a center read, the depth selects both fog densities and the
interpolation fraction. A pause holds these values while the row port
reads the right neighbor. Edge marking and fog blending still finish on
phase 1 for BG0 and phase 5 for capture. Toon and highlight modes
use the programmable color table. Pixel tests drive the registers and
check raw colors, ordering, fog interpolation, silhouettes and shadows.

[Edge marking](https://mgba-emu.github.io/gbatek/#4000330h33fh---edge_color---edge-colors-07-w)
uses the original polygon's wireframe. For a fan of exactly two triangles
that projects to an axis-aligned rectangle, both halves use the same
four exterior sides. A transparent texel can expose the rear plane
without turning the internal diagonal into an edge. Narrow wireframes
retain side pixels even when the other triangle carries the closest
side. The video bench checks both windings of a textured cutout, edge
marking with and without antialiasing, and a narrow outline across a W
depth boundary. Other fan shapes still approximate edges per triangle.

For manually ordered shadow volumes, consecutive mask faces accumulate
coverage. Switching from rendering back to a mask starts a fresh group.
This boundary follows the polygon list even when the alpha test rejects
a render face or a face misses the current row. The video bench checks
two overlapping volumes on receivers at different depths in all three
cases. Exact DS stencil behavior on open volumes remains unverified.

[DISP3DCNT bit 4](https://mgba-emu.github.io/gbatek/#anti-aliasing)
smooths covered edges of opaque filled faces. Four shift/subtract stages
estimate coverage from the edge equation along the minor axis. The tightest
exterior edge wins at a corner. Internal fan diagonals have no effect.
A silhouette needs a deeper neighbor. Ignore deeper filled, opaque
neighbors with the same polygon ID so that a depth gradient along a
joined surface does not expose the rear. The rear plane itself still
qualifies even when the IDs match. This approximates a continuous
surface when different opaque objects reuse an ID. The tests cover
separate triangles, quads and strips with both windings and both depth
gradients. Opaque samples use the inactive
translucent ID field to store eligibility and a five-bit factor. One
1024 × 20 synchronous memory holds the previous RGBA pixel across the
four rows. Scanout applies the NITRO Table 6-20 blend before fog.
Transparent rear pixels affect only alpha, and marked outlines use
half coverage. The video bench checks both slope directions, 2D and
3D backgrounds, raw capture, textured faces and pauses.

This approximation keeps the original center tests and raster deadlines.
It omits partial pixels whose centers miss the triangle, hardware quirks
for dots, lines and wireframes, and shadow smoothing. The saved pixel
comes from the last successful write. Farther faces submitted after the
front face cannot fill behind it. Overlapping translucent faces and
fog on separate surfaces still need hardware comparison.

[SWAP_BUFFERS](https://problemkaputt.de/gbatek.htm#ds3ddisplaycontrol)
bit 1 selects Z (0) or W (1) for the next geometry list. A list retains
its mode when displayed for several frames. The
[texture pipeline](rtl/nds_video_texture.sv) computes the weighted
reciprocal W even for untextured polygons. In W mode two otherwise
unused projected Z fields hold the first vertex's 24-bit W and a flag
for varying depth. A dot uses the first vertex. Flat polygons keep their
exact depth. The list still uses 380 bits per triangle.

For varying W the divider recovers 24 bits from the reciprocal sum
and saturates at 0xffffff. The first step and nine intermediate steps
use free clock edges. Fourteen steps use enabled edges. The last bit
arrives at the same time as the texture color. A longer pause repeats
the same intermediate step. The same registers carry flat W and linear Z.

The [NITRO programming manual, section 6.2.5 and ClearDepth](https://www.scribd.com/document/52151943/NDS-NITRO-Programming-Manual-V1-44)
describes the depth buffer and its initial value. A clear value of
0x7fff expands to 0xffffff. Other clear values acquire nine low zero
bits. Fog uses the high 15 bits. Strict depth tests, edge marking and
antialiasing compare all 24 bits.

GX aligns the three reciprocal W values once per triangle. During the
25 area reciprocal iterations, it shifts each 16-bit mantissa right by
the difference from the smallest vertex exponent. A difference of 16
or more discards the entire mantissa. The texture sampler still uses
unit weight for the first vertex of a dot. Storing one five-bit exponent
per triangle saves ten bits per entry, leaving 380 bits of payload.

The [list controller](rtl/nds_video_list.sv) stores two lists in
[Bank B](backing.md#gx-list-traffic). Each accepts up to 2048 polygons
and 6144 vertices. A quad or clipped fan counts as one polygon, even
when its triangles cross the old 2048-slot boundary. The first visible
triangle reserves the whole polygon's vertex count. If either limit
would be exceeded, the renderer rejects the polygon and latches the
overflow flag. Once accepted, all visible members have room to finish.
A fan of N vertices produces at most N−2 triangles and gets charged at
least N−2 vertices, even when a strip reuses a pair. That bounds the
triangle count by 6144 and leaves it within the 13-bit slot address.

A pending `SWAP_BUFFERS` hands the list to the renderer at VBlank.
As [GBATEK describes for RAM_COUNT](https://mgba-emu.github.io/gbatek/#4000604h---ram_count---polygon-list--vertex-ram-count-register-r),
CPU reads retain the outgoing polygon and vertex counts for ten more
33.51 MHz cycles. Paused clocks do not advance this delay. Without
a pending swap, the counts remain live across VBlank.

The [sorter](rtl/nds_video_fx_order.sv) keeps one 38-bit record per
polygon, including its triangle range, row bounds, shadow and rectangle
flags. A copy and 19 stable radix passes order the front list by
translucency, bottom and top. Manual translucent groups share one key.
The opposite bank accepts new geometry throughout. Sorting G groups
takes 20 × (G + 2) user clocks, at most 41,000. The [order bench](sim/video_fx_order.cpp)
compares the result with a stable software sort while writing the other bank.

The [scanner](rtl/nds_video_scan.sv) skips groups outside the current
row, except shadow groups, whose stencil transitions must survive.
It emits fan members in order and marks the final triangle or an empty
row. The [cache](rtl/nds_video_cache.sv) holds 512 triangles and queues
32 references. Each slot records the latest ticket using it. A conflicting
load waits for that ticket to retire. A late row discards its remaining
references before the new row starts. Every VBlank restarts the scan,
including when the same front list repeats. External waits slow guest
time while the scanline budget still limits overdraw.

For projected triangles with a doubled area of at least 256, setup scales
the reciprocal numerator by 256. The list stores the scale bit alongside
the 25-bit reciprocal. The rasterizer shifts the product by eight more
bits to compensate. The extra precision reduces depth errors for sloped
surfaces that cover most of a panel. The video bench checks two such
surfaces one VTX_16 depth unit apart under three cyclic vertex orders.
It also checks the scale boundary and vertex counts for strips in which
a culled face contributes coordinates without consuming vertex RAM.

The [rasterizer](rtl/nds_video_raster.sv) evaluates three edge functions
at pixel centers. With [edge marking](https://mgba-emu.github.io/gbatek/#polygon-size)
enabled, opaque filled faces include sloping perimeter samples less than half a pixel outside along the minor axis. The hardware
uses the larger projected axis length as the limit in doubled edge units.
This approximates full-size polygon edges. Internal fan diagonals keep
the center rule. Added samples clamp interpolation weights to the face.
With AA on, the extra samples can fill a transparent rear pixel but cannot
replace a surface already present. The video bench projects a sloping
plane whose long edge meets two shorter ones. Rounding the middle vertex
leaves isolated rear pixels with center sampling. The bench checks the
unmarked image and both marked modes.

An increasing edge with a step below 512 and a deficit greater than 16,384
still misses after 31 steps, even allowing a 511-unit margin. The renderer
skips these 32 columns together. It can skip eight columns when an increasing
edge still misses eight columns ahead. It ends the span when a failed edge
cannot recover. All three weights use the same new X.
The rasterizer reads the first sorted triangle at line cycle 1. While
clearing the row, it can skip up to 255 leading triangles whose bounds
miss that row. The first possible hit waits for cycle 257, when setup
can sample the alpha test and texture controls as usual.
Each later miss costs an enable unless the current span can hide it.
Skipping misses brings visible faces forward. A register or VRAM write during the scanline
can therefore affect a different face even if the whole row finishes
on time. The timing of mid-row writes has not been verified on a DS.

In both depth modes each non-shadow face fetches the next triangle
during setup. The current span retains its end column, edge flags,
wireframe bit and fragment tags. Each draw enable can skip one
prefetched triangle that misses the row, including on the last dot
of a span. Shadow polygons and the final list entry always go through
setup. Two dots at the same X can issue two enables apart. The first
commits on the free edge after DRAW + 17, before the second reads the
row at DRAW + 18. Shadows keep their 17-enable wait and fetch so all
stencil writes finish before the next group.

For format-zero modulation and decal faces a right edge with
`dy >= abs(dx)` and positive `dy` can end a triangle span one sample earlier.
The edge test already compares the center's edge function with
`2*dy`. When the value is at most that large, the next center has
a nonpositive value. A center exactly on this right edge lies outside.
The current sample still receives all coverage and depth tests.
This edge test excludes dots, line segments and faces using the sampler.

Setup saves texture parameters, palette base, enable and shading
mode together in a 16-entry circular buffer. Each setup reaches the
texture address stage 15 enables later, just before its first bank
read. The descriptor, palette and shading stages retain their own
flags. A new setup can change any of these fields while the preceding
fragment is still in flight. One register stage keeps its original
texture coordinates through DRAW + 2. A pause holds both the cursor
and the pending setup bits.

In W mode the divider recovers depth from the interpolated reciprocal.
For a dot or a face with uniform depth it passes linear depth through
instead. Each pixel carries this choice alongside its divisor. Switching
modes at the next setup, even for an alpha-rejected face, cannot change
the last quotient bits of a pixel already in flight.
On any non-shadow face the next setup can arrive at DRAW + 1. The pipeline
keeps the depth mode and flat value through DRAW + 2. It also delays
the exponent so the divider sees the same scale on DRAW + 2 and
the free edge that consumes its upper bits.

The last allowed sample enters the pipeline on line cycle 2104. Its row
write commits on the free edge following cycle 2121, before the row can
return to scanout at 2124.

The [video bench](sim/video.cpp) places 20 full-width wedges ahead of a
final triangle. It checks every pixel on the first 24 rows, distinguishes
an exact deadline from a miss by one column and verifies all 2048 index
colors after rejecting triangle 2049. Four distinct triangles per cache
slot exercise aliases on the same row. Both format zero and disabled direct
texturing handle 505 leading misses, six full spans and 55 columns. The bench
also puts a visible span first, so no misses can overlap the clear.
That first span can hide 256 of the 505 misses. It leaves space for
56 columns after the six full spans, with column 57 reaching the late flag.
A list of 512 full-height two-column triangles with centered apexes
finishes on cycle 1280 in the empty upper half and 1792 in the lower
half. For 512 wedges with the apex at the upper left, three columns
give 32 late rows and four columns give 72. At three covered centers
per triangle, 512 setups and 1536 samples exceed the 1848 enables
available after clearing. The bench also checks 511 narrow wedges
with exact 45-degree ties followed by a 254- or 255-column span.
Same-X dot tests check a textured face both in front of and behind two
translucent dots that have yet to retire.

Four full layers of 64 × 64 textured quads use 96 triangles. All rows
finish on time, including the last five visible samples formerly lost
on row 56. A separate scene switches slot 1 from compressed texture
descriptors to direct color for a final sample on cycle 2104. Extending
the preceding span by one column blocks that sample and sets the late flag.
Both cases run with and without 97 off-row triangles between the spans.
A full list also tests a textured dot at index 509, a miss at 510 and
a contrasting dot at 511. The bench stalls the only draw of the first
dot and both enables of the final dot, then checks the two rows.
Adding a column earlier in the list loses the final sample.
Another pair of scenes issues 32 dots and 32 narrow spans in Z and W
mode. Seven materials alternate across ring wraps, including slot 1
as descriptor or direct data, changing palette bases and toon shading.

Two plain W scenes use modulation and decal. Each revisits 24 dots
four times at the same X with small depth changes and exact ties.
After those 96 draws, 86 overlapping spans alternate W exponents
while the first hides 18 off-row misses. The final 21 columns fit
exactly. A 22nd column sets the late flag.

Four W-buffered scenes with direct format selected and texturing
disabled fill all 1,848 enables after clear. One puts
74 off-row misses between 120-column spans. Another interleaves
off-screen dots with 123 visible dots. The third draws 87 wedges
followed by a green span. Each wedge reaches only X = 255 on the
first row. Seven 32-column skips, three eight-column skips and eight
single steps cut each wedge from 39 draw cycles to 18. The fourth
draws 92 overlapping 18-column spans before 99 green pixels.
Changing the W exponent tests the last depth samples of the first and
last layers. All four scenes check every pixel of the first row, pause
the sampler and distinguish the exact deadline from a one-enable overrun.
Separate scenes check both orders of a flat and a sloping face against
a common rear depth.

[Overload](diagnostic/overload9.S) exercises both limits from ARM9.
Its 2052 full-width wedges lose four triangles at submission. The 2048
stored wedges need more setup cycles than a row allows, even before
drawing. Run with `--trace` to see two late rows in the preceding frame's
vertical blank and 190 in the following frame. The final empty swap
checks that the earlier flags and queue entries are gone.

[Parquet](diagnostic/parquet9.S) fills both lists to the same hardware
limits of 2048 polygons and 6144 vertices. The lower LCD displays
2048 independent triangles captured into VRAM C. Each 8×6 cell splits
into two colors along a diagonal. The upper LCD displays the second
list directly. Each cell now contains a strip of two 4×6 quads,
requiring 4096 triangles in total. The guest checks both list counts,
the capture endpoints and the sticky overflow and late flags. A red
lower screen indicates failure.

The [checker](sim/parquet.py) evaluates pixel centers independently of
the renderer. It checks all 3072 colors and the per-frame counters in
simulation. The [session test](sim/session.cpp) repeats the guest over
AXI, checks both halves of all 6144 triangles and follows four FV56
commits through the three slots. It compares all 98,304 pixels of
frame four to the checked machine image.

Run `python3 sim/parquet.py --fv56 frame.ppm` on a raw
512×192 RGB24 capture from a kit to verify both LCDs after the fourth
frame. The raw picture alone carries no per-frame counters.

The [video bench](sim/video.cpp) also draws 2046 quads and two
eight-vertex clipped polygons. The first fan crosses slot 4096. All
4104 triangles must arrive in order, and a third fan must produce no
writes. A separate list has room for another polygon but only four
vertices. The same eight-vertex shape must again be rejected intact.

Clipping, projection, perspective, depth, lighting and color use fixed-point
approximations. Each row keeps 24 depth bits. Projected Z and the
decal tolerance still use 15-bit units. Normalizing the vertex reciprocals
loses precision for large W ratios. Hardware rounding still needs
comparison. The bench checks opposite Z and W ordering, a textured
depth boundary, saturation and a flat W = 3584 plane with a two-unit
margin in the clear register. It compares both draw orders at a
separation of one W unit, at an exact tie and across a sloping face
within one fog interval. Accurate memory contention and textured shadows
need further comparison.

## Regatta

![Native panels with the two sprite budgets](../../.github/regatta.png)

[Regatta](diagnostic/regatta9.S) draws the same four lanes of seven
sailboats on both panels. Hold **A** to reverse the wind. The pennants
flutter every eight VBlanks. Each lane uses 21 normal 64 × 32 objects
for hulls and sails, then seven more for pennants. The upper LCD
shows all 28 flags. With HBlank reserved on the lower LCD, the first
lane has 186 cycles left for flags. Each prior lane costs 56 more
cycles in skipped objects. The visible flag counts from top to bottom
are 3, 2, 1 and 0. The [pixel test](sim/regatta.py) reverses the wind
and checks both native panels against the finished boat silhouettes.

```sh
make build/machine/Vnds_machine build/regatta.nds
python3 sim/regatta.py build/machine/Vnds_machine build/regatta.nds
```

## Kites

![Native upper strips and lower magnifier](../../.github/kites.png)

[Kites](diagnostic/kites9.S) submits 16 triangles as four paper kites.
ARM9 swaps the list once, then captures the top 64 lines of raw GX four
times. It stores three strips in LCDC bank A. The first uses pixel
centers, the second enables antialiasing and the third adds edge marking.
The fourth capture repeats the second in bank C. At x=28 and 29, y=11,
ARM9 compares the pair of captured pixels in every strip with constants.
A mismatch leaves the lower screen red. On success it maps C to engine B
and displays the second kite at four times its original size. The
[runner](sim/kites.py) computes every expected pixel from the vertices,
ink and paper colors, including the magnified crop. These values test the
model's coverage estimate. A physical DS may round edge pixels differently.

## DE25 integration

The [DE25 memory budget](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/misteross/boards/de25nano/dreamcast/README.md#L435)
is 358 M20Ks before shell use. The DS has 656 KiB of VRAM alone. Main RAM,
WRAM, BIOS, card, save and firmware are external interfaces here.
The [Bank B bridge](backing.md) and [host loader](loader.md) connect
these ports to the [DE25 session](../../boards/de25nano/nds/README.md).
Its [64-byte register port](../../boards/de25nano/nds/README.md#host-registers)
controls the loader, clock seed, input and pause. A second 64-byte port
uses the FES window controller to grant and reclaim capture memory.
The session publishes paired panel frames and stereo samples there.
The [native producer](../../boards/de25nano/producers/build_nds_package.py)
uses the standard computer mailbox with a separate loader interface.
The [first hardware run](../../boards/de25nano/nds/README.md#first-hardware-run)
covered launch, pen input and EEPROM persistence. Sustained memory
bandwidth and migration to
[fes.core 2.0 and format 6](https://github.com/fes-system/fes/blob/main/docs/adr/0016-unified-core-abi-and-declarative-slots.md)
remain open. The distribution pin needs a timed, sealed package and
hardware acceptance.
