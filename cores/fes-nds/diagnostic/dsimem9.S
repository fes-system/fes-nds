@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    ldr r4, =0x02014000
    mov r5, #0x400000
    mov r2, #0x45
    str r2, [r4, r5]
    ldr r0, [r4]
    cmp r0, r2                 @ bootstrap uses the legacy 4 MiB mirror
    bne failed
    ldr r6, =0x04004008
    mov r0, #0x8000
    str r0, [r6]
    ldr r7, =0x02015000         @ mailbox in the first quarter
    mov r0, #0
    str r0, [r7]
    str r0, [r7, #4]
    mov r1, r4
    mov r2, #1
fill:
    str r2, [r1], r5
    add r2, #1
    cmp r2, #5
    bne fill
    ldr r8, =0x03060000
    ldr r0, =0x00700060         @ MBK6 maps one 64 KiB slot
    str r0, [r6, #0x4c]
    mov r0, #0x80               @ A0 assigned to ARM9
    str r0, [r6, #0x38]
    ldr r0, =0xa917cafe
    str r0, [r8]
    mov r0, #0x81               @ transfer the same bank to ARM7
    str r0, [r6, #0x38]
    @ Give each physical B/C bank its own slot. Check scrubbed contents
    @ before leaving a distinct marker for ARM7 in all sixteen banks.
    add r10, r6, #0x38
    ldr r0, =0x01403100
    str r0, [r10, #0x18]
    ldr r0, =0x02403200
    str r0, [r10, #0x1c]
    mov r3, #0
banks9:
    and r1, r3, #7
    mov r2, r1, lsl #2
    orr r2, #0x80
    add r9, r10, #4
    strb r2, [r9, r3]
    cmp r3, #8
    movlo r11, #0x03100000
    movhs r11, #0x03200000
    ldr r0, [r11, r1, lsl #15]
    cmp r0, #0
    bne failed
    add r0, r3, #0x60
    str r0, [r11, r1, lsl #15]
    orr r2, #1
    strb r2, [r9, r3]
    add r3, #1
    cmp r3, #16
    bne banks9
    ldr r0, =0x44534939
    str r0, [r7]
await7:
    ldr r0, [r7, #4]
    cmp r0, #0
    beq await7
    cmp r0, #7
    bne failed
    @ ARM7 locked every B/C slot and A1. Slot writes must be ignored.
    mov r0, #0
    str r0, [r10, #0x20]       @ MBK9 is read-only on ARM9
    str r0, [r10, #4]
    ldr r1, [r10, #4]
    ldr r2, =0x8d898581
    cmp r1, r2
    bne failed
    ldr r1, [r10, #0x20]
    ldr r2, =0x00ffff02
    cmp r1, r2
    bne failed
    mov r0, #0x80
    str r0, [r6, #0x38]
    ldr r0, [r8]
    ldr r1, =0x7109cafe
    cmp r0, r1
    bne failed
    mov r1, r4
    mov r2, #17
verify:
    ldr r0, [r1], r5
    cmp r0, r2
    bne failed
    add r2, #1
    cmp r2, #21
    bne verify
    mov r0, #0x03e0
    b result
failed:
    mov r0, #31
result:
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
stop:
    b stop
