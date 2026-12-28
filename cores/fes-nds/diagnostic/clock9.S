@ SPDX-License-Identifier: GPL-3.0-or-later
@ Two position-independent entry points, assembled separately with ARM7
@ defined for the clock driver. Neither CPU needs an external BIOS.
.syntax unified
.arm
.global _start
.ifdef ARM7
.cpu arm7tdmi
_start:
    ldr r4, =0x04000138          @ RTC, three-wire serial
    ldr r5, =0x02010000          @ shared readback buffer
    ldr r6, =0x04000184          @ IPC FIFO
    mov r0, #0x8000
    strh r0, [r6]
    adr r7, leap
    bl set_and_read
    add r5, #8
    adr r7, rollback
    bl set_and_read

    @ Exercise the shared SI interrupt without waiting for a real minute.
    ldr r8, =0x04000214
    mov r0, #128
    str r0, [r8]                 @ acknowledge prior IF bits
    mov r0, #8                   @ enable 32.768 kHz output on /INT
    bl output_mode
    ldr r0, [r8]
    tst r0, #128
    bne fail
    ldr r0, =0x8144
    strh r0, [r4, #-4]           @ RCNT GPIO mode, enable SI falling edges
    mov r9, #512
poll:
    ldr r0, [r8]
    tst r0, #128
    bne edge
    subs r9, #1
    bne poll
fail:
    mov r0, #0
    b reply
edge:
    mov r0, #0
    bl output_mode
    mov r0, #128
    str r0, [r8]
    mov r9, #512
quiet:
    ldr r0, [r8]
    tst r0, #128
    bne fail
    subs r9, #1
    bne quiet
    ldr r0, =0x434c4b37
reply:
    str r0, [r5, #12]
    str r0, [r6, #4]
done:
    b done

set_and_read:
    mov r10, lr
    bl select
    mov r9, #8
write_next:
    ldrb r0, [r7], #1
    bl send
    subs r9, #1
    bne write_next
    bl select                    @ deselect then start a full-date read
    mov r0, #0xa6
    bl send
    mov r9, #0
read_next:
    mov r0, #0
    mov r2, #1
read_bit:
    mov r1, #0x64
    strh r1, [r4]
    bl delay
    mov r1, #0x66
    strh r1, [r4]
    bl delay
    ldrh r1, [r4]
    tst r1, #1
    orrne r0, r2
    lsl r2, #1
    cmp r2, #256
    bne read_bit
    strb r0, [r5, r9]
    add r9, #1
    cmp r9, #7
    bne read_next
    mov r1, #0x72
    strh r1, [r4]
    bx r10

output_mode:
    mov r10, lr
    mov r7, r0
    bl select
    mov r0, #0x46
    bl send
    mov r0, r7
    bl send
    mov r1, #0x72
    strh r1, [r4]
    bx r10

select:
    mov r3, lr
    mov r1, #0x72
    strh r1, [r4]
    bl delay
    mov r1, #0x76
    strh r1, [r4]
    bl delay
    bx r3

send:
    mov r3, lr
    mov r2, #8
write_bit:
    and r1, r0, #1
    orr r1, #0x74
    strh r1, [r4]
    bl delay
    orr r1, #2
    strh r1, [r4]
    bl delay
    lsr r0, #1
    subs r2, #1
    bne write_bit
    bx r3
delay:
    mov r12, #24
pause:
    subs r12, #1
    bne pause
    bx lr
leap:
    .byte 0x26, 0x24, 2, 0x29, 4, 0x12, 0, 0x58
rollback:
    .byte 0x26, 0x23, 0x12, 0x31, 6, 0x23, 0x59, 0x59
.else
.cpu arm946e-s
_start:
    @ Both LCDs stay red on a mismatch or a missing ARM7 reply.
    mov r8, #0x05000000
    mov r0, #31
    str r0, [r8]
    str r0, [r8, #0x400]
    mov r1, #0x04000000
    mov r0, #0x10000
    str r0, [r1]
    add r1, #0x1000
    str r0, [r1]

    ldr r4, =0x04000184
    mov r0, #0x8000
    strh r0, [r4]
wait:
    ldrh r0, [r4]
    tst r0, #0x100
    bne wait
    ldr r0, =0x04100000
    ldr r0, [r0]
    ldr r1, =0x434c4b37
    cmp r0, r1
    bne done
    ldr r5, =0x02010000
    adr r6, expected
    mov r7, #4
compare:
    ldr r0, [r5], #4
    ldr r1, [r6], #4
    cmp r0, r1
    bne done
    subs r7, #1
    bne compare
    ldr r0, =0x434c4b39
    str r0, [r5]
    ldr r0, =0x7fe0              @ cyan above
    str r0, [r8]
    ldr r0, =0x7c1f              @ magenta below
    str r0, [r8, #0x400]
done:
    b done
expected:
    .word 0x04290224,0x00580052   @ noon reads as 0x52 in 24-hour mode
    .word 0x06311223,0x00595963
.endif
.ltorg
