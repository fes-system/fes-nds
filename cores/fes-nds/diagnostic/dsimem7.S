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
