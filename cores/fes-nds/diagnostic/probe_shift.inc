@ SPDX-License-Identifier: GPL-3.0-or-later
@ Shared by both Probe guests after the IRQ return checks. R4 points
@ to this CPU's status. Save NZCV before comparing anything.
.macro expect_flags result, nzcv
    mrs r3, cpsr
    mov r3, r3, lsr #28
    cmp r3, #\nzcv
    ldr r11, =\result
    cmpeq r2, r11
    bne bad_shift
    add r12, #1
.endm

@ Start with C clear and V set. Logical shifts replace NZC but keep V.
.macro reg_shift kind, count, result, nzcv
    ldr r1, =\count
    msr cpsr_f, #0x10000000
    movs r2, r0, \kind r1
    expect_flags \result, \nzcv
.endm

    mov r12, #0x10
    str r12, [r4]
    ldr r0, =0x80000001
    reg_shift lsl, 31,    0x80000000, 9
    reg_shift lsl, 32,    0,          7
    reg_shift lsl, 33,    0,          5
    reg_shift lsr, 31,    1,          1
    reg_shift lsr, 32,    0,          7
    reg_shift lsr, 33,    0,          5
    reg_shift asr, 255,   0xffffffff, 0xb
    reg_shift asr, 0x100, 0x80000001, 9
    reg_shift ror, 255,   3,          1
    reg_shift ror, 0x100, 0x80000001, 9
    reg_shift ror, 0x120, 0x80000001, 0xb

    @ Arithmetic consumes the previous C, not the current shifter's C.
    @ Its own carry/borrow and overflow must replace the logical flags.
    mov r1, #32
    mov r3, #33
    mvn r11, #0
    movs r2, r0, lsr r1            @ C=1
    adcs r2, r11, r0, lsr r3       @ -1 + 0 + 1
    expect_flags 0, 6

    mov r3, #33
    mov r11, #0
    movs r2, r0, lsl r3            @ C=0
    sbcs r2, r11, r0, lsl r1       @ 0 - 0 - 1
    expect_flags 0xffffffff, 8

    sub r11, r0, #2
    movs r2, r0, lsl r1            @ C=1
    adcs r2, r11, r0, lsr r1       @ 0x7fffffff + 0 + 1
    expect_flags 0x80000000, 9

    mov r1, #33
    movs r2, r0, lsr r1            @ C=0
    movs r2, r0, rrx               @ shift in C, shift out bit zero
    expect_flags 0x40000000, 2
