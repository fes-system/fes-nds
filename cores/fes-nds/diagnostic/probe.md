# Two-processor interrupt and DMA probe

Build `probe9.S` and `probe7.S` like the panel programs. Link their
`.text` sections at `0x02000000` and `0x03800000`, respectively, then use
`image.py` unchanged. The ARM9 section includes 128 consecutive little-endian
words starting at `0x91ed0000`. Its section offset `0xc000` puts that block
at file offset `0x10000`.

This fixture uses the ordinary direct-entry bootstrap and no vendor BIOS.
The ARM7 low vector page is read-only. For this probe only, before running
either processor, copy the **second ARM7 instruction** (`bx r10`, encoded
as `0xe12fff1a`) from backing offset `0x400004` to `0x430018`. This places
the guest's own branch at ARM7 vector `0x18`. ARM9 installs its own low
vector through ITCM and checks a mirror and a separate DTCM word.
A six-instruction routine at ITCM address `0x100` starts a 128-word DMA1
fill at `0x02012000` and increments a private DTCM counter to 32. The
runner counts accepted writes to that range while the ARM9 PC is in the
loop. It requires multiple overlapping writes even with memory stalls.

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
128 words and the zero after them. It sends the buffer address by IPC.
ARM7 copies eight words into private RAM at `0x03801000` with immediate DMA,
checks them after the DMA interrupt, and sends the transformed first word
back. ARM9 requires that response before it reports success.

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
| 3 | Card DMA and IRQ | Private RAM DMA and IRQ |
| 4 | Card payload | VBlank and return state |
| 5 | IPC response | |
| 6 | VBlank and return state | |
| 7 | LCDC fetch, swap and Thumb IRQ return | |
