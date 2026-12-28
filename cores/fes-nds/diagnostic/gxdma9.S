@ SPDX-License-Identifier: GPL-3.0-or-later
@ A pending swap blocks the geometry engine until the next VBlank.
@ Use the FIFO count during this interval to measure one DMA burst.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    ldr r0, =0x820f
    str r0, [r8, #0x304]
    mov r0, #0x10000
    str r0, [r8]
    add r1, r8, #0x1000
    str r0, [r1]
    mov r5, #0x05000000
    mov r0, #31                  @ red until every check passes
    str r0, [r5]
    str r0, [r5, #0x400]

    mov r0, #0
    str r0, [r8, #0x540]         @ SWAP_BUFFERS
    mov r1, #120
prime:
    str r0, [r8, #0x480]         @ direct COLOR
    subs r1, #1
    bne prime
    ldr r2, [r8, #0x600]         @ GXSTAT
    mov r2, r2, lsr #16
    and r2, #255
    cmp r2, #116
    blo stop
    cmp r2, #120
    bhi stop

    mov r0, #0x100
    str r0, [r8, #0x214]         @ clear DMA0 IF
    mov r0, #0x20                @ alternate packed COLOR and its parameter
    str r0, [r8, #0xe0]
    add r0, r8, #0xe0            @ DMA0FILL
    str r0, [r8, #0xb0]
    add r0, r8, #0x400           @ GXFIFO
    str r0, [r8, #0xb4]
    ldr r0, =0xfd400072          @ 114 fixed words, geometry trigger, IRQ
    str r0, [r8, #0xb8]

midframe:
    ldrh r1, [r8, #6]
    cmp r1, #96
    blo midframe
    cmp r1, #192
    bhs stop
    ldr r1, [r8, #0x600]
    tst r1, #0x02000000          @ no longer less than half full
    bne stop
    mov r1, r1, lsr #16
    and r1, #255
    sub r1, r2
    cmp r1, #56                  @ 112 words, two per queue entry
    bne stop
    ldr r1, [r8, #0xb8]
    tst r1, #0x80000000          @ still armed for the two-word tail
    beq stop
    ldr r1, [r8, #0x214]
    tst r1, #0x100
    bne stop
drain:
    ldr r1, [r8, #0xb8]
    tst r1, #0x80000000
    bne drain
    ldr r1, [r8, #0x214]
    tst r1, #0x100               @ IRQ once the tail reaches GXFIFO
    beq stop
    ldr r1, [r8, #0x600]
    tst r1, #0x08000000
    bne drain
    mov r0, #0x3e0
    str r0, [r5]
    str r0, [r5, #0x400]
stop:
    b stop
