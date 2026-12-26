@ SPDX-License-Identifier: GPL-3.0-or-later
@ Poll ARM7, then draw two distinct text screens. The three bars show
@ A, X and pen-down, left to right. No BIOS calls or external assets.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    ldr r1, =0x04000184
    mov r0, #0x8000
    strh r0, [r1]
    ldr r6, =0x90070000
    str r6, [r1, #4]
wait:
    ldrh r0, [r1]
    tst r0, #0x100
    bne wait
    ldr r0, =0x04100000
    ldr r0, [r0]
    eor r12, r0, r6

    mov r4, #0x04000000
    ldr r0, =0x8203
    str r0, [r4, #0x304]          @ LCD and both engines, A on top
    ldr r0, =0x00840081
    str r0, [r4, #0x240]          @ VRAM A and C
    mov r5, #0x06000000
    mov r6, #0x05000000
    ldr r7, =nine
    ldr r8, =0x33f6
    bl panel
    add r4, #0x1000
    add r5, #0x200000
    ldr r6, =0x05000400
    ldr r7, =seven
    ldr r8, =0x7e67
    bl panel
    @ Keep the completed panels intact until VBlank.
    ldr r0, =0x04000004
visible_wait:
    ldr r1, [r0]
    tst r1, #1
    bne visible_wait
blank_wait:
    ldr r1, [r0]
    tst r1, #1
    beq blank_wait
    b _start

panel:
    ldr r0, =0x7fff1882
    str r0, [r6]
    ldr r0, =0x35450000
    orr r0, r8
    str r0, [r6, #4]
    @ Four flat tiles (transparent, white, accent, unlit).
    mov r0, #0
    ldr r3, =0x11111111
    mov r1, r5
    mov r9, #4
tile:
    mov r2, #8
row:
    str r0, [r1], #4
    subs r2, #1
    bne row
    add r0, r3
    subs r9, #1
    bne tile
    add r9, r5, #0x800
    mov r1, r9
    mov r0, #0
    mov r2, #512
clear:
    str r0, [r1], #4
    subs r2, #1
    bne clear

    @ Rule at the top. One bit per tile in each 5 x 7 glyph.
    add r1, r9, #(3*64 + 4*2)
    mov r0, #2
    mov r2, #24
rule:
    strh r0, [r1], #2
    subs r2, #1
    bne rule
    add r1, r9, #(7*64)
    add r1, #8
    ldr r2, =letters
    mov r10, #4
glyph:
    cmp r10, #1
    moveq r2, r7
    mov r3, #7
    mov r0, #1
    @ Highlight the CPU number in its panel colour.
    moveq r0, #2
glyph_row:
    ldrb r8, [r2], #1
    mov r6, #5
glyph_bit:
    tst r8, #16
    strhne r0, [r1]
    lsl r8, #1
    add r1, #2
    subs r6, #1
    bne glyph_bit
    add r1, #54
    subs r3, #1
    bne glyph_row
    sub r1, #(7*64 - 12)
    subs r10, #1
    bne glyph

    add r1, r9, #(18*64)
    add r1, #10
    mov r2, #1
bar:
    tst r12, r2
    moveq r0, #3
    movne r0, #2
    mov r3, #6
segment:
    strh r0, [r1], #2
    subs r3, #1
    bne segment
    add r1, #4
    lsl r2, #1
    cmp r2, #8
    bne bar
    mov r0, #0x100
    strh r0, [r4, #8]             @ BG0 map at 0x800
    orr r0, #0x10000
    str r0, [r4]                 @ graphics mode, BG0 enabled
    bx lr

letters:
    .byte 14,17,17,31,17,17,17
    .byte 30,17,17,30,20,18,17
    .byte 17,27,21,21,17,17,17
nine:
    .byte 14,17,17,15,1,1,14
seven:
    .byte 31,1,2,4,8,8,8
.ltorg
