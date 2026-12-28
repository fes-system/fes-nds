@ SPDX-License-Identifier: GPL-3.0-or-later
@ Capture three strips of two coincident quads, then an empty list.
@ ARM9 checks both submission orders through the physical LCDC banks.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    mov r9, #0                    @ list index
    ldr r10, =0x06800000          @ bank A, captured strips
    ldr r11, =0x05000400          @ engine B backdrop
    mov r12, #0                   @ sticky readback mismatch
    ldr r0, =0x820f
    str r0, [r8, #0x304]
    ldr r0, =0x8080
    str r0, [r8, #0x240]          @ banks A and B in LCDC mode
    mov r0, #31
    strh r0, [r11]                @ red until all checks pass
    add r1, r8, #0x1000
    mov r0, #0x10000
    str r0, [r1]
    ldr r0, =0x10108
    str r0, [r8]                  @ engine A, 3D on BG0
    ldr r0, =0x001f7c00
    str r0, [r8, #0x350]          @ opaque blue rear plane
    ldr r0, =0x7fff
    str r0, [r8, #0x354]
    ldr r0, =0x001f00c0
    str r0, [r8, #0x4a4]          @ strict depth test, opaque, both faces
    mov r0, #0
    str r0, [r8, #0x440]
    adr r1, projection
    mov r2, #16
load_matrix:
    ldr r0, [r1], #4
    str r0, [r8, #0x458]
    subs r2, #1
    bne load_matrix

submit:
    cmp r9, #3
    beq swap
    ldr r0, =0xbf7f8000           @ x=0..127, y=0..63
    str r0, [r8, #0x580]
    adr r0, flat
    bl quad
    adr r0, slope
    bl quad
    ldr r0, =0xbfff8080           @ x=128..255, reversed order
    str r0, [r8, #0x580]
    adr r0, slope
    bl quad
    adr r0, flat
    bl quad
swap:
    bl drain
    cmp r9, #3
    moveq r0, #0
    ldrne r0, =0x00100004         @ 16 vertices, four quads
    ldr r1, [r8, #0x604]
    cmp r1, r0
    bne stop
    cmp r9, #0
    moveq r0, #2                  @ following list uses W
    movne r0, #0                  @ switch back to Z
    str r0, [r8, #0x540]
    bl drain
    ldr r0, [r8, #0x604]          @ new build list must be empty
    cmp r0, #0
    bne stop
    ldrh r0, [r8, #0x60]          @ no overflow or missed rows
    cmp r0, #0
    bne stop
    cmp r9, #0
    beq capture
    sub r0, r9, #1
    add r1, r10, r0, lsl #15      @ previous capture in bank A
    cmp r9, #2
    ldreq r2, =0x801f83e0         @ W, green then red
    ldrne r2, =0x83e0801f         @ Z, red then green
    bl verify
    cmp r9, #3
    beq empty
capture:
    ldr r0, =0x81100000           @ 3D, 256x64, next frame
    orr r0, r0, r9, lsl #18       @ bank A offsets 0, 32, 64 KiB
    str r0, [r8, #0x64]
    add r9, #1
    b submit

empty:
    ldr r0, =0x81110000           @ capture empty list to B
    str r0, [r8, #0x64]
wait_capture:
    ldr r0, [r8, #0x64]
    tst r0, #0x80000000
    bne wait_capture
    add r1, r10, #0x20000
    ldr r2, =0xfc00fc00           @ only the rear plane
    bl verify
    mov r0, #0x20000
    str r0, [r8]                  @ display all three strips from A
    cmp r12, #0
    moveq r0, #0x3e0
    strheq r0, [r11]              @ all four readbacks passed
stop:
    b stop

drain:
    ldr r0, [r8, #0x600]
    tst r0, #0x08000000
    bne drain
    cmp r0, #0x06000000
    bne stop
    bx lr

verify:
    ldr r3, [r8, #0x64]
    tst r3, #0x80000000
    bne stop
    mov r3, #64
row:
    ldr r4, [r1, #168]            @ pair at x=84,85
    ldr r5, [r1, #424]            @ and x=212,213
    cmp r4, r2
    cmpeq r5, r2
    orrne r12, #1
    add r1, #512
    subs r3, #1
    bne row
    bx lr

quad:
    mov r1, #1
    str r1, [r8, #0x500]
    ldr r1, [r0], #4
    str r1, [r8, #0x480]
    mov r1, #8
vertex:
    ldr r2, [r0], #4
    str r2, [r8, #0x48c]
    subs r1, #1
    bne vertex
    str r1, [r8, #0x504]
    bx lr

@ Clip (X,Y,Z,W) = 32 * (x,y,-z,1+z).
projection:
    .word 131072,0,0,0, 0,131072,0,0
    .word 0,0,-131072,131072, 0,0,0,131072
flat:                              @ W=64, red
    .word 31
    .word 0x2000e000,4096, 0xe000e000,4096
    .word 0xe0002000,4096, 0x20002000,4096
slope:                             @ W=32 to W=128, green
    .word 0x3e0
    .word 0x1000f000,0, 0xf000f000,0
    .word 0xc0004000,12288, 0x40004000,12288
