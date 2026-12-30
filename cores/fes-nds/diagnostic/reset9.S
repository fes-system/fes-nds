@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 reset image for the open DSi storage bring-up pair.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    b reset
    .rept 7
    b stop
    .endr
reset:
    ldr r0, =0x04004008
    mov r1, #0x8000
    str r1, [r0]                 @ select 16 MiB main RAM
    ldr r0, =0x02000200
    ldr r1, =0x39524459
    str r1, [r0, #4]             @ ARM9 ready
wait7:
    ldr r2, [r0, #16]
    cmp r2, #1
    bne wait7
    ldr r3, =0x02000000
    mov r4, #256
    mov r5, #0
sum:
    ldrh r6, [r3], #2
    add r5, r5, r6
    subs r4, #1
    bne sum
    str r5, [r0, #8]
    ldr r1, =0x39444f4e
    str r1, [r0, #12]
stop:
    b stop
