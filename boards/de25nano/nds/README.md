# DS user logic for DE25

[nds_session](nds_session.sv) connects the original DS machine to the
FPGA-side LPDDR4 AXI port and the shared FES capture path. The current
boundary is a simulation top with two modeled memories. It needs a board
shell, clock and reset routing, calibrated physical memory, software to
drive the loader and inputs, and a package producer before use on a kit.

## Running a session

1. Reset both endpoints of the Bank B connection with `axi_reset` and
   the HPS bridge with `window_reset_n` low. Use `reset` for later guest
   resets. Keep the 100 MHz user clock running through holds and stalls.
2. Wait for memory calibration, assert `memory_ready` and follow the
   [stopped host loader](../../../cores/fes-nds/loader.md). The host
   validates and stages RAM, card, boot records and any private files
   before issuing RUN. The memory layout is in [backing.md](../../../cores/fes-nds/backing.md).
3. Supply a valid FES HPS memory grant with a 4 KiB aligned byte base.
   The guest waits for capture reset release. The clock accumulator
   schedules 67,027,964 master enables per 100 million user clocks.
   `pause` freezes guest time while the two memory ports keep draining.
   A firmware buffer miss can delay guest execution.
4. STOP resets the processors. Wait for both `drained` and `window_idle`
   before releasing the grant, changing its base or starting another
   session. Read the save region while stopped. The host owns persistence.
   Keep the grant stable up to and including the last write response.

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

## Validation

From `cores/fes-nds`, `make test diagnostic synth` includes the following
checks with a FES checkout selected as described in the [root README](../../../README.md).

- [Display](../../../cores/fes-nds/sim/display.cpp) verifies RGB conversion,
  panel placement, memory bounds, interrupted-frame discard and recovery.
- [Loader](../../../cores/fes-nds/sim/loader.cpp) checks address ranges,
  interrupted commands and bank ownership through reset and stop.
- [Session](../../../cores/fes-nds/sim/session.cpp) stages three original test
  images through the host interface. The memory models insert waits,
  independent address and data acceptance and delayed responses. Probe
  must return both pass words. Save must publish two green panels, write
  exactly two EEPROM pages and return those bytes after STOP. Cube must
  rotate across three frames. Its third FV56 slot is compared pixel by
  pixel against the direct simulator's third raw capture after RGB565
  conversion and panel rearrangement. All three guests must publish FV56
  and PCM2 descriptors and drain both memory ports.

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
command above and set the lease cap to 95 minutes. Use the same tool lock,
a new output directory and Yosys on PATH. The tool records the sources and
project inputs in `sources.sha256`. Inspect the utilization by entity in
`output_files/nds_session.fit.rpt` and the timing rows in
`output_files/nds_session.sta.summary`. Failed placement or negative slack
fails the experiment. The script never invokes the assembler or creates a
programming file. A successful internal run leaves all board signoff gates
open, including real clock, reset, memory interfaces, I/O and timing.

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
