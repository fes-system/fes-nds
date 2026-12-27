@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 HBlank DMA. Engine A integrates a changing PB step, B receives a
@ new fractional X origin for each row. Neither path uses the 3D engine.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    add r9, r8, #0x1000
    ldr r0, =0x8203
    str r0, [r8, #0x304]
    ldr r0, =0x00840081          @ VRAM A and C, one bitmap per LCD
    str r0, [r8, #0x240]
    ldr r0, =texture
    mov r1, #0x06000000
    add r2, r1, #0x200000
    mov r3, #8192
copy:
    ldr r4, [r0], #4
    str r4, [r1], #4
    str r4, [r2], #4
    subs r3, #1
    bne copy
    ldr r0, =0x2084              @ direct 128x128 bitmap, wrap around
    strh r0, [r8, #0x0c]
    strh r0, [r9, #0x0c]
    mov r0, #0x01000000          @ A walks forward by one row
    str r0, [r8, #0x24]
    ldr r0, =0xff400000          @ B walks backward by 0.75
    str r0, [r9, #0x24]
    ldr r0, =0x0140ff80          @ mirror X and deliberately leave PB nonzero
    str r0, [r9, #0x20]
    ldr r0, =0x10405             @ extended BG2
    str r0, [r8]
    str r0, [r9]
    ldr r10, =steps
    ldr r11, =origins
    ldr r12, =0x96400001         @ HBlank, repeat, word, fixed destination
visible:
    ldrh r0, [r8, #6]
    cmp r0, #192
    bhs visible
blank:
    ldrh r0, [r8, #6]
    cmp r0, #192
    blo blank
    mov r0, #0
    str r0, [r8, #0xb8]
    str r0, [r8, #0xc4]
    ldr r0, [r10]                @ line 0, A increments before the next DMA
    str r0, [r8, #0x20]
    ldr r0, [r11]
    str r0, [r9, #0x28]
    add r0, r10, #4              @ DMA0 writes PA and PB
    str r0, [r8, #0xb0]
    add r0, r8, #0x20
    str r0, [r8, #0xb4]
    str r12, [r8, #0xb8]
    add r0, r11, #4              @ DMA1 replaces B's live X reference
    str r0, [r8, #0xbc]
    add r0, r9, #0x28
    str r0, [r8, #0xc0]
    str r12, [r8, #0xc4]
    b visible
.ltorg

steps:
    .set row,0
    .rept 193
    .word (((63-2*(row&63))*8 & 65535)<<16) | 128
    .set row,row+1
    .endr
origins:
    .set row,0
    .rept 193
    .word 16384+5*(row-96)*(row-96)
    .set row,row+1
    .endr

@ Repeat a ribbon every 32 texels. The narrow stripe markers exercise
@ subpixel displacements. The row tint makes skipped rows visible.
texture:
    .set v,0
    .rept 128
    .set u,0
    .rept 128
    .set t,u&31
    .set shade,(v>>3)&7
    .if t<2
    .hword 0x8000 | 30 | ((25+((u>>5)&3))<<5) | (19<<10)
    .elseif t<16
    .hword 0x8000 | (31-t) | ((7+shade)<<5) | ((11+t)<<10)
    .else
    .hword 0x8000 | (31-t) | ((t-shade)<<5) | ((46-t)<<10)
    .endif
    .set u,u+1
    .endr
    .set v,v+1
    .endr
