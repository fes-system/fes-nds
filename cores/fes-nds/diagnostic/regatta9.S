@ SPDX-License-Identifier: GPL-3.0-or-later
@ Regatta. Both LCDs receive the same fleet. Reserve HBlank only on B.
.syntax unified
.cpu arm946e-s
.arm
.global _start

.macro upload label, target, stride
    ldr r0, =\label
    ldr r1, =\target
    add r2, r1, #\stride
    ldr r3, =\label\()_end
1:  ldr r4, [r0], #4
    str r4, [r1], #4
    str r4, [r2], #4
    cmp r0, r3
    bne 1b
.endm

_start:
    mov r8, #0x04000000
    add r9, r8, #0x1000
    ldr r0, =0x8203
    str r0, [r8, #0x304]
    ldr r0, =0x84848281           @ A,C are BG, B,D are OBJ
    str r0, [r8, #0x240]
    upload scenery, 0x06000000, 0x200000
    upload chart,   0x06004000, 0x200000
    upload boats,   0x06400000, 0x200000
    upload sky,     0x05000000, 0x400
    upload sails,   0x05000200, 0x400
    upload fleet,   0x07000000, 0x400
    ldr r0, =0x0803               @ 4bpp BG0 map at 16 KiB, behind the boats
    strh r0, [r8, #8]
    strh r0, [r9, #8]
    ldr r0, =0x11110
    str r0, [r8]
    orr r0, #0x800000
    str r0, [r9]
    mov r10, #0

visible:
    ldrh r0, [r8, #6]
    cmp r0, #192
    bhs visible
blank:
    ldrh r0, [r8, #6]
    cmp r0, #192
    blo blank
    ldr r0, [r8, #0x130]
    tst r0, #1                    @ Hold A to reverse the wind.
    ldr r11, =0xc0004000
    orreq r11, #0x10000000        @ flip the flag around the mast
    and r7, r10, #8               @ switch wave every eight VBlanks
    add r10, #1
    ldr r2, =0x070000a8           @ flag entries start at OBJ 21
    add r3, r2, #0x400
    mov r5, #32
lane:
    mov r6, #0
boat:
    orr r0, r11, r5
    orr r0, r0, r6, lsl #16
    add r1, r7, #24
    lsl r1, #2                    @ tile 96 or 128
    str r0, [r2], #4
    str r1, [r2], #4
    str r0, [r3], #4
    str r1, [r3], #4
    eor r7, #8
    add r6, #32
    cmp r6, #224
    blo boat
    add r2, #168
    add r3, #168
    add r5, #40
    cmp r5, #192
    blo lane
    b visible
.ltorg

@ Each lane uses four passes over seven 64x32 fields. Only the central
@ 32 columns carry ink. Transparent margins still use the OBJ budget.
fleet:
    .irp y,32,72,112,152
    .irp part,0,1,2,3
    .irp col,0,1,2,3,4,5,6
    .word 0xc0004000 | (\col<<21) | \y
    .word (\part*32) | (((\col + (\y-32)/40)&3)<<12)
    .endr
    .endr
    .endr
    .rept 16
    .word 0x200,0
    .endr
fleet_end:

.macro rgb r,g,b
    .hword (\r) | ((\g)<<5) | ((\b)<<10)
.endm
sky:
    rgb 0,0,0
    rgb 10,8,21
    rgb 15,10,23
    rgb 22,12,23
    rgb 28,15,21
    rgb 31,19,17
    rgb 31,24,16
    rgb 31,27,19
    rgb 31,30,23
    rgb 9,10,18
    rgb 6,7,14
    rgb 30,21,24
    .space 8
    .irp depth,0,1,2,3
    rgb 0,0,0
    rgb 2,17-\depth*2,22-\depth*2
    rgb 2,15-\depth*2,21-\depth*2
    rgb 6,20-\depth*2,24-\depth*2
    rgb 18,26-\depth*2,27-\depth
    .space 22
    .endr
sky_end:

sails:
    .irp shade,0,1,2,3
    rgb 0,0,0
    rgb 2,4,9                     @ ink
    rgb 13,6,9                    @ hull
    rgb 29,13,8
    rgb 31,29,21                  @ canvas
    rgb 21,23,26
    rgb 2,9,15                    @ wake
    rgb 18,29,30
    rgb 31,8,4                    @ pennant
    rgb 31,22,3
    rgb 31,31,26
    .if \shade==0
    rgb 30,8,8
    .elseif \shade==1
    rgb 5,22,19
    .elseif \shade==2
    rgb 31,19,3
    .else
    rgb 17,11,26
    .endif
    .space 8
    .endr
sails_end:

@ Assemble each group of eight 4bpp texels in native tile order.
.macro tile shader
    .irp ty,0,1,2,3,4,5,6,7
    .set v,base_y+\ty
    .set packed,0
    .irp tx,0,1,2,3,4,5,6,7
    .set u,base_x+\tx
    \shader
    .set packed,packed|(ink<<(4*\tx))
    .endr
    .word packed
    .endr
.endm

.macro boat_ink
    .set ink,0
    .if piece==0
        .if v==0 && u>=30 && u<=33
            .set ink,9
        .elseif v<21 && u>=31 && u<=32
            .set ink,1
        .elseif v>=21 && v<=26 && u>=v-3 && u<=66-v
            .set ink,1
            .if v==22
                .set ink,3
            .elseif v==24 && (u&3)==0
                .set ink,4
            .elseif v>22 && v<26
                .set ink,2
            .endif
        .elseif v==27 && u>=19 && u<44
            .set ink,6
        .elseif v==28 && ((u>=17 && u<26) || (u>=39 && u<46))
            .set ink,7
        .elseif v==30 && u>=24 && u<35
            .set ink,6
        .endif
    .elseif piece==1
        .if v>=8 && v<=19 && u<=29 && u>=37-v
            .set ink,4
            .if (v>=10 && v<=12) || v>=18
                .set ink,11
            .elseif u==29
                .set ink,5
            .endif
        .endif
    .elseif piece==2
        .if v>=9 && v<=19 && u>=34 && u<=v+25
            .set ink,5
            .if u==v+25 || v==19
                .set ink,4
            .elseif v==15 || v==16
                .set ink,11
            .endif
        .endif
    .elseif u>=33 && u<=45
        .set fy,v-1-((((u-33)>>2)&1)^(piece-3))
        .if fy>=0 && fy<6 && (u<=42 || fy<45-u || fy>u-40)
            .set ink,8
            .if u==35 || u==36
                .set ink,10
            .elseif fy<3
                .set ink,9
            .endif
        .endif
    .endif
.endm
boats:
    .set piece,0
    .rept 5
    .set n,0
    .rept 32
    .set base_x,(n&7)*8
    .set base_y,(n>>3)*8
    tile boat_ink
    .set n,n+1
    .endr
    .set piece,piece+1
    .endr
boats_end:

.macro landscape
    .if n<128
        .set ink,1+v/5
        .set hill,(u+19)&63
        .set ridge,(u+28)&127
        .if v>=24 && hill>28-4*(v-24) && hill<36+4*(v-24)
            .set ink,10
        .elseif v>=18 && ridge>58-6*(v-18) && ridge<70+6*(v-18)
            .set ink,9
        .elseif (u-188)*(u-188)+(v-16)*(v-16)<=81
            .set ink,8
        .elseif (v==7 || v==9 || v==17) && ((u+7*v)&127)<30
            .set ink,11
        .endif
    .else
        .set ripple,(u+5*v)&31
        .set ink,1
        .if (v&7)==2 && ripple<10
            .set ink,4
        .elseif (v&3)==3 && ripple<19
            .set ink,3
        .elseif (v&7)<2 || (v&7)==5
            .set ink,2
        .endif
    .endif
.endm
scenery:
    .set n,0
    .rept 148
    .if n<128
        .set base_x,(n&31)*8
        .set base_y,(n>>5)*8
    .else
        .set base_x,(n&3)*8
        .set base_y,((n-128)>>2)*8
    .endif
    tile landscape
    .set n,n+1
    .endr
scenery_end:

chart:
    .set n,0
    .rept 768
    .if n<128
        .hword n
    .else
        .set band,(n-128)/32
        .hword ((1+band/5)<<12) | (128+4*(band%5)+(n&3))
    .endif
    .set n,n+1
    .endr
chart_end:
