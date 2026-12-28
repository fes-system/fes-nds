@ SPDX-License-Identifier: GPL-3.0-or-later
@ Both CPUs continuously publish the active-high keys they see.
.syntax unified
.arm
.global _start
_start:
.ifdef LID_TEST
    mov r5, #0x04000000
.ifdef ARM7
    mov r6, #0x400000
    str r6, [r5, #0x210]        @ IE22, lid open
    mov r7, #0x220
    str r7, [r5, #0x504]        @ audible bias, both channels +2048
.else
    ldr r6, =0x8203             @ LCDs on, engine A on top
    str r6, [r5, #0x304]
    mov r6, #0x10000
    str r6, [r5]
    add r5, r5, #0x1000
    str r6, [r5]
    mov r5, #0x05000000
    mov r6, #0x7c00             @ blue top, green bottom
    str r6, [r5]
    mov r6, #0x3e0
    str r6, [r5, #0x400]
.endif
.endif
    ldr r0, =0x04000130
.ifdef ARM7
    ldr r1, =0x02010004
    ldr r8, =0x040001c0
    ldr r9, =0x00028800          @ PMIC register 2, hold chip select
    bl spi
    ldr r9, =0x00018000          @ enable mic at default gain
    bl spi
.else
    ldr r1, =0x02010000
.endif
    ldr r4, =0x3ff
repeat:
    ldrh r2, [r0]
    eor r2, r2, r4
.ifdef ARM7
    ldrh r3, [r0, #6]
    tst r3, #0x80                @ EXTKEYIN lid is active high
    orrne r2, r2, #0x1000
    mvn r3, r3
    and r3, r3, #3
    orr r2, r2, r3, lsl #10
.endif
    orr r2, r2, #0x80000000
    str r2, [r1]
.ifdef ARM7
    ldr r9, =0x00e58a00          @ single-ended 12-bit mic conversion
    bl spi
    mov r9, #0x8a00
    bl spi
    mov r11, r10, lsl #8
    mov r9, #0x8200
    bl spi
    orr r11, r11, r10
    mov r11, r11, lsr #3
    orr r11, r11, #0x80000000
    str r11, [r1, #4]            @ publish converted sample at 02010008
.endif
.ifdef LID_TEST
.ifdef ARM7
    bic r7, r2, #0x80000000
    cmp r7, #0x1000             @ lid alone, never a button combination
    bne repeat
    str r6, [r5, #0x214]        @ clear any earlier lid event
    mov r7, #0xc0
    strb r7, [r5, #0x301]       @ HALTCNT sleep
.endif
.endif
    b repeat

.ifdef ARM7
spi:
    str r9, [r8]                 @ SPICNT + SPIDATA
1:  ldr r10, [r8]
    tst r10, #0x80
    bne 1b
    mov r10, r10, lsr #16
    bx lr
.endif
