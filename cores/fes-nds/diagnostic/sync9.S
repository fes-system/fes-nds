@ SPDX-License-Identifier: GPL-3.0-or-later
@ Both CPUs must see each line change and their own compare interrupt.
.syntax unified
.ifdef ARM7
.cpu arm7tdmi
.else
.cpu arm946e-s
.endif
.arm
.global _start
_start:
    mov r4, #0x04000000
    ldr r5, =0x02010000
    ldr r0, =0xcd20            @ DISPSTAT LYC=205, compare IRQ
    strh r0, [r4, #4]
    mov r1, #4
    str r1, [r4, #0x214]
first:
    ldrh r0, [r4, #6]
    cmp r0, #202
    bne first
.ifndef ARM7
    mov r0, #212
    strh r0, [r4, #6]          @ omit lines 203..211
.endif
    mov r2, #202
    mov r3, #212
    bl change
    ldr r0, [r4, #0x214]
    tst r0, #4
    bne failed                 @ skipped LYC must not signal
next_frame:
    ldrh r0, [r4, #6]
    cmp r0, #0
    bne next_frame
second:
    ldrh r0, [r4, #6]
    cmp r0, #212
    bne second
    ldr r0, [r4, #0x214]
    tst r0, #4
    beq failed
    str r1, [r4, #0x214]       @ consume previous LYC
.ifdef ARM7
    mov r0, #202
    strh r0, [r4, #6]          @ repeat lines 202..212
.endif
    mov r2, #212
    mov r3, #202
    bl change
compare:
    ldrh r0, [r4, #6]
    cmp r0, #205
    bne compare
    ldr r0, [r4, #0x214]
    tst r0, #4
    beq failed                 @ LYC must also set IF on its second visit
.ifdef ARM7
    mov r0, #7
    str r0, [r5]
.else
peer:
    ldr r0, [r5]
    cmp r0, #7
    bne peer
    mov r0, #0x05000000
    mov r1, #0x03e0
    str r1, [r0]
    str r1, [r0, #0x400]
    mov r0, #0x10000
    str r0, [r4]
    add r4, #0x1000
    str r0, [r4]
.endif
done:
    b done
change:
    ldrh r0, [r4, #6]
    cmp r0, r2
    beq change
    cmp r0, r3
    bxeq lr
failed:
    b failed
.ltorg
