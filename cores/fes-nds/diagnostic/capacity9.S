@ SPDX-License-Identifier: GPL-3.0-or-later
@ Verify the four direct-boot IDs and both plain card ID commands.
.syntax unified
.cpu arm946e-s
.arm
.global _start
_start:
    @ Leave both panels red on a mismatch or a missing reply.
    mov r4, #0x04000000
    mov r5, #0x05000000
    mov r0, #31
    str r0, [r5]
    str r0, [r5, #0x400]
    mov r0, #0x10000
    str r0, [r4]
    add r1, r4, #0x1000
    str r0, [r1]

    @ Header byte 14h declares 128 KiB << n. For 8..256 MiB the
    @ size code is MiB - 1. The 512 MiB code is FEh.
    ldr r6, =0x027ff800
    ldrb r0, [r6, #0x614]
    sub r0, r0, #6
    cmp r0, #6
    bhi done
    mov r7, #8
    lsl r7, r7, r0
    sub r7, r7, #1
    moveq r7, #0xfe
    mov r1, #0xc2
    orr r7, r1, r7, lsl #8
    .irp offset, 0, 4, 0x400, 0x404
        ldr r0, [r6, #\offset]
        cmp r0, r7
        bne done
    .endr

    mov r0, #0x8000
    str r0, [r4, #0x1a0]
    mov r0, #0
    str r0, [r4, #0x1ac]
    mov r0, #0x90
    bl check_word
    mov r0, #0xb8
    bl check_word

    @ The trimmed image ends in "NDS-FES" at 004001F8h. Read the
    @ last three bytes with FF padding, straddle the word boundary
    @ without padding, then check a word wholly beyond the image.
    mov r6, r0
    ldr r8, =0x014000b7
    mov r1, #0xfc
    ldr r7, =0xff534546
    bl read_tail
    mov r1, #0xfb
    ldr r7, =0x5345462d
    bl read_tail
    ldr r8, =0x024000b7
    mov r1, #0
    mvn r7, #0
    bl read_tail

    @ Split the returned ID size byte across two RGB555 channels.
    lsr r0, r6, #8
    and r1, r0, #31
    lsr r2, r0, #5
    lsl r3, r1, #5
    orr r3, r3, r2, lsl #12
    str r3, [r5]
    lsl r3, r1, #10
    orr r3, r3, r2, lsl #2
    str r3, [r5, #0x400]
done:
    b done

read_tail:
    str r1, [r4, #0x1ac]
    mov r0, r8
check_word:
    str r0, [r4, #0x1a8]
    mov r0, #0xa7000000          @ One 32-bit word
    str r0, [r4, #0x1a4]
wait:
    ldr r0, [r4, #0x1a4]
    tst r0, #0x800000
    beq wait
    ldr r1, =0x04100010
    ldr r0, [r1]
    cmp r0, r7
    bne done
    bx lr
.ltorg
