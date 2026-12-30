@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    b reset
    .rept 7
    b halt
    .endr
reset:
    ldr r0, =0x02000204
    ldr r2, =0x39524459
wait9:
    ldr r1, [r0]
    cmp r1, r2
    bne wait9
    ldr r0, =0x04004800
    mov r1, #1
    strh r1, [r0, #2]
    mov r1, #512
    strh r1, [r0, #0x26]
    str r1, [r0, #4]          @ byte address of second sector
    mov r1, #17
    strh r1, [r0]
    mov r2, #0x02000000
    mov r3, #256
copy:
    ldrh r1, [r0, #0x30]
    strh r1, [r2], #2
    subs r3, #1
    bne copy
    ldr r1, [r0, #0x1c]
    tst r1, #4
    beq halt
    mov r1, #1
    str r1, [r2]
halt:
    b halt
