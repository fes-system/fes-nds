# DE25 external backing store

[nds_backing](rtl/nds_backing.sv) connects the machine's RAM, card, save,
firmware and GX ports to one AXI4 manager. [nds_system](rtl/nds_system.sv) wires
the clock enables and resets. The target is the
[DE25 FPGA-side LPDDR4 Bank B user port](https://github.com/fes-system/fes/blob/7808a5eaaa390a84a0fa2b84ccb3dcf6d18dbc6f/sources/misteross/boards/de25nano/mister_shell/fes_mister_lpddr_board.v#L65).
The shell supplies the controller, calibration, loader and clock.

## Byte addresses

| Bank B range | Contents |
| --- | --- |
| `00000000–007fffff` | [Machine backing offsets](README.md#backing-store), including WRAM and BIOS |
| `00800000–008fffff` | Save bytes, with chip size and write protection handled by the card |
| `00900000–0093ffff` | Optional 256 KiB read-only SPI firmware |
| `00a00000–00afffff` | Private GX lists, two banks of 8192 × 64 bytes |
| `20000000–3fffffff` | Plain card image, up to 512 MiB |

Load the guest RAM, boot records, save and any ROM or firmware while the
machine is held in reset and the bridge has drained. Supply the actual card
byte length on `rom_bytes` and keep it stable during the run. A card
word starting beyond the image returns `ffffffff` without any AXI access.
When a final word contains one to three bytes, the bridge retains them
and returns `ff` in each missing lane on either a cache hit or a refill.
The card assembles unaligned reads from these padded words. Reserve the
image extent rounded up to 32 bytes for the final line fetch. Set
`firmware_present` only with a full image.
Other Bank B clients must leave these regions alone during execution.

## Transfers and cache

The machine completes a RAM word, card word or save byte at a rising edge
with `bus_ce && valid && ready` on that port. Hold each request until its
transfer. The bridge arbitrates round-robin after each completion. RAM and
card addresses must be word-aligned. RAM strobe bit 0 selects the low byte.
Zero strobes request a read.

An 8 KiB direct-mapped cache holds 256 clean 32-byte lines across all three
ports. Its 512 × 145 synchronous RAM stores each line in two 16-byte rows
with matching 17-bit tags. The bridge stores the low row on the AXI read
response. On the next clock it writes the high row and synchronously reads
the low row of the same set. Both ports use the refill address even if a
new requester has arrived. The high data stays in the existing neighbour
register, so either half is ready for the first bus slot after the reply.
Reset invalidates both rows even between those clocks. A successful
write response updates only the selected bytes of the addressed row on
a hit. Write misses leave the cache untouched.

The set is address bits 12:5 XOR the concatenation of bit 29 and bits
23:17, with bits 16:13 also folded into the upper nibble. Sixteen
512-byte streams spaced 8 KiB apart can occupy all 256 sets at once.
The tag still holds bits 29:13, so matching both set and tag checks
the entire physical line address.

For RAM the bridge reconstructs the low line address from the registered
set and tag. It compares the result directly with the RAM address in
parallel with choosing between RAM, card and save requests. A hit can
acknowledge a transfer only if RAM wins the slot, the selected row is
valid and the required half is available.

The bridge samples a candidate row on the intervening master clock and
checks the set, tag and half again at acceptance. A hot read retains that
row while fetching its neighbour so consecutive words can cross byte 16
without losing a bus slot. If a new arbitration winner hits the same set
but needs a half that has yet to be sampled, it waits one more lookup.
The grant stays in place and the bridge issues no extra AXI transaction.

Sampled rows stay valid across idle clocks and while a completed read
waits for its bus enable. An ARM9 execute tick can
immediately precede a bus tick, leaving no intervening clock to sample
the next fetch address. A matching read can then complete on that bus
tick. A conflicting tag in the sampled set can also start a miss one
lookup earlier. The normal arbitration, tag and half checks still apply.
Reset, a firmware miss or a new guest miss invalidates the sample.
A firmware miss during the deposit still lets both rows reach the cache.
The next guest access needs a lookup clock in that case. A write always
waits for its AXI response.

Firmware has its own 32-byte buffer because the SPI byte port cannot wait
locally. A miss pauses the entire guest through `firmware_ready`. Keep the
bridge and AXI clock running during that pause. The bridge can fetch a
firmware line while holding a completed guest reply. The SPI address can
also change during command assembly, so a partially assembled address may
cause a refill.

## GX list traffic

The [triangle transfer port](rtl/nds_video_transfer.sv) runs on the
user clock. It holds each beat until `gx_valid && gx_ready`, independently
of guest time. Each triangle occupies two little-endian 32-byte beats.
Bit 14 of the beat index selects the list, bits 13:1 select the
triangle, and bit 0 selects its half. The [polygon and vertex
limits](README.md) bound each list to at most 6144 triangles.
The second beat has 124 payload bits and 132 zero bits. The reader
starts at an even beat and follows each first response with its odd
neighbour on the next clock. The bridge reads them in one transaction
and accepts consecutive responses. Both writes still have their own
response and use all 32 byte enables. This area needs no preload. An empty front list
after reset and a write barrier at swap prevent reads of stale entries.
The equal numerical offset of an FV56 capture in HPS memory refers to
a different physical bank.

The backing port alternates between competing GX and guest requests.
GX bypasses the guest cache. Reads that hit can complete during a GX
transfer. A guest miss or store reserves its turn on the bus enable,
keeping its address, write data and sampled row until it completes.
A held guest reply leaves AXI available for GX and firmware fetches.

The machine can wait for an available write slot or for the next sorted
triangle. The wait freezes guest time, including audio, timers and LCD.
The scanner and transfer port keep running. A simultaneous store and
empty raster queue allow reads until the raster has its next entry.
VBlank invalidates queued references and drains both beats of an
outstanding read without refilling the new frame. A write in progress
finishes both beats.

## AXI and reset

Use one clock, a fixed ID, 30-bit byte addresses, 256-bit data, 32 byte
strobes, INCR bursts and size 5. GX reads start on a 64-byte boundary
with `ARLEN=1`. Every other transaction is a single aligned beat with
length zero. Wire both two-bit response fields and `RLAST` from the
controller. The bridge holds AW and W independently through backpressure.
Only one transaction can be outstanding, so a subsequent read cannot pass
a pending write.

* Assert `axi_reset` at startup and when resetting both AXI endpoints.
  It abandons outstanding traffic. The loader keeps `running` low and
  `backing_reset` high through calibration, controller readiness and loading.
* For guest restart the loader asserts the backing port's `reset` for at
  least one rising edge and clears its registered run bit. This clears
  cache validity and guest replies. A launched write still completes, even
  if only its address or data had been accepted. Read replies are discarded.
  Keep `reset` high and wait for `drained` before changing the memory owner
  or contents. Pausing `ce` alone can leave a completed reply pending.
* A non-OKAY response or early or missing `RLAST` sets sticky `fault`
  (`memory_fault` on the system). A fault prevents completion of the
  transaction. A malformed read still needs its last beat to drain.
  A guest reset clears the bridge fault. The loader independently latches
  the failing response even when STOP already holds the guest in reset.
  If the controller never responds, recovery requires resetting both ends.

## Verification

Run `make build/backing/Vnds_backing && build/backing/Vnds_backing` in
`cores/fes-nds`. The [standalone test](sim/backing.cpp) uses two sparse
software memories and checks masked writes, colliding tags, a hot instruction
stream, fetches after idle gaps, card bounds, simultaneous firmware and
RAM requests, independent AXI stalls, half changes during arbitration,
reset between fill rows or write handshakes, errors and 24,576 seeded
mixed guest transfers. Half of those run alongside GX traffic. The test
checks the address and both responses of each GX burst, including
consecutive beats, stalls, reset between beats and malformed responses.
After an immediate or paused refill it reads eight RAM
words in eight consecutive clocks, starting in the opposite half. It also
checks the first slot for a trimmed card word and a save byte, and changes
the arbitration winner during a refill. The cache and bridge have no
dependency on generated EMIF files.

The [loader test](sim/loader.cpp) stops a running ARM9 program between
GX beats and checks the final response during drain. The [board session
test](sim/session.cpp) checks both banks with Cube and Parquet and
compares the display output. These functional checks do not measure real-time
throughput or establish board timing.

## DSi memory bring-up

The original dual-CPU `dsimem.nds` diagnostic uses the DS direct-entry
bootstrap with unit code 3. It starts with 4 MiB mirrored, then ARM9 selects
16 MiB via SCFG_EXT9 bits 14–15. The first quarter stays at offset zero.
The upper three quarters occupy Bank B offsets 0x01400000–0x01ffffff.
The 0x0c and 0x0d guest windows mirror the expanded map. The three 256 KiB new WRAM banks occupy consecutive backing ranges starting
at 0x00440000, 0x00480000 and 0x004c0000. MBK1–5 select the owner and
logical slot for each physical block. ARM9 writes the slot bytes. ARM7
controls each byte's write protection through MBK9. MBK6–8 are local to
each CPU. Smaller image sizes mirror within the configured address window.
Overlapping windows use A, B, C priority. DSP allocations are invisible to
the CPUs. The machine has no DSP execution path.

After accepting the unit-code word for a DSi diagnostic, the stopped loader
clears all three new WRAM banks and the upper 12 MiB of main RAM. Each AXI
write covers 32 bytes. The next host data transfer waits for completion.
A failed write latches a memory fault and blocks RUN. The original DS path
uses the host-staged legacy RAM image.

The dual-CPU diagnostic checks all four main RAM quarters and exchanges data
through WRAM-A. ARM9 checks the initial contents of every B/C bank, writes
distinct markers and assigns each to ARM7. ARM7 reads the markers through
its own windows and locks the slot registers. ARM9 verifies protection before
signalling success on both screens. The board bench independently poisons
and checks every byte of the extended backing before starting the CPUs.

This direct-entry path has no firmware reset or NAND boot sequence.

### Firmware reset bring-up

The machine simulation target `build/firmware-reset/Vnds_machine` enables
the firmware-reset configuration. The two processors start at their reset
vectors. ARM7 and ARM9 see separate 64 KiB boot ROMs. ARM7 can retire either
upper half or select the legacy ROM through the set-once SCFG_ROM bits.
The external read port serves byte-addressed eMMC in this configuration.

Run the simulation with a private system directory containing the legacy
and DSi BIOS files, DSi flash and NAND. The runner opens NAND read-only and
excludes its optional 64-byte metadata footer from addressable storage.
The firmware trace stops on a processor exception or its clock budget.
Neither termination is a successful menu boot.

Build the original GPL-3.0-or-later ROMs with `make dsi-reset-roms`.
Pass `--reset-pair build/reset9.rom build/emmc7.rom` after the system
directory. Each file is 64 KiB and has its own vector table. ARM9 enables
16 MiB and signals ARM7. ARM7 reads NAND sector one using CMD17 and
copies it to RAM. ARM9 computes the sector checksum and signals completion.
The runner independently verifies the sector bytes, checksum and handshakes
while injecting backpressure. Card initialization, identification,
multiblock transfers, IRQ delivery, board-side staging and authenticated
next-stage launch remain open.

For the signed-descriptor simulation, build the ARM9 image with an ARM
bare-metal GCC toolchain (including newlib) and the BearSSL 0.6 source tree:

```sh
python3 diagnostic/build_auth9.py --bearssl /path/to/bearssl-0.6 \
    --modulus /path/to/trusted-modulus.bin --output build/auth9.rom
build/firmware-reset/Vnds_machine /path/to/media --auth-pair build/auth9.rom build/emmc7.rom
```

The modulus is an independent build input, 128 bytes big-endian with
public exponent 65537. ARM7 reads the 40-byte firmware prefix over SPI.
ARM9 verifies the signed message and the descriptor digest covering that
prefix. On rejection the simulator exits with status 4 after the 256
halfword reads of the descriptor. On acceptance ARM7 stages the two bounded
NAND extents in separate RAM buffers and halts. Stage decryption, both
plaintext digest checks and transfer of control are still outstanding.
A test signed with a development key exercises this path in simulation.
Retail boot requires an independently authenticated retail public key.

To reproduce the test with fresh original media and a temporary OpenSSL
signing key, run the following command inside the Verilator lease after
building the simulator and ARM7 image:

```sh
python3 diagnostic/test_auth_pair.py /path/to/bearssl-0.6 \
    build/firmware-reset/Vnds_machine build/emmc7.rom
```
