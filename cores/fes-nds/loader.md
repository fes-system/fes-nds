# Stopped-machine loader

[LaunchImage](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/libmister-runtime/src/native/de25_nds_stream.hpp) shares the [boot layout](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/libmister-runtime/src/native/de25_nds_image.hpp) with
the simulator. The caller supplies an immutable card file, save capacity
and optional system files. It reads the card in blocks up to 16 KiB and
writes every mapped range, including unused RAM and erased backup bytes.
It then reads the same ranges back, checks the loader cursor and confirms
that the image is complete. A failed stage must not be followed by RUN.
The caller owns the deadline, window grant, start, stop and persistent
save file. The [native driver test](../../boards/de25nano/nds/README.md#native-driver-simulation)
exercises this path using software models for both external memories.

[nds_loader](rtl/nds_loader.sv) wraps [nds_system](rtl/nds_system.sv). A
single 32-bit host port stages and verifies an image in FPGA-side LPDDR4
Bank B while both CPUs are held in reset. After launch the guest owns AXI.
Stop the machine to read back RAM or save data. Stopping resets both CPUs,
so a later launch starts a new session.

The host follows the single-word Avalon convention of the
[FES DE25 Dreamcast loader](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/misteross/boards/de25nano/dreamcast/fes_dreamcast_loader.sv).
The DS host port uses the generated FES fabric contract
`fes.fabric.de25-nds-loader` 1.0 at peripheral offset `0x10800`. Confirm
both the ID and version before any writes. Reading the version has no
command side effects. These registers grant no GP capability.

## Host contract

All signals use `clk`. The Avalon [host port](../../boards/de25nano/nds/nds_host_port.sv)
registers each accepted request as one of `host_read`, `host_write` or
`host_stop`. Only a full-word STOP write to offset `08` produces
`host_stop`. This lets the loader freeze the machine and inhibit new AXI
requests on the first request edge. The reply is still a write response.
For reads and writes supply an aligned byte address on `host_address` and write data on
`host_writedata`. Lane zero of `host_byteenable` selects the low byte.
Hold the request unchanged until a rising edge with `host_waitrequest` low.
A successful store has received its AXI write response at that edge.
The following cycle carries `host_error` and, for reads,
`host_readdatavalid` with `host_readdata`. Failed reads return all ones.
Use full-word control writes. Memory writes accept any nonempty subset of
in-range lanes. The last card word also accepts a full write with `ff`
padding as described below.

| Address | Access | Meaning |
| --- | --- | --- |
| `00` | R | ID `4e445331` (NDS1) |
| `04` | R | Bits 0 to 5 are memory ready, running, memory fault, loaded, drained and staging |
| `08` | R | Version `00010000` (major 1 in bits 31 to 16, minor 0 in bits 15 to 0) |
| `08` | W | `4c4f4144` (LOAD), `52554e21` (RUN!), `53544f50` (STOP) |
| `0c` | R/W | Card size in bytes, 512 to 536870912 inclusive |
| `10` | R/W | Bits 2 to 0 select the [save chip](rtl/nds_card_backup.sv), bit 3 selects supplied firmware. Write zero to the remaining bits. |
| `14` | R | Number of card bytes covered by completed words in the current load |

The data aperture adds `40000000` to a [Bank B byte offset](backing.md).
These are the only host windows. Unmapped and unaligned accesses fail.

| Host byte range | Contents |
| --- | --- |
| `40000000–40417fff` | Main RAM and both WRAM ranges |
| `40430000–40434fff` | ARM7 and ARM9 BIOS slots |
| `40800000` through the configured chip size | Save storage, up to 1 MiB |
| `40900000–4093ffff` | SPI firmware and user profile |
| `60000000` through the configured image size | Card, up to 512 MiB |

## Loading and readback

1. Reset both AXI endpoints with `axi_reset` at startup. Supply
   `memory_ready` synchronized to `clk` only after controller readiness
   and calibration. Wait for drained and ready. Configure card size and
   media, then write LOAD. Each configuration write cancels prior staging.
2. Validate the file as in [Image](sim/image.h). The host supplies the
   initialized RAM image including both executable ranges, the header,
   startup records and the original [bootstrap](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/libmister-runtime/src/native/de25_nds_bootstrap.S)
   at RAM offsets `3ff900` and `3ffa00`. Initialize unused RAM, BIOS,
   firmware and save bytes as required. LOAD does not erase memory.
   A successful write of lane 1 at host address `403ff800` sets the
   card ID size byte from the first boot record. A new LOAD clears
   the selection to the 8 MiB code. The byte count at `0c` continues
   to bound the actual upload and guest reads.
3. Upload the card in ascending aligned word order starting at `60000000`.
   Multiple byte masks may complete one word. The cursor advances only
   after every required lane has succeeded. For a partial final word,
   select only the valid lanes or write all four lanes with each unused
   high byte set to `ff`. For example, if the final word holds just the
   bytes `12 34`, write `ffff3412`. Only the two low bytes reach memory.
   Padding reads as `ff` and does not count toward progress. Other writes
   crossing the end of the card invalidate the upload. RAM and other
   regions can be staged in any order.
4. Verify the staged data by readback and check loaded before writing RUN!.
   The loader checks completion of the card and all four bytes of each
   bootstrap's first word and each copied header entry field (`3ffe24`,
   `3ffe34`). The host owns the full contents, lengths, entry validation
   and verification of any optional media. These four RAM words alone
   cannot prove that the copied executables are correct.
5. RUN! consumes the load and starts ARM9 at `027ff900` and ARM7 at
   `027ffa00`. Only register reads and STOP are available during execution.
   STOP acknowledges after AXI drains. Check the command response and
   status bit 2 before reading back the save. The runtime owns persistence
   outside the board.

## Reset and failure handling

Keep `clk` running through pauses, stalls and reset. Guest `ce` does not
gate the host or memory controller. For a warm reset assert `reset` for
at least one edge. Reset and loss of `memory_ready` revoke the launch and
staging state. A held valid address or write beat still completes, even
if the other write channel has already transferred. Wait for `drained`
before handing off the port. Only `axi_reset` shared with the controller
can abandon an AXI transaction.

On STOP, reset or calibration loss the backing port immediately withdraws
guest enables and blocks new requests. The registered `running` flag drops
on that edge. Both CPUs and the peripherals reset on the following edge,
even during a pause. Host PC reads return the reset vectors as soon as
`running` drops. A failed guest memory response inhibits execution
after the response edge. STOP completes only after reset and drain.

A withdrawn host transfer drains without returning a reply to the next
request. An interrupted upload, invalid staging write or failed AXI
response requires a new LOAD. Memory faults remain visible until LOAD
or reset. If a malformed read lacks its final beat, the controller must
supply that beat or both endpoints must reset.

STOP discards any page still held under chip select. After deselection,
a page write or erase is incomplete until the last byte is acknowledged.
STOP during that interval sets the sticky memory fault. A remaining write
timer alone is safe. A failed response during STOP or loss of calibration
during execution or outstanding traffic also sets the fault.

STOP returns a host error if the fault is set or memory is unavailable.
Restoring calibration leaves the fault set. Discard that session's save
export. A prefix of the operation may have reached RAM. Retain the last
successful host save and stage it again with the next LOAD.

## Standalone check

Run `make build/loader/Vnds_loader build/probe.nds` then
`build/loader/Vnds_loader build/probe.nds` in `cores/fes-nds`.
The [test](sim/loader.cpp) checks staging bounds, partial masks, padding
and AXI strobes for each final word length, early launch rejection,
canceled reads, split writes, response errors and
reset during the first guest instruction fetch. It interrupts later
instruction reads with calibration loss, a joint AXI reset and a response
error, checking both CPU addresses through reset. An ARM9 guest tests STOP
with a held, completed or interrupted page on EEPROM and flash. The bench
also checks flash erases, calibration loss during a split erase write and
failed writes during STOP. It stops during a guest
store, relaunches the [Probe](diagnostic/probe.md) after upload and
reads both success words through the host port. Its sparse AXI model
starts at zero, so it only uploads nonzero RAM words and the result slots.
A board host must initialize stale memory before launch. The bench uses
no vendor files and does not qualify board timing or a physical host link.
