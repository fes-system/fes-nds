@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 captures the same geometry four times. Compare an edge pair
@ in each rendering before letting engine B display the enlargement.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    add r9, r8, #0x1000
    ldr r0, =0x820f
    str r0, [r8, #0x304]
    ldr r0, =0x00800080          @ A and C in LCDC mode
    str r0, [r8, #0x240]
    ldr r0, =0x05000400
    mov r1, #31
    strh r1, [r0]                @ lower screen red on failure
    mov r0, #0x10000
    str r0, [r9]
    ldr r0, =0x10108
    str r0, [r8]                 @ BG0 displays the 3D layer
    ldr r0, =0x001f1c62
    str r0, [r8, #0x350]         @ opaque night sky
    ldr r0, =0x7fff
    str r0, [r8, #0x354]
    mov r0, r0, lsl #16
    str r0, [r8, #0x330]         @ white ink for polygon ID 9
    ldr r0, =0x091f00c0
    str r0, [r8, #0x4a4]

    adr r4, paper
    ldr r5, =0xbf3f8000          @ four 64x64 viewports across the top
    mov r6, #4
kite:
    str r5, [r8, #0x580]
    adr r1, faces
    mov r2, #4
face:
    mov r0, #0
    str r0, [r8, #0x500]
    ldrh r0, [r4], #2
    str r0, [r8, #0x480]
    mov r3, #3
point:
    ldr r0, [r1], #4
    str r0, [r8, #0x48c]
    mov r0, #0
    str r0, [r8, #0x48c]
    subs r3, #1
    bne point
    str r0, [r8, #0x504]
    subs r2, #1
    bne face
    add r5, #0x00400000
    add r5, #64
    subs r6, #1
    bne kite
    str r0, [r8, #0x540]
swap:
    ldr r0, [r8, #0x600]
    tst r0, #0x08000000
    bne swap

    mov r4, #4
    adr r5, modes
    mov r6, #0                   @ sticky error
strip:
    ldmia r5!, {r0-r3}
    strh r0, [r8, #0x60]
    str r1, [r8, #0x64]
busy:
    ldr r0, [r8, #0x64]
    tst r0, #0x80000000
    bne busy
    ldr r0, [r2]                 @ x=28 and 29 on row 11
    cmp r0, r3
    orrne r6, #1
    subs r4, #1
    bne strip

    mov r0, #0x20000
    str r0, [r8]                 @ show the three strips in A
    cmp r6, #0
    bne done
    mov r0, #0x84
    strb r0, [r8, #0x242]        @ move C to sub BG
    ldr r0, =0x4084              @ direct 256x256 bitmap
    strh r0, [r9, #0x0c]
    mov r0, #64
    str r0, [r9, #0x20]
    mov r0, r0, lsl #16
    str r0, [r9, #0x24]          @ PA=PD=1/4
    mov r0, #0x4000
    str r0, [r9, #0x28]
    mov r0, #0x0800
    str r0, [r9, #0x2c]          @ start at (64,8)
    ldr r0, =0x10405
    str r0, [r9]
done:
    b done

@ DISP3DCNT, 256x64 raw GX capture, witness address, expected pixel pair.
modes:
    .word 0x00,0x81100000,0x06801638,0xc33fc33f
    .word 0x10,0x81140000,0x06809638,0xc33fb634
    .word 0x30,0x81180000,0x06811638,0xce31ce31
    .word 0x10,0x81120000,0x06841638,0xc33fb634

paper:
    .hword 0x433f,0x19df,0x24dd,0x2872
    .hword 0x7bf3,0x6365,0x6223,0x4d46
    .hword 0x4f9f,0x1adf,0x0dbf,0x0d19
    .hword 0x7f3e,0x7df8,0x7531,0x58cc
.macro vertex x,y
    .word (((32-\y)*128 & 65535)<<16) | ((\x-32)*128 & 65535)
.endm
faces:
    vertex 4,28
    vertex 32,9
    vertex 32,22
    vertex 32,22
    vertex 32,9
    vertex 60,28
    vertex 32,54
    vertex 4,28
    vertex 32,22
    vertex 60,28
    vertex 32,54
    vertex 32,22
