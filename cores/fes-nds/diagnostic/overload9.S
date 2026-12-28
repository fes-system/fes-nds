@ SPDX-License-Identifier: GPL-3.0-or-later
@ Overfill the geometry list, exhaust each row's budget, then swap to
@ an empty list. A failed register check withholds the following swap.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    mov r8, #0x04000000
    ldr r0, =0x820f
    str r0, [r8, #0x304]
    ldr r0, =0x7fff
    str r0, [r8, #0x354]
    ldr r0, =0x10108
    str r0, [r8]
    ldr r0, =0x001f00c0           @ opaque, both orientations
    str r0, [r8, #0x4a4]
    mov r0, #0
    str r0, [r8, #0x500]          @ BEGIN_VTXS, independent triangles

    @ The three corners span the full height of the default viewport.
    ldr r1, =0x1000f000
    ldr r2, =0xf000f000
    ldr r3, =0xf0001000
    ldr r4, =2052                @ four visible triangles beyond capacity
submit:
    str r1, [r8, #0x48c]
    str r0, [r8, #0x48c]
    str r2, [r8, #0x48c]
    str r0, [r8, #0x48c]
    str r3, [r8, #0x48c]
    str r0, [r8, #0x48c]
    subs r4, #1
    bne submit
    @ A degenerate triangle after saturation must still be culled.
    .rept 6
    str r0, [r8, #0x48c]
    .endr
    str r0, [r8, #0x504]
    bl drain
    ldr r4, [r8, #0x604]          @ RAM_COUNT, 6144 vertices, 2048 polygons
    ldr r5, =0x18000800
    cmp r4, r5
    bne stop
    ldrh r4, [r8, #0x60]          @ overflow only, before scanout
    cmp r4, #0x2000
    bne stop
    str r0, [r8, #0x540]
    bl drain

    @ Keep overflow latched into frame two. At VCOUNT 190 the final
    @ visible row has been built and no further late pulses are due.
wait_rows:
    ldrh r4, [r8, #6]
    cmp r4, #190
    bne wait_rows
    ldrh r4, [r8, #0x60]
    cmp r4, #0x3000
    bne stop
    mov r4, #0x1000
    strh r4, [r8, #0x60]          @ clear late only
    ldrh r4, [r8, #0x60]
    cmp r4, #0x2000
    bne stop
    strh r4, [r8, #0x60]          @ clear overflow
    ldrh r4, [r8, #0x60]
    cmp r4, #0
    bne stop
    str r0, [r8, #0x540]          @ the next frame must stay empty
stop:
    b stop
drain:
    ldr r4, [r8, #0x600]
    tst r4, #0x08000000
    bne drain
    bx lr
