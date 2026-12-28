@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM7 guest checks. For this fixture only the runner maps the second
@ word of this executable at the read-only IRQ vector (0x18).
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    b init7
vector:
    bx r10
init7:
    ldr r4, =0x02010004
    mov r5, sp
    mov r6, lr
    mov r7, #0
    mov r8, #0x04000000
    ldr r9, =0x0380ff80
    ldr r10, =irq7
    mov r12, #1
    str r12, [r4]
    @ Read master and bias on consecutive beats, then swap through bias.
    add r0, r8, #0x500
    ldr r1, =0x807f
    str r1, [r0]
    ldr r2, =0x301
    str r2, [r0, #4]
    ldmia r0, {r3,r11}
    cmp r1, r3
    cmpeq r2, r11
    bne fail7
    add r0, #4
    mov r3, #0x200
    swp r11, r3, [r0]
    ldr r1, [r0]
    cmp r11, r2
    cmpeq r1, r3
    bne fail7
    mov r0, #0x8000
    str r0, [r8, #0x184]          @ enable IPC FIFO
    mov r0, #8
    strh r0, [r8, #4]             @ VBlank IRQ
    ldr r0, =0x109                @ DMA0, timer 0 and VBlank
    str r0, [r8, #0x210]
    mov r0, #1
    str r0, [r8, #0x208]
    ldr r0, =0x00c0f800
    str r0, [r8, #0x100]
    mov r0, #0x80
    strb r0, [r8, #0x301]         @ HALT until timer 0 fires
    tst r7, #8
    beq fail7

    mov r12, #2
    str r12, [r4]
wait_request:
    ldr r0, [r8, #0x184]
    tst r0, #0x100
    bne wait_request
    ldr r0, =0x04100000
    ldr r0, [r0]
    ldr r1, =0x02011000
    cmp r0, r1
    bne fail7
    mov r12, #3
    str r12, [r4]
    str r0, [r8, #0xb0]
    ldr r11, =0x03801000
    str r11, [r8, #0xb4]
    ldr r0, =0xc4000008           @ DMA0 immediate, eight words with IRQ
    str r0, [r8, #0xb8]
wait_dma:
    tst r7, #0x100
    beq wait_dma
    mov r0, r11
    ldr r1, =0x91ed0000
    mov r2, #8
check_copy:
    ldr r3, [r0], #4
    cmp r3, r1
    bne fail7
    add r1, #1
    subs r2, #1
    bne check_copy
    @ ARM9 granted C as work RAM before the IPC request. Change one
    @ high byte (including bit 15) and one low byte in the other half.
    mov r0, #0x06000000
    ldr r1, =0x55cc7fa5
    str r1, [r0]
    mov r2, #0x80
    strb r2, [r0, #1]
    mov r2, #0x36
    strb r2, [r0, #2]
    ldr r2, [r0]
    ldr r3, =0x553680a5
    cmp r2, r3
    bne fail7
    ldr r0, [r11]
    eor r0, #0x70000000
    str r0, [r8, #0x188]
    mov r12, #4
    str r12, [r4]
wait_blank:
    tst r7, #1
    beq wait_blank
    mov r0, #0
    str r0, [r8, #0x208]
    cmp r5, sp
    cmpeq r6, lr
    bne fail7
    mrs r0, cpsr
    and r0, #0xbf
    cmp r0, #0x1f
    bne fail7

.include "diagnostic/probe_shift.inc"
    ldr r0, =0x37534150
    str r0, [r4]
done7:
    b done7

irq7:
    cmp sp, r9
    bne bad_irq7
    stmdb sp!, {r0-r2,lr}
    mrs r0, cpsr
    and r0, #0xbf
    cmp r0, #0x92
    bne bad_irq7
    mrs r0, spsr
    and r0, #0xbf
    cmp r0, #0x1f
    bne bad_irq7
    ldr r1, [r8, #0x214]
    ldr r2, [r8, #0x210]
    ands r1, r1, r2
    beq bad_irq7
    tst r1, #8
    movne r0, #0
    strne r0, [r8, #0x100]
    str r1, [r8, #0x214]
    orr r7, r7, r1
    ldmia sp!, {r0-r2,lr}
    subs pc, lr, #4
bad_irq7:
    mov r12, #0xff
bad_shift:
fail7:
    ldr r0, =0xbad70000
    orr r0, r0, r12
    str r0, [r4]
    b done7
.ltorg
