@ SPDX-License-Identifier: GPL-3.0-or-later
@ Beacon. Tap eight successive beacons or use the D-pad and A.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r0, #0x04000000
    ldr r1, =0x8203
    str r1, [r0, #0x304]            @ A upper, B lower
    ldr r1, =0x00840081
    str r1, [r0, #0x240]            @ VRAM A and C as text backgrounds
    mov r1, #0x8000
    str r1, [r0, #0x184]            @ IPC FIFO
    mov r1, #0x200
    str r1, [r0, #8]                @ map base 0x1000, 4-bit BG0
    add r2, r0, #0x1000
    str r1, [r2, #8]

    mov r4, #0x06000000
    mov r5, #0x06200000
    ldr r0, =tiles
    ldr r1, =tiles_end
copy_tiles:
    ldr r2, [r0], #4
    str r2, [r4], #4
    str r2, [r5], #4
    cmp r0, r1
    blo copy_tiles
    ldr r0, =palette
    ldr r1, =palette_end
    mov r2, #0x05000000
copy_palette:
    ldr r3, [r0], #4
    str r3, [r2, #0x400]
    str r3, [r2], #4
    cmp r0, r1
    blo copy_palette
    ldr r4, =0x06001000
    ldr r5, =0x06201000
    mov r0, #0
    mov r1, #2048
clear:
    subs r1, #4
    str r0, [r4, r1]
    str r0, [r5, r1]
    bne clear

    @ Five rows of four-bit masks per title letter, one tile per bit.
    ldr r0, =title
    add r1, r4, #256
    add r1, #2
    mov r6, #6
letter:
    mov r7, #5
row:
    ldrb r2, [r0], #1
    cmp r7, #2
    movhi r3, #1
    movls r3, #2
    mov r8, #4
bit:
    tst r2, #8
    strhne r3, [r1]
    lsl r2, #1
    add r1, #2
    subs r8, #1
    bne bit
    add r1, #56
    subs r7, #1
    bne row
    sub r1, #320
    add r1, #10
    subs r6, #1
    bne letter

.macro label base, x, y, string
    add r0, \base, #(64*\y)
    add r0, #(2*\x)
    ldr r1, =\string
    bl text
.endm
    label r4, 2, 1, brand
    label r4, 23, 1, edition
    label r4, 4, 12, score
    label r4, 22, 12, goal
    label r4, 6, 19, instructions
    label r4, 11, 21, restart
    label r5, 9, 21, action
    ldr r6, =0x02010000             @ panel state, see touch.md
    mov r7, #0                       @ score
    mov r8, #0                       @ target
    mov r9, #0                       @ cursor
    mov r10, #0                      @ previous input
    mov r11, #0                      @ hit, forwarded to ARM7
    str r7, [r6, #16]
    mov r0, #0x04000000
    ldr r1, =0x10100
    str r1, [r0]
    add r0, #0x1000
    str r1, [r0]

frame:
    ldr r0, =0x04000004
wait_vblank:
    ldr r1, [r0]
    tst r1, #1
    beq wait_vblank
    ldr r1, =0x04000184
    str r11, [r1, #4]
    mov r11, #0
wait_reply:
    ldrh r0, [r1]
    tst r0, #0x100
    bne wait_reply
    ldr r0, =0x04100000
    ldr r12, [r0]                    @ Y[31:20], X[19:8], buttons[7:0]
    str r12, [r6, #12]
    bic r0, r12, r10                 @ respond to edges only
    mov r10, r12
    tst r0, #2
    bne new_game
    cmp r7, #8
    beq draw
    tst r0, #4
    bne touch
    tst r0, #0x40
    beq no_up
    cmp r9, #3
    subhs r9, #3
no_up:
    tst r0, #0x80
    beq no_down
    cmp r9, #3
    addlo r9, #3
no_down:
    tst r0, #0x10
    beq no_right
    cmp r9, #2
    cmpne r9, #5
    addne r9, #1
no_right:
    tst r0, #0x20
    beq no_left
    cmp r9, #0
    cmpne r9, #3
    subne r9, #1
no_left:
    tst r0, #1
    beq draw
    b select

touch:
    lsl r0, r12, #12
    lsr r0, #20
    mov r1, #14
    bl coordinate
    cmp r0, #176
    bhs draw
    and r1, r0, #63
    cmp r1, #48
    bhs draw
    lsr r3, r0, #6
    lsr r0, r12, #20
    mov r1, #18
    bl coordinate
    cmp r0, #112
    bhs draw
    and r1, r0, #63
    cmp r1, #48
    bhs draw
    cmp r0, #64
    mov r9, r3
    addhs r9, #3

select:
    cmp r9, r8
    bne draw
    mov r11, #1
    add r7, #1
    ldr r0, =targets
    ldrb r8, [r0, r7]
    b draw
new_game:
    mov r7, #0
    mov r8, #0
    mov r9, #0

draw:
    @ Score digit and eight progress segments.
    add r0, r4, #(12*64)
    add r1, r7, #48
    strh r1, [r0, #42]
    add r0, r4, #(14*64)
    add r0, #8
    mov r1, #0
segment:
    cmp r1, r7
    movlo r2, #2
    movhs r2, #3
    strh r2, [r0], #2
    strh r2, [r0], #4
    add r1, #1
    cmp r1, #8
    blo segment

    @ Reuse the same 6 x 6 shape through four palette banks.
    label r5, 6, 2, prompt
    cmp r7, #8
    bne pads
    label r5, 6, 2, complete
pads:
    mov r0, #0
    add r1, r5, #(5*64)
    add r1, #10
pad:
    mov r2, #0x1000
    cmp r0, r8
    cmpne r7, #8
    addeq r2, #0x1000                @ lit
    cmp r0, r9
    addeq r2, #0x2000                @ cursor corners
    ldr r3, =shape
    mov r12, #6
pad_row:
    @ Keep the inner loop independent of scratch registers in the game state.
    .rept 6
        ldrh r10, [r3], #2
        orr r10, r2
        strh r10, [r1], #2
    .endr
    add r1, #52
    subs r12, #1
    bne pad_row
    sub r1, #368
    add r0, #1
    cmp r0, #3
    addeq r1, #464
    cmp r0, #6
    blo pad
    ldr r10, [r6, #12]
    str r7, [r6]
    str r8, [r6, #4]
    str r9, [r6, #8]
    ldr r0, [r6, #16]
    add r0, #1
    str r0, [r6, #16]               @ commit after the last tile
    ldr r0, =0x04000004
wait_visible:
    ldr r1, [r0]
    tst r1, #1
    bne wait_visible
    b frame

@ Return pixel position relative to the first pad. Negative results fail
@ the caller's unsigned range check. The ARM9 divider defaults to 32/32.
coordinate:
    sub r0, #256
    ldr r2, =0x04000280
    str r0, [r2, #16]
    str r1, [r2, #24]
wait_divide:
    ldrh r0, [r2]
    tst r0, #0x8000
    bne wait_divide
    ldr r0, [r2, #32]
    sub r0, #40
    bx lr

text:
    ldrb r2, [r1], #1
    cmp r2, #0
    strhne r2, [r0], #2
    bne text
    bx lr
.ltorg

targets: .byte 0,5,1,3,2,4,0,1,255
title:
    .byte 14,9,14,9,14
    .byte 15,8,14,8,15
    .byte 6,9,15,9,9
    .byte 7,8,8,8,7
    .byte 6,9,9,9,6
    .byte 9,13,11,9,9
brand:        .asciz "F E S    D S"
edition:      .asciz "GAME 01"
score:        .asciz "SIGNALS"
goal:         .asciz " OF 8"
instructions: .asciz "D PAD   A   OR TOUCH"
restart:      .asciz "B  RESTART"
prompt:       .asciz "FIND THE GOLD BEACON"
complete:     .asciz " ALL BEACONS LIT    "
action:       .asciz "TAP OR PRESS A"
.balign 4
shape:
    .hword 4,1,1,1,1,0x404
    .hword 1,1,1,1,1,1
    .hword 1,1,5,0x405,1,1
    .hword 1,1,0x805,0xc05,1,1
    .hword 1,1,1,1,1,1
    .hword 0x804,1,1,1,1,0xc04

palette:
    .hword 0x1ca1,0x7fff,0x5bad,0x3985
    .space 24
.macro pad_colors fill, ring, center, edge
    .hword 0, \fill, \ring, \center, \edge, 0
    .space 20
.endm
    pad_colors 0x3122,0x4584,0x4e29,0x3122
    pad_colors 0x1adf,0x0d99,0x7fff,0x1adf
    pad_colors 0x3122,0x4584,0x4e29,0x7fff
    pad_colors 0x1adf,0x0d99,0x7fff,0x7fff
palette_end:

tiles:
    .space 32
    .rept 8
        .word 0x11111111
    .endr
    .rept 8
        .word 0x22222222
    .endr
    .rept 8
        .word 0x33333333
    .endr
    .word 0x44440000,0x44444400,0x11444440,0x11114440
    .word 0x11111444,0x11111444,0x11111144,0x11111144
    .word 0x22211111,0x22222111,0x11122211,0x33112221
    .word 0x33311221,0x33331122,0x33331122,0x33331122
    .space (48-6)*32
@ One 5x7 glyph per ASCII tile. Expand each row to four-bit pixels.
.macro glyph rows:vararg
    .irp r,\rows
        .word (((\r)&16) | (((\r)&8)<<5) | (((\r)&4)<<10) | (((\r)&2)<<15) | (((\r)&1)<<20))
    .endr
    .word 0
.endm
    glyph 14,17,19,21,25,17,14
    glyph 4,12,4,4,4,4,14
    glyph 14,17,1,2,4,8,31
    glyph 30,1,1,14,1,1,30
    glyph 2,6,10,18,31,2,2
    glyph 31,16,16,30,1,1,30
    glyph 14,16,16,30,17,17,14
    glyph 31,1,2,4,8,8,8
    glyph 14,17,17,14,17,17,14
    glyph 14,17,17,15,1,1,14
    .space (65-58)*32
    glyph 14,17,17,31,17,17,17
    glyph 30,17,17,30,17,17,30
    glyph 15,16,16,16,16,16,15
    glyph 30,17,17,17,17,17,30
    glyph 31,16,16,30,16,16,31
    glyph 31,16,16,30,16,16,16
    glyph 15,16,16,23,17,17,15
    glyph 17,17,17,31,17,17,17
    glyph 14,4,4,4,4,4,14
    glyph 7,2,2,2,2,18,12
    glyph 17,18,20,24,20,18,17
    glyph 16,16,16,16,16,16,31
    glyph 17,27,21,21,17,17,17
    glyph 17,25,25,21,19,19,17
    glyph 14,17,17,17,17,17,14
    glyph 30,17,17,30,16,16,16
    glyph 14,17,17,17,21,18,13
    glyph 30,17,17,30,20,18,17
    glyph 15,16,16,14,1,1,30
    glyph 31,4,4,4,4,4,4
    glyph 17,17,17,17,17,17,14
    glyph 17,17,17,17,17,10,4
    glyph 17,17,17,21,21,21,10
    glyph 17,17,10,4,10,17,17
    glyph 17,17,10,4,4,4,4
    glyph 31,1,2,4,8,16,31
tiles_end:
