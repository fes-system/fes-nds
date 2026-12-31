@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.arm
.global _start
_start:
    ldr r4, =0x03080000
    ldr r0, [r4]
    ldr r1, =0x3754574c
    cmp r0, r1
    moveq r0, #7
    movne r0, #255
    ldr r1, =0x02014000
    str r0, [r1]
1:  b 1b
