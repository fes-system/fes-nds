@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.cpu arm946e-s
.arm
.section .text.reset,"ax"
.global _start
_start:
    b reset
    .rept 7
    b halt
    .endr
reset:
    ldr sp, =0x0207f000
    ldr r0, =0x04004008
    mov r1, #0x8000
    str r1, [r0]
    ldr r4, =0x02000200
    ldr r0, =0x39524459
    str r0, [r4, #4]
wait_header:
    ldr r0, [r4, #16]
    cmp r0, #1
    bne wait_header
    ldr r0, =0x02000000
    add r1, r0, #0x300
    bl verify_descriptor
    cmp r0, #1
    movne r0, #2
    str r0, [r4, #20]
    bne halt
wait_staged:
    ldr r0, [r4]
    cmp r0, #1
    bne wait_staged
    ldr r0, =0x53544744
    str r0, [r4, #12]
halt:
    b halt
