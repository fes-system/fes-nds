@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 prepares two EEPROM pages and independently checks ARM7's readback.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    ldr r4, =0x04000184
    mov r0, #0x8000
    strh r0, [r4]                 @ FIFO enable
    ldr r1, =0x04000204
    mov r0, #0x0800
    strh r0, [r1]                 @ ARM7 owns the card slot
    ldr r5, =0x02010000
    mov r6, #0
    mov r7, #0x53
pattern:
    strb r7, [r5, r6]
    add r7, #37
    add r6, #1
    cmp r6, #256
    bne pattern
    str r5, [r4, #4]              @ request includes shared RAM address
wait_reply:
    ldrh r0, [r4]
    tst r0, #0x100
    bne wait_reply
    ldr r0, =0x04100000
    ldr r0, [r0]
    cmp r0, #1
    moveq r3, #0x03e0             @ green means programmed and verified
    beq verify
    cmp r0, #2
    bne failed
    mov r3, #0x7c00               @ blue means restored and verified
verify:
    add r6, r5, #256
    mov r7, #256
compare:
    ldrb r0, [r5], #1
    ldrb r1, [r6], #1
    cmp r0, r1
    bne failed
    subs r7, #1
    bne compare
    b display
failed:
    mov r3, #31                   @ red for an invalid reply or any bad byte
display:
    mov r0, #0x05000000
    str r3, [r0]
    str r3, [r0, #0x400]          @ palette entry zero on both engines
    mov r0, #0x04000000
    mov r1, #0x10000
    str r1, [r0]
    add r0, #0x1000
    str r1, [r0]
done:
    b done
.ltorg
