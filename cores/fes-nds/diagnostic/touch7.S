@ SPDX-License-Identifier: GPL-3.0-or-later
@ Beacon. ARM7 samples the physical inputs on request, and produces
@ one frame of quiet noise after each successful tap.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r4, =0x04000184              @ IPCFIFOCNT
    mov r0, #0x8000
    strh r0, [r4]
    ldr r7, =0x040004e0              @ noise channel 14
    ldr r0, =0x807f
    str r0, [r7, #0x20]             @ SOUNDCNT, master enabled
    mov r0, #0x200
    str r0, [r7, #0x24]             @ neutral DAC bias
    ldr r0, =0xfc00
    str r0, [r7, #8]
    ldr r8, =0x04000130
    ldr r1, =0x040001c0              @ SPICNT

poll:
    ldrh r0, [r4]
    tst r0, #0x100
    bne poll
    ldr r0, =0x04100000
    ldr r0, [r0]                     @ previous frame's hit
    cmp r0, #0
    ldrne r0, =0xe0400110            @ centered noise, 1/16 of full scale
    str r0, [r7]

    ldrh r5, [r8]                    @ KEYINPUT, active low
    mvn r5, r5
    and r5, #0xf3                    @ D-pad, A, B
    ldrh r0, [r8, #6]                @ EXTKEYIN
    tst r0, #0x40
    bne reply
    orr r5, #4

    ldr r0, =0x8a01                  @ touchscreen, 2 MHz, hold select
    strh r0, [r1]
    mov r0, #0xd0                    @ X
    bl transfer
    mov r0, #0
    bl transfer
    mov r6, r0, lsl #8
    mov r0, #0x90                    @ collect X low bits while requesting Y
    bl transfer
    orr r6, r0
    lsr r6, #3
    orr r5, r5, r6, lsl #8
    mov r0, #0
    bl transfer
    mov r6, r0, lsl #8
    ldr r0, =0x8201                  @ release select after the last byte
    strh r0, [r1]
    mov r0, #0
    bl transfer
    orr r6, r0
    lsr r6, #3
    orr r5, r5, r6, lsl #20
reply:
    str r5, [r4, #4]
    b poll

transfer:
    strh r0, [r1, #2]
busy:
    ldrh r2, [r1]
    tst r2, #0x80
    bne busy
    ldrh r0, [r1, #2]
    bx lr
.ltorg
