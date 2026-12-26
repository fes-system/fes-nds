@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM7 answers each ARM9 poll. The Thumb routine packs A, X and pen-down.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r4, =0x04000184
    mov r5, #0x8000
    strh r5, [r4]
wait:
    ldrh r5, [r4]
    tst r5, #0x100
    bne wait
    ldr r6, =0x04100000
    ldr r6, [r6]
    ldr r0, =0x04000130
    adr r1, sample + 1
    bx r1

reply:
    eor r0, r0, r6
    str r0, [r4, #4]
    b _start

.thumb
.balign 4
sample:
    ldrh r1, [r0]
    ldrh r2, [r0, #6]
    movs r3, #1
    ands r1, r3
    ands r3, r2
    lsls r3, #1
    orrs r1, r3
    lsrs r2, #6
    movs r0, #1
    ands r0, r2
    lsls r0, #2
    orrs r0, r1
    movs r1, #7
    eors r0, r1
    ldr r1, =reply
    bx r1
.ltorg
