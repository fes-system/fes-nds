@ SPDX-License-Identifier: GPL-3.0-or-later
@ Loop two PCM readers through opposite mixers to separate one-shot
@ capture destinations. Leave the master volume at zero throughout.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r4, =0x04000184
    mov r0, #0x8000
    strh r0, [r4]
wait:
    ldrh r0, [r4]
    tst r0, #0x100
    bne wait
    ldr r5, =0x04100000
    ldr r5, [r5]
    ldr r6, =0x04000400
    mov r0, #0x200
    str r0, [r6, #0x104]         @ neutral bias
    mov r0, #0x8000
    str r0, [r6, #0x100]         @ sound enabled, muted after capture
    str r5, [r6, #4]
    add r0, r5, #16
    str r0, [r6, #0x24]
    mov r0, #4
    str r0, [r6, #0x0c]          @ four words in each loop
    str r0, [r6, #0x2c]
    mov r0, #0xfe00
    str r0, [r6, #0x08]
    str r0, [r6, #0x18]          @ channel 1 clocks capture 0
    mov r0, #0xff00
    str r0, [r6, #0x28]
    str r0, [r6, #0x38]          @ channel 3 clocks capture 1
    add r0, r5, #64
    str r0, [r6, #0x110]
    add r0, r5, #200
    str r0, [r6, #0x118]
    mov r0, #32
    str r0, [r6, #0x114]
    str r0, [r6, #0x11c]
    ldr r0, =0xa800007f          @ channel 0 PCM16, full left
    str r0, [r6]
    ldr r0, =0x887f007f          @ channel 2 PCM8, full right
    str r0, [r6, #0x20]
    mov r1, #2048                @ allow both readers to fill and start
settle:
    subs r1, #1
    bne settle
    ldr r0, =0x8c84
    str r0, [r6, #0x108]         @ start both recorders on the same beat
    ldr r2, =0x8080
    ldr r1, [r6, #0x108]
    cmp r1, r0
    bne failed
busy:
    ldr r1, [r6, #0x108]
    tst r1, r2
    bne busy
    sub r0, r0, r2
    cmp r1, r0
    moveq r0, #1
    beq done
failed:
    mov r0, #0
done:
    mov r1, #0
    str r1, [r6]
    str r1, [r6, #0x20]
    str r0, [r4, #4]
stop:
    b stop
.ltorg
