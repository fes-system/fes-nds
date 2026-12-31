# DS user logic for DE25

[nds_session](nds_session.sv) connects the original DS machine to the
FPGA-side LPDDR4 AXI port and the shared FES capture path. The session
tests use two modeled memories. The [board diagnostic](#board-diagnostic)
places the session in the FES HPS-first design for Platform Designer.
The [native package](#native-package) adds the producer, timing checks
and sealed archive for the Linux runtime.

## Board diagnostic

[prepare.py](prepare.py) starts from FES managed scanout with the shared
Linux DMA and capture window. The [component](fes_de25_nds.sv) runs the DS
and both ends of the window bridge at 100 MHz. The scanner uses 74.25 MHz
and the I²S clock comes from an audio PLL fed directly by CLOCK1_50. The
Bank B controller keeps its own calibration and reset sequence. A fabric
reset withdraws the capture grant without resetting the DRAM PHY.

| Lightweight offset | Span in bytes | Consumer |
| --- | ---: | --- |
| 0x10200 | 256 | FES scanout guard |
| 0x10300 | 32 | FES computer mailbox transport |
| 0x10400 | 64 | FES HPS window control |
| 0x10800 | 64 | DS loader and input (`fes.fabric.de25-nds-loader` 1.0) |

The standard FES computer mailbox owns execution hold, keyboard,
two controller snapshots and session display. The loader owns image
upload, guest launch, local inputs and stopped readback. The standalone
test uses a simulated HPS bridge. The [runtime integration](https://github.com/fes-system/fes/pull/1388)
provides the DS loader, media handling and persistent storage.

The host must initialize the guest storage before RUN, grant capture
memory, read complete FV56 frames and prepare scanout buffers. The
existing CPU HDMI viewport is 960×720. Preserving both panel aspect
ratios requires a DS presentation layout in the host.

From the family root, exercise project staging without running Quartus.
Use a new output directory and a clean full FES checkout. The board top,
pins, constraints, Bank B memory system and audio PLL come from FES's own
scripts. The build tools still ask for the locked vendor archive. This
also runs negative tests against the top, pin assignments and constraints.

```sh
python3 -B boards/de25nano/nds/prepare.py --scratch --fes "$FES_ROOT" \
  --vendor-archive "$FES_DE25_VENDOR_ARCHIVE" --output "$OUTPUT"
```

For pushed commits, run the following in `$FES_ROOT/sources/misteross`.
Use a fresh `RESULTS` directory. Only pool hosts with the pinned archive
are eligible. The worker verifies both checkouts and uses Quartus Pro 26.3.

```sh
set -e
fes=$(git rev-parse HEAD)
nds=$(git -C "$NDS_ROOT" rev-parse HEAD)
worker=$(git -C "$NDS_ROOT" show "$nds:boards/de25nano/nds/pool_fit.py")
python3 scripts/quartus_jobs.py remote --edition pro --host auto --commit "$fes" \
  --needs-vendor de25 --label nds-board-graph --cap-minutes 90 --fetch "$RESULTS" -- \
  python3 -B -c "$worker" "$fes" "$nds" board
```

[generate.py](generate.py) checks the selected sources, Bank B parameters,
generated reset constraints, HDMI inputs, Linux DMA and the
[elaborated graph](graph.py). Keep the returned logs and receipts local.
The default generation stage stops before placement. Once the graph
checks pass, the same worker can compile the full diagnostic. Reuse
the variables above with a new results directory.

```sh
python3 scripts/quartus_jobs.py remote --edition pro --host auto --commit "$fes" \
  --needs-vendor de25 --label nds-board-fit --cap-minutes 300 --fetch "$FIT_RESULTS" -- \
  python3 -B -c "$worker" "$fes" "$nds" board-fit
```

The fit rechecks the generated project before and after compilation.
It uses the FES DE25 machine timing and signoff report reader without
carrying over any physical input reviews. A timing miss or an unreviewed
signoff finding fails the job. The result directory holds diagnostic
reports and receipts only. A successful fit still needs a production
build, independent validation, sealing and kit acceptance.

After a completed fit the diagnostic runs three read-only STA queries on
a copy of the project. Look for the `setup_paths-`, `bridge_reset-` and
`audio_clocks-` reports in the returned directory. These show failing
setup paths and arrival points, the four FIFO reset chains and their
loads, and the I2S clocks and paths. A missing query fails the job.
The standard timing check still runs against the original project.
None of these observations can approve a finding for packaging.

## Native package

The [family recipe](../../../fes/core.toml) selects the DE25 computer
producer and Quartus Pro 26.3. Assemble the family into the pinned FES
checkout using [native_core.py](https://github.com/fes-system/fes/blob/main/docs/native-core-repos.md#assembly)
before selecting `fes.nds` for `de25-nano`. The standalone diagnostic
cannot supply the package build ID. The producer uses the assembled
revision, original family commit, recorded inputs and fitter seed, checks
the generated project before and after compilation and exports the
HPS-first Linux core phase. The format-2 package contains no guest card,
BIOS or firmware. The host supplies the selected card at launch.

The diagnostic on family `56c76c7` with FES `7ce2b4b67` passed all 111
reported numerical timing checks at seed 1. The lowest setup slack was
0.006 ns on the 100 MHz clock. It used 40,799 ALMs, 351 M20Ks and 62 DSP
blocks. Eleven groups of Design Assistant findings remain in the raw
report. The package build must repeat timing and run all source-bound
reviews on its own fitted database, including the four FIFO reset chains,
the Bank B calibration path, stereo clocks and the shared scanout. Kit
acceptance requires the resulting sealed artifact and verified restore.

### First hardware run

The first sealed development build used family `0521abd` and FES
`6b230b34f87` (assembly `85366913c7`). Quartus Pro 26.3 passed 111
numerical checks with 0.101 ns setup slack at 100 MHz. The full board
used 39,840 ALMs, 351 M20Ks and 62 DSPs. The archive SHA-256 was
`25ac6d34edd58145a3d1775b2a43ca3c7992d27cfa196aa326855ec84e7b0069`.

On DE25 with [runtime ec8c5c9bc8](https://github.com/fes-system/fes/pull/1388),
all six raw FV56 captures matched the simulated images. Beacon scored
with A and the pen, then reset with B. The EEPROM program wrote a
64 KiB backup, stopped and read it on the next launch. All three
sessions returned to idle. The original software and MENU were restored
and verified. This run covers those revisions and those two original
cards. It leaves physical video and audio output, performance and
commercial game compatibility open. Rebuild and qualify the exact
distribution pin separately.

## Running a session

1. Reset both endpoints of the Bank B connection with `axi_reset` and
   the HPS bridge with `window_reset_n` low. Use `reset` for later guest
   resets. Keep the 100 MHz user clock running through holds and stalls.
2. Wait for memory calibration, assert `memory_ready` and use the register
   port below to drive the [stopped host loader](../../../cores/fes-nds/loader.md).
   Set the clock seed and initial input state before RUN. The host
   validates and stages RAM, card, boot records and any private files
   before issuing RUN. The memory layout is in [backing.md](../../../cores/fes-nds/backing.md).
3. Use the [window registers](#capture-memory) to publish the FES HPS memory
   grant while the guest is stopped. Wait for the synchronized grant and
   release the mailbox execution hold before issuing RUN. The guest waits for capture reset release. The clock accumulator
   schedules 67,027,964 master enables per 100 million user clocks.
   It stores the phase minus 32,972,036. A nonnegative value enables
   the next step. The board bench checks every enable against an
   unsigned accumulator that wraps at 100 million.
   The external `pause` input and the host pause bit each freeze guest time
   while the two memory ports keep draining.
   Firmware misses and GX list waits can delay guest execution.
   The backing port, sorter and row prefetch run on the user clock.
4. STOP resets the processors. A mailbox hold during execution also
   stops the machine. Releasing it alone cannot resume a stopped guest. Wait for both `drained` and `window_idle`
   before releasing the grant, changing its base or starting another
   session. Read the save region while stopped. The host owns persistence.
   Keep the grant stable up to and including the last write response.

## Capture memory

The session instantiates the shared FES DE25 HPS window controller. Its
`window_*` Avalon slave is independent of the DS loader. Both sides of the
controller use the same free-running clock. The HPS bridge reset must also
reset the controller and capture path through `window_reset_n`.

1. Read the identity and version at offsets `00` and `04`. Expect
   `44325748` and `00010000`. Wait for status `6` at `08` (held and drained).
2. Write the low and high base words at `10` and `14`, the 256 MiB span at
   `18`, and the low and high words of a nonzero generation at `1c` and
   `20`. Use the grant from the runtime. Its base must be 4 KiB aligned
   and the whole range must fit below 4 GiB.
3. Write `1` to `0c` to grant. Confirm status `7` and bit 2 at **DS** offset
   `2c`. Keep both the base and generation fixed. RUN starts a six-clock
   hold covering the controller's held and grant synchronizers. If CLEAR
   succeeds during that transition, the CPUs and capture stay stopped.
   Even an immediate replacement grant cannot resume the old guest.
   Issue STOP and reload before RUN.
4. Pause retains ownership. After STOP, wait for both held and drained
   (status bits 2 and 1). Read fault details at `24` if status bit 3 is set.
   Write `2` to `0c` to clear the grant and fault record. Wait for status
   `6` and for bit 2 at DS offset `2c` to clear before reuse.

Losing the bridge reset epoch revokes the grant. A running session without
a grant cannot advance. Issue STOP, wait for both ports to drain and stage
the guest again before publishing a fresh grant. Check the loader's memory
fault before using any save. An interrupted frame is unusable.

## Host registers

[nds_host_port](nds_host_port.sv) exposes one 64-byte Avalon-MM slave in
the user clock domain. The offsets below are hexadecimal byte addresses
relative to the slave at lightweight bridge offset `0x10800` in the
board design.

| Offset | Access | Data |
| --- | --- | --- |
| `00–14` | Loader | ID, status, version (read) or command (write), card length, media type and upload progress, at the same offsets as the loader |
| `18` | RW | Aligned loader memory cursor, initially `40000000` |
| `1c` | RW | One loader memory word at the cursor |
| `20` | RW | Active-high keys in bits 0–11, lid closed in bit 12, pause in bit 13 |
| `24` | RW | Calibrated touch ADC X in bits 0–11, Y in bits 16–27, pen down in bit 31 |
| `28` | RW | Signed 12-bit microphone sample in bits 0–11 |
| `2c` | R | Bits 0–4 indicate Bank B drained, window idle, grant valid, running and memory fault |
| `30` | RW | Staged clock seed low word, packed BCD weekday, hour, minute and second from high to low |
| `34` | RW | Packed BCD year, month and day in bits 23–0. Writing commits both words |
| `38`, `3c` | R | Live ARM9 and ARM7 program counters sampled on separate reads |

Use one aligned 32-bit transfer at a time with burst count one. Hold the
request until accepted with `avs_waitrequest` low. Wait for the matching
read or write response. Code 0 means success and 2 means error. Write
full words to controls with reserved bits zero. Memory stores accept
nonempty byte masks. The key order matches the [runner](../../../README.md#scripted-controls).
The controls reset to zero. Write a valid local clock seed while stopped.
The low word reads the staging register, not the live serial RTC.

Holding M (USB HID usage 16) simulates blowing into the microphone without
recording host audio. The guest sees the [runner's](../../../cores/fes-nds/sim/machine.cpp)
noise sequence from the next guest audio sample. It advances even with M
released, freezes on pause or sleep and restarts on STOP or reset. Releasing
M restores the latest sample written at `28`. The register remains readable
and writable throughout. Bit 13 at `20` still means pause.

Set the cursor to a loader memory address in `40000000–7ffffffc`. Each
successful data transfer advances it by four bytes, including masked
stores. A host that issues only 32-bit writes fills unused bytes in
the last card word with `ff`. The loader discards those bytes. To complete
one word in multiple stores, set its address again.
After the final address the cursor reads `80000000` and further data
accesses fail until it is set again. The loader still enforces the valid
memory ranges, card upload order and stopped-state restrictions.
The host port decodes a full-word STOP write when it accepts the request.
The loader sees a dedicated stop signal on the next edge and suppresses
guest execution while outstanding memory transfers finish. A data store
through the cursor with the same value remains a memory write.
For example, set the cursor to `40010000` after stopping Probe. Two
successive data reads must return `39534150` and `37534150`.

Reset the upstream bridge together with the port on `reset` or `axi_reset`.
This drops pending register replies. A warm reset still requires Bank B
to drain. Check the loader's sticky error after STOP before exporting saves.

## Output

[nds_display](nds_display.sv) sends each eight-pixel pair of runs to
the shared raw capture writer in two beats. The top panel occupies
columns 0–255 and the touch panel columns 256–511. This produces a
512 × 192 FV56 frame with 1,600 bytes per row in the standard three
slots. Mapping a pointer back to the touch panel requires subtracting
256 from the native X coordinate after undoing any presentation scaling.
The ARM7 interface takes calibrated 12-bit ADC values.

The shared PCM2 writer samples the latest native stereo pair at 48 kHz.
Pause supplies silence. Both streams use the shared HPS window guard,
including response accounting during shutdown. The host and shell still
need to implement the window grant and recovery protocol.

## Board guest simulation

Run `make -C cores/fes-nds FES_ROOT="$FES_ROOT" board-guest` from the family
root to boot Beacon through the GP transport and loader. The harness
models both memories and a host blit. It compares the paired raw capture
with guest output, checks active scanout pixels and decodes I²S samples
on the audio pins. The separate `emif` test exercises calibration and
error handling with a simulated memory controller.

## Native driver simulation

Use a full FES checkout for this optional test, including libmister-runtime.
From the family root, set `OUTPUT` to a new directory and run

```sh
python3 -B boards/de25nano/nds/test_native.py "$FES_ROOT" cores/fes-nds "$OUTPUT"
```

The test drives the RTL through the FES GP, display and DE25 MMIO drivers.
The [original dual-CPU guest](sim/keys.S) reports inputs through shared
memory. ARM7 enables the microphone and reads SPI conversions while the
test holds M, pauses, updates the loader sample and releases M. It checks
the sequence again on the second boot.

HID L closes the lid while held. The keyboard and host port can each hold
it closed, and both must release it to open it. The session starts with
stale backing data and uses the
[streaming loader](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/libmister-runtime/src/native/de25_nds_stream.hpp) to initialize and
read back both images, including an unaligned card tail. The first boot
sleeps twice under HID L. The test checks a partial FV56 frame and silent
PCM2 blocks, wakes the machine and checks every pixel through frame commit.
During the second sleep it stops the guest with the lid still closed. A new
grant and boot with a saved cartridge image must start with neutral keys,
white panels and silence. The test also checks rejected identities, pause,
release and loss of the transport reset epoch.
It uses synthetic storage, a test descriptor and software memory models.

## Validation

From `cores/fes-nds`, `make test diagnostic synth` includes the following
checks with a FES checkout selected as described in the [root README](../../../README.md).

- [Display](../../../cores/fes-nds/sim/display.cpp) verifies RGB conversion,
  panel placement, memory bounds, interrupted-frame discard and recovery.
- [Loader](../../../cores/fes-nds/sim/loader.cpp) checks address ranges,
  interrupted commands and bank ownership through reset and stop.
- [Host port](../../../cores/fes-nds/sim/host_port.cpp) injects loader
  stalls, late errors, invalid offsets, reserved bits and interrupted transfers.
- [Session](../../../cores/fes-nds/sim/session.cpp) stages five original test
  images through the host interface. The memory models insert waits,
  independent address and data acceptance and delayed responses. Probe
  must return both pass words. Before the final Save launch, the bench
  fills Bank B with stale bytes. It writes and reads back the complete RAM,
  BIOS, firmware, EEPROM and card regions through the host registers. The
  card ends with three bytes. The byte beyond it and the RAM hole must
  remain unchanged. Save must publish two green panels, program exactly
  two EEPROM pages and return the entire EEPROM through the host after STOP. Cube must
  rotate across three frames. Its third FV56 slot is compared pixel by
  pixel against the direct simulator's third raw capture after RGB565
  conversion and panel rearrangement. Panels must show A and pen followed
  by X alone after host input changes. Beacon taps a target through the DS
  registers and checks the guest score, touch packet, PCM2 sample checksums,
  leading silence and stereo hit. All five guests must publish FV56 and
  PCM2 descriptors and drain both memory ports. The same test exercises
  invalid grants, CLEAR and replacement racing RUN, attempted changes during pause and
  execution, a bridge reset with a stalled write and a second grant.

## Quartus synthesis

[resources.py](resources.py) stages the selected user logic in a new
directory and runs synthesis only for A5EB013BB23BE4SCS. It uses the FES
DE25 tool lock and lease. The input manifest binds the copied sources.
Use a full FES checkout and a new output directory on a configured build
host. Set `QUARTUS_ROOTDIR` to the locked installation. For local,
uncommitted sources run the following from `$FES_ROOT/sources/misteross`.

```sh
python3 scripts/quartus_jobs.py run --stay --edition pro --cap-minutes 40 -- \
  python3 "$NDS_ROOT/boards/de25nano/nds/resources.py" --fes "$FES_ROOT" --output "$OUTPUT"
```

Inspect `output_files/nds_session.syn.rpt` for synthesis estimates. The
100 MHz clock is an input requirement. Fit, timing, power, package sealing
and kit tests need the complete shell and board design.

## Internal placement and timing experiment

The optional `--internal-fit` argument adds a placement, routing and timing
trial for the session alone. Yosys enumerates the RTL ports. Quartus assigns
a real clock input and treats the other ports as virtual I/O. The trial
keeps the 10 ns user clock, derives clock uncertainty and uses zero external
delay for the virtual data paths. This can reveal block memory pressure and
long internal paths before integrating the board.

For local work on uncommitted sources, add `--internal-fit` to the Python
command above and set the lease cap to 150 minutes. Use the same tool lock,
a new output directory and Yosys on PATH. The tool records the sources and
project inputs in `sources.sha256`. Inspect the utilization by entity in
`output_files/nds_session.fit.rpt` and the timing rows in
`output_files/nds_session.sta.summary`. Failed placement or negative slack
fails the experiment. The script never invokes the assembler or creates a
programming file. A successful internal run leaves all board signoff gates
open, including real clock, reset, memory interfaces, I/O and timing.

On timing failure the tool spends up to ten additional minutes within
the lease to collect [setup paths](setup_paths.tcl). The tab-separated
`output_files/nds_session.setup_paths.rpt` lists negative slack for up to
4,096 endpoints per setup corner, one path per destination. This sample
helps find other slow units when the standard report shows ten bits of
one word. For a retimed path, look up its data row in
`output_files/nds_session.setup_points.rpt`. The first path is row 1 and
numbering continues across corners. Each row there gives one named arrival
point in traversal order with its type and location. Use the standard STA
report for the total failing count. The trial still fails.

The original fitter reached its one-hour limit after a 37 minute, 49 second
routing stage and before producing a final database. The internal trial now
allows up to 30 minutes for synthesis, 90 minutes for the fitter including
finalization and 30 minutes for timing analysis. The 100 MHz clock and
nonnegative slack requirement apply throughout.

### Pushed revisions on the FES pool

Run from `$FES_ROOT/sources/misteross` with both heads pushed. Set `NDS_ROOT`
to this family checkout and `RESULTS` to a new directory in an existing
local parent. The dispatcher checks out FES and runs the helper from the
selected DS commit under the same lease.

```sh
set -e
fes=$(git rev-parse HEAD)
nds=$(git -C "$NDS_ROOT" rev-parse HEAD)
worker=$(git -C "$NDS_ROOT" show "$nds:boards/de25nano/nds/pool_fit.py")
python3 scripts/quartus_jobs.py remote --edition pro --host auto --commit "$fes" \
  --label nds-internal-fit --cap-minutes 180 --fetch "$RESULTS" -- \
  python3 -B -c "$worker" "$fes" "$nds"
```

The helper verifies both clean checkouts, checks the staged files against
the manifest after a successful trial and uses Yosys on PATH or the
verified FES toolchain cache. It installs nothing. The cap includes queue
time. On normal completion, including a failed timing check, `--fetch`
copies the revisions, Yosys version, job exit code, available source
manifest, summaries and gzipped reports from `{run}/package`. A hard timeout
or cancellation can interrupt collection. These are internal trial reports.

### Reading the placement report

The first internal placement with the narrow matrix stack used every
M20K on the device. Nine short arrays occupied 13 of those blocks for
12,144 bits of data. They now request MLAB storage. This leaves the large
memories, including the 512 × 64 stack, eligible for block RAM. The choice
trades some logic area for memory capacity and preserves the same read,
write and collision behavior.

| Arrays | Logical bits | M20Ks in the initial placement |
| --- | ---: | ---: |
| Clipper vertex queue | 2,800 | 5 |
| Two IPC queues | 1,024 | 2 |
| Two background row caches | 4,096 | 2 |
| Display FIFO | 128 | 1 |
| Polygon order | 2,048 | 1 |
| Lighting table | 1,024 | 1 |
| Wireless baseband registers | 1,024 | 1 |

Use the RAM Summary in the synthesis report to check the inferred types.
Check the physical block counts in the fitter's Resource Usage Summary
and RAM allocation reports. The synthesis bit count alone cannot show
how many blocks remain for the shell.

With those nine arrays moved, placement at `90073465fd` used 44,081 ALMs
and 345 M20Ks. That measurement predates the register port. Two engine
palettes occupied eight blocks, four rolling raster rows used eight more,
and sprite attributes occupied four. The revised engines share each
palette read port across CPU and pixel reads and request MLABs for the
four sprite attribute arrays. Earlier fits split each raster row between
a 40-bit M20K and ten bits of MLAB storage.

The four shallow raster rows use MLABs. The two 2048-polygon lists
live in Bank B. A 512-entry triangle cache uses ten M20Ks at 40 bits
per block. The two polygon banks and sort scratch each need four M20Ks
at ten bits per block. Verify the actual packing on each board fit.

The DS board component requests MLABs for the shared PCM2 writer's
64 × 128-bit buffer. The full board at `8629e2f` used 42,589 ALMs and
all 358 M20Ks, including four for this buffer. That fit missed 100 MHz
setup by 0.016 ns. The amplifier can shift either sample into the low six bits,
so the capture path must keep all 16 bits per channel. The component
test checks that staging changes only the RAM hint. The standalone
session uses the original shared source.

With antialiasing at `24496bd` and FES `6b230b34f87`, a full DE25 fit
used 42,918 ALMs, 355 M20Ks and 58 DSPs. The 100 MHz setup slack was
+0.245 ns with zero TNS. One placement advisory on the tick comparator
prevented package export. That build predates the backup page buffer.

The full board also needs the Bank B, scanout and host bridge memories.
On the first board trial Quartus implemented the Wi-Fi banks and GX
command queue in registers. After placing those in M20Ks and MLABs
respectively, the automatic allocator moved the cache, matrix stack and
polygon groups into registers instead. Keep these assignments explicit.

The first 512-entry sorter put the two group arrays in a generate
loop. The board synthesis at `3c1f6dc` reported 38,163 dedicated
registers in the sorter despite the MLAB attributes. Moving the arrays
and their read ports to module scope at `7b497fd` restored inference.
For these two revisions, isolated Quartus Pro 26.3 synthesis on
A5EB013BB23BE4SCS at 100 MHz gave the following estimates.

| Sorter | ALMs | Registers | Inferred simple dual-port MLAB arrays |
| --- | ---: | ---: | --- |
| Generated arrays | 16,858 | 38,163 | 512 × 9 |
| Module-level arrays | 1,825 | 275 | 512 × 9 and two 512 × 37 |

Check the synthesis RAM summary when changing this module. The Yosys
memory checks passed on both versions. The radix sorter uses three synchronous M20K banks.
Its 38-bit group record carries the triangle range and rectangle bit
through every pass. Only the front list can supply cache misses.

| Storage | Depth × width | Instances | Requested memory |
| --- | ---: | ---: | --- |
| Backing cache | 512 × 145 | 1 | M20K |
| GX triangle cache | 512 × 380 | 1 | M20K |
| GX cache tags and tickets | 512 × 25 | 1 | MLAB |
| GX row queue | 32 × 20 | 1 | MLAB |
| Wi-Fi RAM | 2048 × 16 | 2 | M20K |
| GX command queue | 256 × 40 | 1 | MLAB |
| Modelview stack | 512 × 64 | 1 | MLAB |
| Polygon groups and scratch | 2048 × 38 | 3 | M20K |
| Texture material ring | 16 × 46 | 1 | MLAB |
| Raster rows | 256 × 59 | 4 | MLAB |
| Antialiasing background samples | 1024 × 20 | 1 | M20K |
| Backup chip page buffer | 256 × 8 | 1 | MLAB |
| Palette | 256 × 32 | 2 | MLAB |

The cache writes the low row on the AXI read response. The next clock
writes the high row and reads back the low row through the synchronous
read port. The bridge holds both halves during a paused reply and through
idle cycles between ARM9 fetches. The next guest can read either half on
the first bus tick if the set and tag match. A firmware miss, another
AXI transaction or reset invalidates the sample. Masked writes still
wait for the AXI response before updating the resident bytes.

The stack alternates reads and writes. List writers use the bank
opposite the reader. A palette collision selects the saved old word,
and the queue forwards an incoming command on a collision.
`make synth` checks the requested memory types, dimensions and synchronous
ports. Check actual mapping in the full board reports on every build.
