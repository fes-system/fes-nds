# Two-processor interrupt and DMA probe

Run `make build/probe.nds` in `cores/fes-nds`. Both assembly files include
[`diagnostic/probe_shift.inc`](probe_shift.inc) relative to this directory.
When building by hand, assemble `probe9.S` and `probe7.S` and link their
`.text` sections at `0x02000000` and `0x03800000`, respectively, then use
`image.py` unchanged. The ARM9 section includes 128 consecutive little-endian
words starting at `0x91ed0000`. Its section offset `0xc000` puts that block
at file offset `0x10000`. The last byte of the same 4 KiB page is
`0xa9`. The next page starts with `0x55`.

This fixture uses the ordinary direct-entry bootstrap and no vendor BIOS.
The ARM7 low vector page is read-only. For this probe only, before running
either processor, copy the **second ARM7 instruction** (`bx r10`, encoded
as `0xe12fff1a`) from backing offset `0x400004` to `0x430018`. This places
the guest's own branch at ARM7 vector `0x18`. ARM9 installs its own low
vector through ITCM and checks a mirror and a separate DTCM word.
It then moves DTCM under ITCM at `0x4000`. It reads `0x22` from ITCM,
switches ITCM into load mode, writes `0x33` there and checks the original
DTCM word is still visible. Restoring normal mode exposes `0x33` again.
At `0x02014200` it places an ARM NOP in main RAM and maps DTCM over
that word in load mode. SWP must read the NOP and write `0x55` to
DTCM. The next instruction sets the source register to `0x66`. Seeing
`0x55` instead would indicate a stale fetch from the swap address.
The guest checks both memories and restores the DTCM mapping before
using the interrupt stacks.
A six-instruction routine at ITCM address `0x100` starts a 128-word DMA1
fill at `0x02012000` and increments a private DTCM counter to 32. The
runner counts accepted writes to that range while the ARM9 PC is in the
loop. It requires multiple overlapping writes even with memory stalls.

ARM9 then switches from ARM to Thumb at the end of physical ITCM.
Four additions span the mirror boundary at 0x8000. The first call
returns 15. A byte write at 0x0002 changes the last immediate from
8 to 16. The second call must return 23. The simulator checks that
the eight additions together spend 16 enabled ticks in this core,
including fetch and execution.

Both programs enable timer 0 and VBlank interrupts. ARM7 enters HALT and
ARM9 waits through CP15. The first instruction after waking requires the
timer interrupt handler to have run. Each handler checks its banked SP,
CPSR and SPSR, uses the IRQ stack, acknowledges IF and returns with
`subs pc,lr,#4`. Mainline code checks the original SP, LR and system mode
after VBlank.

ARM9 then copies a short ARM and Thumb routine to VRAM A in LCDC mode.
An ARM swap replaces one word, then Thumb code polls DISPSTAT until a
second timer interrupt. The handler checks that it interrupted Thumb code
in the video window. The caller verifies the old and new words and the
VBlank interrupt enable bit.

ARM9 uses repeated one-word card DMA to copy the block into main RAM at
`0x02011000`, waits for the transfer-complete interrupt, and checks all
128 words and the zero after them. ARM9 disables the card IRQ, issues
a four-byte B7 read at `0x10fff` and polls for DRQ. The returned word
must be `0xed0000a9`. Its last three bytes come from the start of the
page. This catches alignment down, overrun into the next page, and
premature DRQ when the first backing word arrives.

It assigns VRAM C to ARM7 as work RAM
and sends the buffer address by IPC. ARM7 copies eight words into private
RAM at `0x03801000` with immediate DMA and checks them after the DMA
interrupt. It also writes `0x55cc7fa5` to `0x06000000` and uses two byte
stores to change it to `0x553680a5`. After checking that word it sends the
transformed first DMA word back. ARM9 verifies the reply, reclaims C in
LCDC mode and checks that a byte store at `0x06840000` leaves the word
unchanged.

After the IRQ stack and return checks, ARM9 derives the physical TCM
sizes from CP15 c0,c0,2 using 512 bytes shifted by each size field.
It checks 16 KiB of data and 32 KiB of code, then reads back the restored
c9 mappings for the 16 KiB DTCM at `0x03000000` and the 32 MiB ITCM
window. Reading the CPU ID with MRC to R15 must replace NZCV with
`0100` and continue at the next instruction.

With interrupts disabled, both CPUs check results and all four NZCV flags
after shifts of `0x80000001`. The count comes from a register. Counts
`0x100` and `0x120` rotate by zero and 32, so both keep the value but
only the latter copies the sign bit into carry. The final cases pass carry
directly from a shift to ADCS, SBCS or RRX.

After one frame, read these two little-endian main RAM words. Require both
success signatures and no undefined instruction or unmapped access.

| CPU | Guest address | Backing offset | Success | Failure prefix |
| --- | --- | --- | --- | --- |
| ARM9 | `0x02010000` | `0x10000` | `0x39534150` | `0xbad90000` |
| ARM7 | `0x02010004` | `0x10004` | `0x37534150` | `0xbad70000` |

A small value shows the last stage reached. An explicit failure ORs the
stage into the prefix. Stage `0xff` means the IRQ handler rejected its
entry state or found no enabled pending source.

| Stage | ARM9 | ARM7 |
| --- | --- | --- |
| 1 | ITCM and DTCM | HALT and timer |
| 2 | Wait for interrupt and timer | IPC request |
| 3 | Card DMA and IRQ | Private RAM DMA, IRQ and VRAM byte stores |
| 4 | Card payload | VBlank and return state |
| 5 | IPC response and LCDC readback | |
| 6 | VBlank and return state | |
| 7 | LCDC fetch, swap and Thumb IRQ return | |
| 8 | Thumb stream across the ITCM mirror and code patch | |
| 9 | Physical TCM sizes and restored c9 mappings | |
| `0x0a` | MRC to NZCV | |
| `0x10–12` | LSL by 31, 32, 33 | Same |
| `0x13–15` | LSR by 31, 32, 33 | Same |
| `0x16–17` | ASR by 255, 256 | Same |
| `0x18–1a` | ROR by 255, 256, 288 | Same |
| `0x1b–1e` | ADCS carry, SBCS borrow, ADCS overflow, RRX | Same |

Both CPUs publish `0x10` on entry to the shared checks. A failure reports
the exact case in the low byte. ARM7 reports `0xbad70017` for ASR by 256.
