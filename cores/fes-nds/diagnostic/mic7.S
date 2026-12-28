@ SPDX-License-Identifier: GPL-3.0-or-later
@ Read AUX immediately after each key change, before the next audio tick.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r1, =0x040001c0             @ SPICNT
    mov r0, #0x8800
    strh r0, [r1]
    mov r0, #2                      @ power register 2, mic enable
    bl transfer
    mov r0, #0x8000
    strh r0, [r1]
    mov r0, #1
    bl transfer

    ldr r4, =0x04000130             @ KEYINPUT, active low
    mov r5, #1                      @ A while M is held, B on release
wait_key:
    ldrh r0, [r4]
    tst r0, r5
    bne wait_key
    ldr r0, =0x8a01                 @ touchscreen, 2 MHz, hold select
    strh r0, [r1]
    mov r0, #0xe4                   @ 12-bit single-ended AUX
    bl transfer
    mov r0, #0
    bl transfer
    mov r6, r0, lsl #8
    ldr r0, =0x8201
    strh r0, [r1]
    mov r0, #0
    bl transfer
    orr r6, r0
    lsr r6, #3
    cmp r5, #2
    beq released
    @ 560190 bus ticks advance the LFSR 547 times to 0xea50.
    cmp r6, #0x250                  @ signed low 12 bits plus ADC midpoint
    bne fail
    mov r5, #2
    b wait_key
released:
    cmp r6, #0x800                  @ silence, not the last noise sample
    moveq r0, #1
    beq reply
fail:
    mov r0, #2
reply:
    ldr r1, =0x02010004             @ lid9 displays the result on both LCDs
    str r0, [r1]
stop:
    b stop

transfer:
    strh r0, [r1, #2]
busy:
    ldrh r2, [r1]
    tst r2, #0x80
    bne busy
    ldrh r0, [r1, #2]
    bx lr
