@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r7, =0x02015000
    ldr r2, =0x44534939
wait9:
    ldr r0, [r7]
    cmp r0, r2
    bne wait9
    ldr r6, =0x04004040
    ldr r0, [r6]
    cmp r0, #0x81
    bne failed
    ldr r0, =0x00900080        @ ARM7 sees A0 at a different address
    str r0, [r6, #0x14]
    ldr r8, =0x03080000
    ldr r0, [r8]
    ldr r1, =0xa917cafe
    cmp r0, r1
    bne failed
    ldr r0, =0x7109cafe
    str r0, [r8]
    ldr r0, =0x03403300         @ local B/C windows differ from ARM9
    str r0, [r6, #0x18]
    ldr r0, =0x04403400
    str r0, [r6, #0x1c]
    mov r0, #0
    str r0, [r6, #4]           @ ARM7 slot registers are read-only
    mov r3, #0
banks7:
    cmp r3, #8
    movlo r9, #0x03300000
    movhs r9, #0x03400000
    and r1, r3, #7
    ldr r0, [r9, r1, lsl #15]
    add r2, r3, #0x60
    cmp r0, r2
    bne failed
    add r3, #1
    cmp r3, #16
    bne banks7
    mvn r0, #0
    str r0, [r6, #0x20]
    mov r0, #2
    strb r0, [r6, #0x20]
    ldr r4, =0x0c014000         @ DSi mirror of main RAM
    mov r5, #0x400000
    mov r2, #1
verify:
    ldr r0, [r4]
    cmp r0, r2
    bne failed
    add r0, #16
    str r0, [r4], r5
    add r2, #1
    cmp r2, #5
    bne verify
    mov r0, #7
    b report
failed:
    mov r0, #255
report:
    str r0, [r7, #4]
stop:
    b stop
