@ SPDX-License-Identifier: GPL-3.0-or-later
@ Both CPUs call BIOS services in ARM and Thumb state using the normal
@ callback slots. Both IRQ handlers run in ARM state. No vectors are replaced.
.syntax unified
.ifdef ARM7
.cpu arm7tdmi
.equ flags, 0x0380fff8
.equ result, 0x02010004
.else
.cpu arm946e-s
.equ flags, 0x03003ff8
.equ result, 0x02010000
.endif
.arm
.global _start
_start:
    ldr r4, =result
    mov r5, sp
    mov r6, #0x04000000
    ldr r7, =flags
    mov r0, #0
    str r0, [r7]
    str r0, [r4, #8]            @ IRQ count
    adr r1, on_vblank
    str r1, [r7, #4]
    mov r0, #1
    str r0, [r4]                @ milestone
    mvn r0, #100                @ -101 / 7 = -14, remainder -3
    mov r1, #7
    swi 0x090000
    cmn r0, #14
    cmneq r1, #3
    bne failed
    mov r0, #2
    str r0, [r4]
    mov r0, #8
    strh r0, [r6, #4]
    mov r0, #1
    str r0, [r6, #0x214]
    str r0, [r6, #0x210]
    str r0, [r6, #0x208]
    swi 0x050000
    ldr r0, [r4, #8]
    cmp r0, #1
    cmpeq sp, r5
    bne failed
    mov r0, #3
    str r0, [r4]
    adr r0, thumb_entry
    add r0, #1
    bx r0
.thumb
thumb_entry:
    movs r0, #225
    swi 0x0d
    cmp r0, #15
    bne thumb_failed
    movs r0, #4
    str r0, [r4]
    swi 0x05
    ldr r0, [r4, #8]
    cmp r0, #2
    bne thumb_failed
    adr r0, returned
    bx r0
thumb_failed:
    adr r0, failed
    bx r0
.balign 4
.arm
returned:
    cmp sp, r5
    bne failed
    mov r0, #0
    str r0, [r6, #0x208]
    ldr r1, [r7]
    tst r1, #1
    bne failed
    mov r0, #5
    str r0, [r4]
.ifdef ARM7
    b done
.else
    mov r0, #0x10000
    str r0, [r6]
    add r1, r6, #0x1000
    str r0, [r1]
    mov r2, #0x05000000
    mov r0, #0x03e0
    str r0, [r2]
    mov r1, #31
    str r1, [r2, #0x400]
wait_peer:
    ldr r1, [r4, #4]
    cmp r1, #5
    bne wait_peer
    str r0, [r2, #0x400]
.endif
done:
    b done
failed:
    b failed
on_vblank:
    @ A BIOS call can be interrupted. Only use the scratch registers
    @ saved by the IRQ dispatcher, without assuming the caller's state.
    ldr r2, =0x04000214
    ldr r0, [r2]
    and r0, #1
    str r0, [r2]
    ldr r2, =flags
    ldr r1, [r2]
    orr r1, r0
    str r1, [r2]
    ldr r2, =result
    ldr r1, [r2, #8]
    add r1, r0
    str r1, [r2, #8]
    bx lr
.ltorg
