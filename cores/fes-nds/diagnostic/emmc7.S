@ SPDX-License-Identifier: GPL-3.0-or-later
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    b reset
    .rept 7
    b halt
    .endr
reset:
    ldr r0, =0x02000204
    ldr r2, =0x39524459
wait9:
    ldr r1, [r0]
    cmp r1, r2
    bne wait9
    ldr r0, =0x04004800
    mov r1, #1
    strh r1, [r0, #2]
    mov r1, #512
    strh r1, [r0, #0x26]
    mov r2, #0x02000000
    bl read_sector
    @ Firmware flash READ, address zero. Capture the signed header prefix.
    ldr r9, =0x040001c0
    ldr r1, =0x8900
    strh r1, [r9]
    mov r1, #3
    bl flash_byte
    mov r4, #3
flash_address:
    mov r1, #0
    bl flash_byte
    subs r4, #1
    bne flash_address
    ldr r2, =0x02000300
    mov r4, #40
flash_read:
    cmp r4, #1
    ldreq r1, =0x8100
    strheq r1, [r9]
    mov r1, #0
    bl flash_byte
    strb r1, [r2], #1
    subs r4, #1
    bne flash_read
    ldr r2, =0x02000200
    mov r1, #1
    str r1, [r2, #16]
wait_verified:
    ldr r1, [r2, #20]
    cmp r1, #0
    beq wait_verified
    cmp r1, #1
    bne halt
    @ Stage ciphertext in fixed, nonoverlapping scratch buffers. The media
    @ cannot supply a destination or an entry point before authentication.
    ldr r7, =0x02000020
    ldr r2, =0x02080000
    bl read_extent
    add r7, #16
    ldr r2, =0x02100000
    bl read_extent
    ldr r2, =0x02000200
    mov r1, #1
    str r1, [r2]
halt:
    b halt

read_extent:
    mov r8, lr
    ldr r4, [r7]                @ NAND offset, actual length, entry, padded length
    ldr r5, [r7, #4]
    ldr r6, [r7, #12]
    cmp r4, #0x800
    blo halt
    movs r3, r4, lsl #23
    bne halt
    cmp r5, #0
    beq halt
    cmp r5, #0x80000
    bhi halt
    add r3, r5, #512
    sub r3, r3, #1
    mov r3, r3, lsr #9
    cmp r6, r3, lsl #9
    bne halt
    adds r3, r4, r6
    bcs halt
    @ Only the documented first-stage NAND area is supported.
    cmp r3, #0x100000
    bhi halt
next_sector:
    mov r1, r4
    bl read_sector
    add r4, r4, #512
    subs r6, r6, #512
    bne next_sector
    bx r8

read_sector:
    str r1, [r0, #4]
    mov r1, #17
    strh r1, [r0]
    ldr r1, [r0, #0x1c]
    tst r1, #1
    beq halt
    mov r3, #256
copy:
    ldrh r1, [r0, #0x30]
    strh r1, [r2], #2
    subs r3, #1
    bne copy
    ldr r1, [r0, #0x1c]
    tst r1, #4
    beq halt
    bx lr


flash_byte:
    strh r1, [r9, #2]
flash_busy:
    ldrh r1, [r9]
    tst r1, #0x80
    bne flash_busy
    ldrh r1, [r9, #2]
    bx lr
