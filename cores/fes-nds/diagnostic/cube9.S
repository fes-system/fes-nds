@ SPDX-License-Identifier: GPL-3.0-or-later
@ Cube. Six opaque quads on engine A, 4-bit text on engine B.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    ldr r9, =0x02010000             @ completion and GX telemetry
    ldr r0, =0x820f
    str r0, [r8, #0x304]
    mov r0, #0x00840000             @ C to sub BG
    str r0, [r8, #0x240]
    bl panel

    ldr r0, =0x001f1c82
    str r0, [r8, #0x350]            @ opaque rear plane
    ldr r0, =0x7fff
    str r0, [r8, #0x354]
    ldr r0, =0x10108                @ show 3D on BG0
    str r0, [r8]
    ldr r0, =0xbfff0000
    str r0, [r8, #0x580]            @ viewport 0,0 to 255,191
    mov r0, #0
    str r0, [r8, #0x440]            @ projection
    str r0, [r8, #0x454]            @ identity
    mov r0, #3072
    str r0, [r8, #0x46c]            @ 3/4 X scale for square pixels
    mov r0, #4096
    str r0, [r8, #0x46c]
    str r0, [r8, #0x46c]
    mov r0, #1
    str r0, [r8, #0x440]            @ position
    ldr r0, =0x001f00c0             @ both orientations, Z test, alpha 31
    str r0, [r8, #0x4a4]

    mov r10, #10                    @ yaw index
    mov r11, #0                     @ paused
    mov r12, #0                     @ previous keys
    str r11, [r9]
frame:
    ldr r0, =pitch
    mov r1, #12
load_pitch:
    ldr r2, [r0], #4
    str r2, [r8, #0x45c]            @ MTX_LOAD_4x3
    subs r1, #1
    bne load_pitch

    ldr r0, =sine
    lsl r1, r10, #1
    ldrsh r2, [r0, r1]
    add r1, #64
    and r1, #255
    ldrsh r3, [r0, r1]              @ cosine is 32 samples ahead
    rsb r4, r2, #0
    mov r5, #0
    mov r6, #4096
    str r3, [r8, #0x468]            @ MTX_MULT_3x3, yaw before pitch
    str r5, [r8, #0x468]
    str r2, [r8, #0x468]
    str r5, [r8, #0x468]
    str r6, [r8, #0x468]
    str r5, [r8, #0x468]
    str r4, [r8, #0x468]
    str r5, [r8, #0x468]
    str r3, [r8, #0x468]

    mov r0, #1
    str r0, [r8, #0x500]            @ begin quads
    ldr r0, =faces
    ldr r1, =faces_end
send:
    ldr r2, [r0], #4
    str r2, [r8, #0x400]            @ packed command stream
    cmp r0, r1
    blo send
    mov r0, #0
    str r0, [r8, #0x504]            @ end
    ldr r1, [r8, #0x600]
    str r1, [r9, #4]
drain:
    ldr r1, [r8, #0x600]
    tst r1, #0x08000000
    bne drain
    str r1, [r9, #8]
    ldr r2, [r8, #0x604]
    str r2, [r9, #12]
    str r0, [r8, #0x540]            @ swap at VBlank, Z buffering
    ldr r1, [r8, #0x600]
    str r1, [r9, #16]
wait_swap:
    ldr r1, [r8, #0x600]
    tst r1, #0x08000000
    bne wait_swap
    str r1, [r9, #20]
    ldr r2, [r8, #0x604]
    str r2, [r9, #24]
    ldrh r2, [r8, #0x60]
    str r2, [r9, #28]
    str r10, [r9, #32]
    str r11, [r9, #36]

    @ A 24-cell phase meter and the current action for A.
    ldr r0, =map + 14*64 + 4*2
    add r1, r10, r10, lsl #1
    lsr r1, #4
    mov r2, #0
meter:
    cmp r2, r1
    movlo r3, #4
    moveq r3, #1
    movhi r3, #6
    strh r3, [r0], #2
    add r2, #1
    cmp r2, #24
    blo meter
    ldr r0, =map + 17*64 + 11*2
    cmp r11, #0
    ldreq r1, =pause
    ldrne r1, =play
    bl text
    ldr r0, [r9]
    add r0, #1
    str r0, [r9]                    @ commit after both screens updated
wait_visible:
    ldr r0, [r8, #4]
    cmp r0, #(192 << 16)            @ VCOUNT, including line 262
    bhs wait_visible
    ldr r0, [r8, #0x130]
    mvn r0, r0
    bic r1, r0, r12
    mov r12, r0
    tst r1, #1
    eorne r11, #1                   @ toggle on A press
    cmp r11, #0
    addeq r10, #1
    beq next
    tst r1, #0x10                   @ manually step when paused
    addne r10, #1
    tst r1, #0x20
    subne r10, #1
next:
    and r10, #127
    b frame

.equ map, 0x06201000
panel:
    mov r7, lr
    ldr r0, =palette
    ldr r1, =0x05000400
    ldmia r0, {r2-r5}
    stmia r1, {r2-r5}
    ldr r0, =tiles
    ldr r1, =tiles_end
    mov r2, #0x06200000
copy:
    ldr r3, [r0], #4
    str r3, [r2], #4
    cmp r0, r1
    blo copy
    ldr r0, =map
    mov r1, #512
    mov r2, #0
clear:
    str r2, [r0], #4
    subs r1, #1
    bne clear
    ldr r0, =map + 5*64 + 4*2
    ldr r1, =title
    mov r2, #2
letter:
    mov r3, #7
row:
    ldrb r4, [r1], #1
    mov r5, #5
bit:
    tst r4, #16
    strhne r2, [r0]
    lsl r4, #1
    add r0, #2
    subs r5, #1
    bne bit
    add r0, #54
    subs r3, #1
    bne row
    sub r0, #(7*64 - 12)
    add r2, #1
    cmp r2, #6
    blo letter
    ldr r0, =map + 2*64 + 4*2
    ldr r1, =brand
    bl text
    ldr r0, =map + 20*64 + 7*2
    ldr r1, =step
    bl text
    add r0, r8, #0x1000
    mov r1, #0x200
    strh r1, [r0, #8]
    ldr r1, =0x10100
    str r1, [r0]
    bx r7
text:
    ldrb r2, [r1], #1
    cmp r2, #0
    strhne r2, [r0], #2
    bne text
    bx lr
.ltorg

pitch:
    .word 4096,0,0, 0,3633,-1891, 0,1891,3633, 0,0,0

@ Each packet uses COLOR then four VTX_10 values. All six faces reach
@ the rasterizer, including the ones hidden behind nearer surfaces.
.macro face rgb
    .word 0x24242420, \rgb
.endm
.macro vertex x, y, z
    .word ((\x & 1023) | ((\y & 1023) << 10) | ((\z & 1023) << 20))
.endm
faces:
    face 0x335f                     @ +Y
    vertex -32, 32,-32
    vertex -32, 32, 32
    vertex  32, 32, 32
    .word 0x24
    vertex  32, 32,-32
    face 0x295e                     @ -X
    vertex -32,-32,-32
    vertex -32,-32, 32
    vertex -32, 32, 32
    .word 0x24
    vertex -32, 32,-32
    face 0x6345                     @ -Z
    vertex -32,-32,-32
    vertex -32, 32,-32
    vertex  32, 32,-32
    .word 0x24
    vertex  32,-32,-32
    face 0x7db3                     @ +X
    vertex  32,-32,-32
    vertex  32, 32,-32
    vertex  32, 32, 32
    .word 0x24
    vertex  32,-32, 32
    face 0x7e28                     @ +Z
    vertex -32,-32, 32
    vertex  32,-32, 32
    vertex  32, 32, 32
    .word 0x24
    vertex -32, 32, 32
    face 0x4baf                     @ -Y
    vertex -32,-32,-32
    vertex  32,-32,-32
    vertex  32,-32, 32
    .word 0x24
    vertex -32,-32, 32
faces_end:

@ sin(2*pi*(index+0.5)/128) in signed Q12. The half-step keeps
@ all six quads non-degenerate even when passing through a quarter turn.
sine:
    .hword   101,  301,  501,  700,  897, 1092, 1285, 1474
    .hword  1660, 1842, 2019, 2191, 2359, 2520, 2675, 2824
    .hword  2967, 3102, 3229, 3349, 3461, 3564, 3659, 3745
    .hword  3822, 3889, 3948, 3996, 4036, 4065, 4085, 4095
    .hword  4095, 4085, 4065, 4036, 3996, 3948, 3889, 3822
    .hword  3745, 3659, 3564, 3461, 3349, 3229, 3102, 2967
    .hword  2824, 2675, 2520, 2359, 2191, 2019, 1842, 1660
    .hword  1474, 1285, 1092,  897,  700,  501,  301,  101
    .hword  -101, -301, -501, -700, -897,-1092,-1285,-1474
    .hword -1660,-1842,-2019,-2191,-2359,-2520,-2675,-2824
    .hword -2967,-3102,-3229,-3349,-3461,-3564,-3659,-3745
    .hword -3822,-3889,-3948,-3996,-4036,-4065,-4085,-4095
    .hword -4095,-4085,-4065,-4036,-3996,-3948,-3889,-3822
    .hword -3745,-3659,-3564,-3461,-3349,-3229,-3102,-2967
    .hword -2824,-2675,-2520,-2359,-2191,-2019,-1842,-1660
    .hword -1474,-1285,-1092, -897, -700, -501, -301, -101

title:
    .byte 15,16,16,16,16,16,15
    .byte 17,17,17,17,17,17,14
    .byte 30,17,17,30,17,17,30
    .byte 31,16,16,30,16,16,31
brand: .asciz "F E S                G X"
pause: .asciz "A   PAUSE"
play:  .asciz "A   PLAY "
step:  .asciz "LEFT  RIGHT   STEP"
.balign 4
palette:
    .hword 0x1862,0x7fff,0x295e,0x335f,0x6345,0x7db3,0x3525,0
tiles:
    .space 32
    .irp color,1,2,3,4,5,6
        .rept 8
            .word 0x11111111 * \color
        .endr
    .endr

@ Tiny control legends. One ASCII tile per character, five pixels wide.
.macro glyph ascii, rows:vararg
    .org tiles + (\ascii)*32
    .irp mask,\rows
        .word (((\mask)&16) | (((\mask)&8)<<5) | (((\mask)&4)<<10) | (((\mask)&2)<<15) | (((\mask)&1)<<20))
    .endr
    .word 0
.endm
    glyph 65,14,17,17,31,17,17,17
    glyph 69,31,16,16,30,16,16,31
    glyph 70,31,16,16,30,16,16,16
    glyph 71,15,16,16,23,17,17,15
    glyph 72,17,17,17,31,17,17,17
    glyph 73,14,4,4,4,4,4,14
    glyph 76,16,16,16,16,16,16,31
    glyph 80,30,17,17,30,16,16,16
    glyph 82,30,17,17,30,20,18,17
    glyph 83,15,16,16,14,1,1,30
    glyph 84,31,4,4,4,4,4,4
    glyph 85,17,17,17,17,17,17,14
    glyph 88,17,17,10,4,10,17,17
    glyph 89,17,17,10,4,4,4,4
tiles_end:
