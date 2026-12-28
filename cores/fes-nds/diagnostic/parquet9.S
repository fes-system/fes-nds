@ SPDX-License-Identifier: GPL-3.0-or-later
@ Parquet. Two full lists, 3072 different colors. Capture the first in
@ VRAM C for the lower LCD. The second keeps drawing on the upper LCD.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    add r9, r8, #0x1000
    ldr r0, =0x820f
    str r0, [r8, #0x304]
    mov r0, #0x80
    strb r0, [r8, #0x242]        @ C in LCDC mode
    ldr r1, =0x05000400
    mov r0, #31
    strh r0, [r1]                @ lower screen red until all checks pass
    mov r0, #0x10000
    str r0, [r9]
    ldr r0, =0x10108
    str r0, [r8]                 @ 3D on main BG0
    ldr r0, =0x001f701f          @ blue 28 is absent from both tile palettes
    str r0, [r8, #0x350]         @ magenta shows any uncovered pixel
    ldr r0, =0x7fff
    str r0, [r8, #0x354]
    ldr r0, =0x001f00c0
    str r0, [r8, #0x4a4]         @ opaque, both orientations
    mov r7, #0                   @ list 0 cool, list 1 warm

submit:
    cmp r7, #0
    moveq r0, #0
    streq r0, [r8, #0x500]       @ independent triangles on the lower LCD
    mov r5, #0
    mov r10, #0x10000000         @ Y=+1.0, packed into VTX_XY[31:16]
row:
    rsb r6, r5, #31
    mov r6, r6, lsl #5           @ green fades from 31 to 0
    orr r6, r6, #0x0800
    cmp r7, #0
    orreq r6, r6, #0x4000        @ blue base 18 or 2
    mov r4, #0
cell:
    @ Step by 1/16 in clip space. The 256x192 viewport gives 8x6
    @ cells. Mask X separately on either side of the zero crossing.
    mov r0, r4, lsl #8
    sub r0, r0, #0x1000
    add r1, r0, #0x100
    and r0, r0, #0xff00
    and r1, r1, #0xff00
    orr r0, r0, r10
    orr r1, r1, r10
    @ Column in red and blue, row in green. Light facets gain 16
    @ red and 12 blue. Row-major indices keep each scanline local.
    orr r11, r6, r4, lsr #1
    tst r4, #1
    orrne r11, r11, #0x400
    add r12, r11, #0x3000
    orr r12, r12, #16
    eor r2, r4, r5
    cmp r7, #0
    bne strip
    tst r2, #1                   @ alternate the diagonal
    movne r2, r0
    movne r0, r1
    movne r1, r2
    sub r2, r0, #0x01000000
    sub r3, r1, #0x01000000
    str r12, [r8, #0x480]
    str r0, [r8, #0x494]         @ VTX_XY retains Z=0
    str r1, [r8, #0x494]
    str r2, [r8, #0x494]
    str r11, [r8, #0x480]
    str r3, [r8, #0x494]
    str r2, [r8, #0x494]
    str r1, [r8, #0x494]
    b next

strip:
    @ Two 4x6 quads share the middle edge, so six vertices here
    @ produce four triangles. The full list needs 4096 slots.
    tst r2, #1
    movne r11, r12
    mov r2, #3
    str r2, [r8, #0x500]
    str r11, [r8, #0x480]
    sub r2, r0, #0x01000000
    str r0, [r8, #0x494]
    str r2, [r8, #0x494]
    add r0, r0, #0x80
    add r2, r2, #0x80
    str r0, [r8, #0x494]
    str r2, [r8, #0x494]
    sub r3, r1, #0x01000000
    str r1, [r8, #0x494]
    str r3, [r8, #0x494]
    mov r3, #0
    str r3, [r8, #0x504]
next:
    add r4, r4, #1
    cmp r4, #32
    blo cell
    sub r10, r10, #0x01000000
    add r5, r5, #1
    cmp r5, #32
    blo row

    cmp r7, #0
    moveq r0, #0
    streq r0, [r8, #0x504]
    bl drain
    ldr r0, [r8, #0x604]
    ldr r1, =0x18000800          @ RAM_COUNT, 6144 vertices, 2048 polygons
    cmp r0, r1
    bne fail
    mov r0, #0
    str r0, [r8, #0x540]
    bl drain
    ldr r0, [r8, #0x604]
    cmp r0, #0                   @ back list must now be empty
    bne fail
    cmp r7, #0
    bne captured
    ldr r0, =0x81320000          @ raw 3D, 256x192 into C next frame
    str r0, [r8, #0x64]
    mov r7, #1
    b submit

captured:
    ldr r0, [r8, #0x64]
    tst r0, #0x80000000
    bne fail
    ldr r0, =0x06840000
    ldr r1, [r0]
    ldr r2, =0xfbf0fbf0          @ first pair of the first facet, with alpha
    cmp r1, r2
    bne fail
    ldr r0, =0x06857ffc
    ldr r1, [r0]
    ldr r2, =0xcc0fcc0f          @ last pair of the last facet
    cmp r1, r2
    bne fail
    @ Wait for a complete scan of the second list before exposing C.
wait_picture:
    ldrh r0, [r8, #6]
    cmp r0, #192
    bhs wait_picture
wait_blank:
    ldrh r0, [r8, #6]
    cmp r0, #192
    blo wait_blank
    bl drain
    mov r0, #0x84
    strb r0, [r8, #0x242]        @ C to sub BG
    ldr r0, =0x4084
    strh r0, [r9, #0x0c]         @ direct 256x256 bitmap
    mov r0, #0x100
    str r0, [r9, #0x20]
    mov r0, r0, lsl #16
    str r0, [r9, #0x24]          @ PA=PD=1
    ldr r0, =0x10405
    str r0, [r9]
monitor:
    ldrh r0, [r8, #0x60]
    tst r0, #0x3000
    beq monitor
fail:
    mov r0, #0x10000
    str r0, [r9]
stop:
    b stop

drain:
    ldr r0, [r8, #0x600]
    tst r0, #0x08000000
    bne drain
    cmp r0, #0x06000000
    bne fail
    ldrh r0, [r8, #0x60]
    tst r0, #0x3000              @ sticky rejection or missed row
    bne fail
    bx lr
