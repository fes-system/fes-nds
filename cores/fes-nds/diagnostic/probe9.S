@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 guest-side interrupt, TCM, card DMA and IPC checks.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    ldr r4, =0x02010000
    mov r5, sp
    mov r6, lr
    mov r7, #0                     @ IRQ sources observed by the handler
    mov r8, #0x04000000
    ldr r9, =0x03003f80            @ bootstrap IRQ stack
    ldr r10, =irq9
    mov r12, #1
    str r12, [r4]

    @ Move vectors to ITCM. Read the vector back through its 32 KiB alias.
    mrc p15, 0, r0, c1, c0, 0
    bic r0, #0x2000
    mcr p15, 0, r0, c1, c0, 0
    mov r1, #0
    ldr r0, vector
    str r0, [r1, #0x18]
    mov r1, #0x8000
    ldr r2, [r1, #0x18]
    cmp r0, r2
    bne fail9
    mov r1, #0x03000000           @ DTCM independent of ITCM and main RAM
    str r10, [r1]
    ldr r2, [r1]
    cmp r2, r10
    bne fail9

    @ Map DTCM underneath a different ITCM word. The code and
    @ literals stay in main RAM, and interrupts remain masked.
    mov r1, #0x4000
    mov r0, #0x22
    str r0, [r1]
    mrc p15, 0, r11, c9, c1, 0
    orr r0, r1, #0x0a
    mcr p15, 0, r0, c9, c1, 0
    ldr r2, [r1]                  @ data load sees ITCM
    cmp r2, #0x22
    bne fail9
    mrc p15, 0, r3, c1, c0, 0
    orr r0, r3, #0x80000          @ ITCM load mode
    mcr p15, 0, r0, c1, c0, 0
    mov r0, #0x33
    str r0, [r1]                  @ still stores to ITCM
    ldr r2, [r1]                  @ data load now sees DTCM
    cmp r2, r10
    bne fail9
    mcr p15, 0, r3, c1, c0, 0
    ldr r2, [r1]
    cmp r2, #0x33
    bne fail9
    mcr p15, 0, r11, c9, c1, 0

    @ In DTCM load mode SWP reads main RAM but writes privately. If the
    @ reservation survives that write, the next fetch sees a NOP instead
    @ of the MOV immediately after SWP.
    ldr r1, =0x02014200
    ldr r0, =0xe1a00000          @ mov r0, r0
    str r0, [r1]
    ldr r0, =0x0201400a
    mcr p15, 0, r0, c9, c1, 0
    orr r0, r3, #0x20000
    mcr p15, 0, r0, c1, c0, 0
    mov r0, #0x55
    swp r2, r0, [r1]
    mov r0, #0x66
    cmp r0, #0x66
    bne fail9
    ldr r0, =0xe1a00000
    cmp r2, r0
    bne fail9
    mcr p15, 0, r3, c1, c0, 0
    ldr r0, [r1]
    cmp r0, #0x55
    bne fail9
    mcr p15, 0, r11, c9, c1, 0
    ldr r0, [r1]
    cmp r0, r2
    bne fail9

    @ Start a main RAM fill from ITCM and increment a DTCM counter.
    @ The bench observes actual overlap on the PC and memory pins.
    adr r0, local_code
    mov r1, #0x100
    mov r2, #6
copy_local:
    ldr r3, [r0], #4
    str r3, [r1], #4
    subs r2, #1
    bne copy_local
    ldr r0, =0x02010000
    str r0, [r8, #0xbc]
    ldr r0, =0x02012000
    str r0, [r8, #0xc0]
    ldr r0, =0x85000080           @ DMA1 fixed source, 128 words
    mov r1, #0x03000000
    mov r3, #0x100
    adr r11, local_return
    bx r3
local_code:
    str r0, [r8, #0xc4]
increment:
    add r2, #1
    str r2, [r1, #4]
    cmp r2, #32
    bne increment
    bx r11
local_return:
    ldr r0, [r1, #4]
    cmp r0, #32
    bne fail9
    ldr r1, =0x02012000
    ldr r0, [r1, #508]
    cmp r0, #1
    bne fail9

    @ Change instruction sets at the physical ITCM wrap. Run the same
    @ stream again after patching its last add through the low alias.
    mov r12, #8
    str r12, [r4]
    adr r0, stream_code
    mov r3, #0x8000
    sub r2, r3, #3                @ Thumb entry at 0x7ffc
    sub r3, r3, #8
    ldmia r0, {r0, r1, r7, r11}
    stmia r3, {r0, r1, r7, r11}
    mov r7, #0
    mov r0, #0
    adr r11, first_stream
    bx r3
stream_code:
    bx r2
    .thumb
    adds r0, #1
    adds r0, #2
    adds r0, #4
    adds r0, #8
    bx r11
    .align 2
    .arm
first_stream:
    cmp r0, #15
    bne fail9
    mov r1, #0
    mov r0, #16
    strb r0, [r1, #2]             @ adds r0, #16 at 0x8002
    mov r0, #0
    adr r11, second_stream
    bx r3
second_stream:
    cmp r0, #23
    bne fail9

    mov r12, #2
    str r12, [r4]
    mov r0, #0x8000
    str r0, [r8, #0x184]          @ enable IPC FIFO
    mov r0, #8
    strh r0, [r8, #4]             @ VBlank IRQ
    ldr r0, =0x80009              @ gamecard, timer 0 and VBlank
    str r0, [r8, #0x210]
    mov r0, #1
    str r0, [r8, #0x208]
    ldr r0, =0x00c0f800
    str r0, [r8, #0x100]
    mcr p15, 0, r0, c7, c0, 4     @ wait for timer 0
    tst r7, #8
    beq fail9

    @ Fetch ARM and Thumb directly from LCDC, outside ITCM. The timer
    @ returns to the Thumb loop after an atomic swap on the same bank.
    mov r12, #7
    str r12, [r4]
    mov r0, #0x80
    str r0, [r8, #0x240]
    ldr r3, =0x06800000
    adr r0, video_code
    mov r1, r3
    mov r2, #(video_return - video_code) / 4
copy_video:
    ldr r11, [r0], #4
    str r11, [r1], #4
    subs r2, #1
    bne copy_video
    add r2, r3, #0x100
    mov r0, #0x55
    str r0, [r2]
    mov r1, #0xaa
    adr r11, video_return
    bic r7, #8
    ldr r0, =0x00c0fc00
    str r0, [r8, #0x100]
    bx r3
video_code:
    swp r0, r1, [r2]
    ldr r1, [r2]
    mov r2, #8
    add r3, pc, #1
    bx r3
.thumb
video_poll:
    mov r3, r8
    ldr r3, [r3, #4]
    tst r7, r2
    beq video_poll
    bx r11
.balign 4
.arm
video_return:
    cmp r0, #0x55
    cmpeq r1, #0xaa
    bne fail9
    tst r3, #8                    @ DISPSTAT VBlank IRQ enable
    beq fail9

    mov r12, #3
    str r12, [r4]
    ldr r0, =0x04100010
    str r0, [r8, #0xb0]
    ldr r11, =0x02011000
    str r11, [r8, #0xb4]
    ldr r0, =0xaf000001           @ DMA0, fixed card port, repeat one word per DRQ
    str r0, [r8, #0xb8]
    mov r0, #0xc000
    str r0, [r8, #0x1a0]
    ldr r0, =0x000100b7           @ B7 00 01 00 00 00 00 00
    str r0, [r8, #0x1a8]
    mov r0, #0
    str r0, [r8, #0x1ac]
    ldr r0, =0xa1000000           @ 512-byte block
    str r0, [r8, #0x1a4]
wait_card:
    tst r7, #0x80000
    beq wait_card
    mov r0, #0
    str r0, [r8, #0xb8]
    mov r12, #4
    str r12, [r4]
    mov r0, r11
    ldr r1, =0x91ed0000
    mov r2, #128
check_block:
    ldr r3, [r0], #4
    cmp r3, r1
    bne fail9
    add r1, #1
    subs r2, #1
    bne check_block
    ldr r3, [r0]                  @ one-past-end sentinel was initially zero
    cmp r3, #0
    bne fail9

    @ The plain B7 stream wraps inside a 4 KiB page. Read one byte
    @ from the end of the page and three from the start using PIO.
    mov r0, #0x8000
    str r0, [r8, #0x1a0]         @ disable completion IRQ
    ldr r0, =0x0f0100b7
    str r0, [r8, #0x1a8]
    mov r0, #0xff
    str r0, [r8, #0x1ac]         @ byte address 0x10fff
    ldr r0, =0xa7000000
    str r0, [r8, #0x1a4]
wait_wrap:
    ldr r0, [r8, #0x1a4]
    tst r0, #0x800000
    beq wait_wrap
    ldr r0, =0x04100010
    ldr r0, [r0]
    ldr r1, =0xed0000a9
    cmp r0, r1
    bne fail9

    mov r12, #5
    str r12, [r4]
    mov r0, #0x00820000
    str r0, [r8, #0x240]          @ assign VRAM C to ARM7
    str r11, [r8, #0x188]         @ request ARM7 copy of the first eight words
wait_reply:
    ldr r0, [r8, #0x184]
    tst r0, #0x100
    bne wait_reply
    ldr r0, =0x04100000
    ldr r0, [r0]
    ldr r1, =0xe1ed0000
    cmp r0, r1
    bne fail9
    mov r0, #0x00800000
    str r0, [r8, #0x240]          @ reclaim C in LCDC mode
    ldr r1, =0x06840000
    strb r0, [r1]                 @ ARM9 byte writes are ignored
    ldr r0, [r1]
    ldr r1, =0x553680a5
    cmp r0, r1
    bne fail9
    mov r12, #6
    str r12, [r4]
wait_blank:
    tst r7, #1
    beq wait_blank
    mov r0, #0
    str r0, [r8, #0x208]
    cmp r5, sp
    cmpeq r6, lr
    bne fail9
    mrs r0, cpsr
    and r0, #0xbf
    cmp r0, #0x1f
    bne fail9

    @ CP15 advertises physical TCM capacity separately from the mapped
    @ region sizes. Use both ID fields as register shifts of 512 bytes.
    mov r12, #9
    str r12, [r4]
    mrc p15, 0, r0, c0, c0, 2
    mov r2, #512
    mov r1, r0, lsr #18
    and r1, #15
    mov r3, r2, lsl r1
    cmp r3, #0x4000
    bne fail9
    mov r1, r0, lsr #6
    and r1, #15
    mov r3, r2, lsl r1
    cmp r3, #0x8000
    bne fail9
    mrc p15, 0, r0, c9, c1, 0
    ldr r1, =0x0300000a
    cmp r0, r1
    bne fail9
    mrc p15, 0, r0, c9, c1, 1
    cmp r0, #0x20
    bne fail9

    @ MRC to R15 copies the top nibble to NZCV. ARM's ID starts with 4.
    mov r12, #10
    str r12, [r4]
    msr cpsr_f, #0xb0000000
    mrc p15, 0, apsr_nzcv, c0, c0, 0
    mrs r1, cpsr
    mov r1, r1, lsr #28
    cmp r1, #4
    bne fail9

.include "diagnostic/probe_shift.inc"
    ldr r0, =0x39534150
    str r0, [r4]
done9:
    b done9

vector:
    bx r10
irq9:
    cmp sp, r9
    bne bad_irq9
    stmdb sp!, {r0-r2,lr}
    mrs r0, cpsr
    and r0, #0xbf
    cmp r0, #0x92
    bne bad_irq9
    mrs r0, spsr
    cmp r12, #7
    bne check_mode
    tst r0, #0x20                 @ interrupted Thumb in LCDC
    beq bad_irq9
    lsr r1, lr, #24
    cmp r1, #6
    bne bad_irq9
    bic r0, #0x20
check_mode:
    and r0, #0xbf
    cmp r0, #0x1f
    bne bad_irq9
    ldr r1, [r8, #0x214]
    ldr r2, [r8, #0x210]
    ands r1, r1, r2
    beq bad_irq9
    tst r1, #8
    movne r0, #0
    strne r0, [r8, #0x100]
    str r1, [r8, #0x214]
    orr r7, r7, r1
    ldmia sp!, {r0-r2,lr}
    subs pc, lr, #4
bad_irq9:
    mov r12, #0xff
bad_shift:
fail9:
    ldr r0, =0xbad90000
    orr r0, r0, r12
    str r0, [r4]
    b done9
.ltorg

@ image.py places this section at file offset 0x4000. The plain card
@ source block therefore starts at 0x10000, away from executable code.
.org 0xc000
.set index, 0
.rept 128
    .word 0x91ed0000 + index
    .set index, index + 1
.endr
@ Last byte of the same 4 KiB page, followed by a different word.
.org 0xcffc
    .word 0xa9443322
    .word 0x88776655
