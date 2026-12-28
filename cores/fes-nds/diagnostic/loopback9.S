@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 publishes signed PCM test patterns, then independently checks both
@ captures in shared memory. The two recorders may start at any phase.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    ldr r4, =0x04000184
    mov r0, #0x8000
    strh r0, [r4]
    ldr r5, =0x02010000
    adr r1, patterns
    mov r2, #0
copy:
    ldr r0, [r1, r2]
    str r0, [r5, r2]
    add r2, #4
    cmp r2, #32
    blo copy
    ldr r7, =0xa5a5a5a5
    add r1, r5, #60
    mov r2, #68                  @ guard, 32 words, guard per recorder
fill:
    str r7, [r1], #4
    subs r2, #1
    bne fill
    str r5, [r4, #4]
    ldr r3, =0x04100000
wait:
    ldrh r0, [r4]
    tst r0, #0x100
    bne wait
    ldr r0, [r3]
    cmp r0, #1
    bne failed

@ Each sample within a loop is distinct. Find the first one and require
@ every subsequent sample in order, even across a source wrap.
.macro verify start, dest, stride, load
    add r1, r5, #\dest
    ldr r0, [r1, #-4]
    cmp r0, r7
    ldreq r0, [r1, #128]
    cmpeq r0, r7
    bne failed
    adr r2, patterns
    add r2, #\start
    \load r0, [r1]
    mov r3, #0
find\@:
    \load r6, [r2, r3]
    cmp r6, r0
    beq found\@
    add r3, #\stride
    cmp r3, #16
    blo find\@
    b failed
found\@:
    mov r8, #128
next\@:
    \load r0, [r1], #\stride
    \load r6, [r2, r3]
    cmp r6, r0
    bne failed
    add r3, #\stride
    and r3, #15
    subs r8, #\stride
    bne next\@
.endm
    verify 0, 64, 2, ldrh
    verify 16, 200, 1, ldrb
    mov r0, #0x03e0
    b result
failed:
    mov r0, #31
result:
    mov r1, #0x05000000
    str r0, [r1]
    str r0, [r1, #0x400]
    mov r1, #0x04000000
    ldr r0, =0x8203
    str r0, [r1, #0x304]
    mov r0, #0x10000
    str r0, [r1]
    add r1, #0x1000
    str r0, [r1]
stop:
    b stop
patterns:
    .hword 0x1234, 0x5678, 0xabcd, 0x9234, 0x0080, 0x7fff, 0x8000, 0xfffe
    .byte 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x7f, 0x01
    .byte 0xd1, 0xc2, 0xb3, 0xa4, 0x95, 0x86, 0x80, 0xff
.ltorg
