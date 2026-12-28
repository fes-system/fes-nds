@ SPDX-License-Identifier: GPL-3.0-or-later
@ Exercise HALTCNT sleep, lid interrupt, timer and ARM9 heartbeat.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    mov r4, #0x04000000
    ldr r5, =0x02010000
    mov r6, #0x00400000            @ IE22, lid open
    mov r0, #0
    str r0, [r4, #0x208]           @ no IRQ delivery
    str r6, [r4, #0x210]
    str r6, [r4, #0x214]
    mov r0, #0x00800000
    str r0, [r4, #0x100]           @ timer 0, no prescale
    add r7, r4, #0x100
closed:
    ldrh r0, [r7, #0x36]
    tst r0, #0x80
    beq closed
    @ Enter sleep inside the visible raster, after some rows were sent.
scan:
    ldrh r0, [r4, #6]
    cmp r0, #24
    blo scan
    ldr r0, [r4, #0x214]
    tst r0, r6
    bne fail
    ldr r9, [r5]
    cmp r9, #0
    beq fail
    mov r0, #0xc0
    ldrh r8, [r7]
    strb r0, [r4, #0x301]
    ldrh r1, [r7]
    ldr r2, [r5]
    @ Only the instructions adjacent to the write may advance time.
    sub r1, r1, r8
    mov r1, r1, lsl #16
    cmp r1, #0x01000000
    bhs fail
    sub r2, r2, r9
    cmp r2, #32
    bhs fail
    ldrh r0, [r7, #0x36]
    tst r0, #0x80
    bne fail
    ldr r0, [r4, #0x214]
    tst r0, r6
    beq fail
    str r6, [r4, #0x214]
    mov r3, #256
delay:
    subs r3, #1
    bne delay
    ldr r0, [r4, #0x214]
    tst r0, r6                     @ acknowledged once, no level retrigger
    bne fail
    ldrh r0, [r7]
    cmp r0, r8
    beq fail
    ldr r0, [r5]
    sub r0, r0, r9
    cmp r0, #32
    blo fail
    mov r0, #1
    b reply
fail:
    mov r0, #2
reply:
    str r0, [r5, #4]
halt:
    b halt
