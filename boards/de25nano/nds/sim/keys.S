@ SPDX-License-Identifier: GPL-3.0-or-later
@ Both CPUs continuously publish the active-high keys they see.
.syntax unified
.arm
.global _start
_start:
    ldr r0, =0x04000130
.ifdef ARM7
    ldr r1, =0x02010004
.else
    ldr r1, =0x02010000
.endif
    ldr r4, =0x3ff
repeat:
    ldrh r2, [r0]
    eor r2, r2, r4
.ifdef ARM7
    ldrh r3, [r0, #6]
    tst r3, #0x80                @ EXTKEYIN lid is active high
    orrne r2, r2, #0x1000
    mvn r3, r3
    and r3, r3, #3
    orr r2, r2, r3, lsl #10
.endif
    orr r2, r2, #0x80000000
    str r2, [r1]
    b repeat
