@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 publishes a heartbeat in main RAM until ARM7 confirms lid wake.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    ldr r4, =0x02010000
    mov r5, #0x05000000
    mov r0, #0x04000000
    mov r1, #0x10000
    str r1, [r0]
    add r0, #0x1000
    str r1, [r0]
    mov r1, #0x7c00               @ blue while waiting
    str r1, [r5]
    str r1, [r5, #0x400]
    mov r1, #0
    str r1, [r4, #4]
heartbeat:
    add r1, #1
    str r1, [r4]
    ldr r0, [r4, #4]
    cmp r0, #0
    beq heartbeat
    cmp r0, #1
    moveq r0, #0x3e0              @ both LCDs green on success
    movne r0, #31
    str r0, [r5]
    str r0, [r5, #0x400]
stop:
    b stop
