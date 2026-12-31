@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.arm
.global _start
_start:
    ldr r4, =0x02c20000
    ldr r0, [r4]
    ldr r1, =0x3954574c
    cmp r0, r1
    bne fail
    ldr r4, =0x02fffc40
    ldrh r0, [r4]
    cmp r0, #1
    bne fail
    ldr r4, =0x02014000
1:  ldr r0, [r4]
    cmp r0, #0
    beq 1b
    cmp r0, #7
    bne fail
    mov r0, #0x3e0
    b display
fail:
    mov r0, #31
display:
    mov r1, #0x05000000
    str r0, [r1]
    str r0, [r1, #0x400]
    mov r1, #0x04000000
    ldr r0, =0x8203
    str r0, [r1, #0x304]
    mov r0, #0x10000
    str r0, [r1]
    add r1, #0x1000
    str r0, [r1]
2:  b 2b
