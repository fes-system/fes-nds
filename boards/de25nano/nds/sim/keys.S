@ SPDX-License-Identifier: GPL-3.0-or-later
@ Both CPUs continuously publish the active-high keys they see.
.syntax unified
.arm
.global _start
_start:
.ifdef LID_TEST
    mov r5, #0x04000000
.ifdef ARM7
    mov r6, #0x400000
    str r6, [r5, #0x210]        @ IE22, lid open
    mov r7, #0x220
    str r7, [r5, #0x504]        @ audible bias, both channels +2048
.else
    ldr r6, =0x8203             @ LCDs on, engine A on top
    str r6, [r5, #0x304]
    mov r6, #0x10000
    str r6, [r5]
    add r5, r5, #0x1000
    str r6, [r5]
    mov r5, #0x05000000
    mov r6, #0x7c00             @ blue top, green bottom
    str r6, [r5]
    mov r6, #0x3e0
    str r6, [r5, #0x400]
.endif
.endif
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
.ifdef LID_TEST
.ifdef ARM7
    bic r7, r2, #0x80000000
    cmp r7, #0x1000             @ lid alone, never a button combination
    bne repeat
    str r6, [r5, #0x214]        @ clear any earlier lid event
    mov r7, #0xc0
    strb r7, [r5, #0x301]       @ HALTCNT sleep
.endif
.endif
    b repeat
