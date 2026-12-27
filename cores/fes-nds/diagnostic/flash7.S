@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 (save9.S) provides the pattern and checks all 256 returned bytes.
@ ARM7 identifies the flash, checks sleep and programs only an erased page.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r4, =0x040001a0           @ AUXSPICNT
    ldr r5, =0x04000184           @ IPCFIFOCNT
    mov r0, #0x8000
    strh r0, [r5]
request:
    ldrh r0, [r5]
    tst r0, #0x100
    bne request
    ldr r0, =0x04100000
    ldr r6, [r0]

    mov r0, #0x9f                 @ JEDEC identification
    bl send
    bl dummy
    cmp r0, #0x20
    bne failed
    bl dummy
    cmp r0, #0x40
    bne failed
    mov r0, #0
    bl last
    cmp r0, #0x12
    blo failed
    cmp r0, #0x14
    bhi failed
    mov r8, #1
    lsl r8, r8, r0
    sub r8, #256                  @ first address of the last page

    mov r0, #0xb9                 @ no response to RDSR in deep power-down
    bl last
    bl delay
    bl status
    cmp r0, #255
    bne failed
    mov r0, #0xab
    bl last
    bl delay
    bl status
    cmp r0, #0
    bne failed
    mov r11, #2                   @ existing record, unless found blank

read_page:
    mov r0, #0x0b                 @ FAST READ has a dummy byte after A7..A0
    bl address
    bl dummy
    add r9, r6, #256
    mov r10, #255
    mov r7, #256
read:
    bl dummy
    strb r0, [r9], #1
    and r10, r10, r0
    subs r7, #1
    bne read
    mov r0, #0
    strh r0, [r4]
    cmp r11, #1
    beq reply
    cmp r10, #255
    bne reply                     @ leave nonblank data alone, even on mismatch

    mov r0, #6
    bl last
    bl status
    cmp r0, #2                    @ WEL
    bne failed
    mov r0, #2                    @ NOR PAGE PROGRAM
    bl address
    mov r7, #0
program:
    ldrb r0, [r6, r7]
    add r7, #1
    cmp r7, #256
    beq finish
    bl send
    b program
finish:
    bl last
    bl status
    cmp r0, #1                    @ WIP, no WEL
    bne failed
    mov r7, #128
busy:
    bl status
    cmp r0, #0
    moveq r11, #1
    beq read_page
    cmp r0, #1
    bne failed
    subs r7, #1
    bne busy
failed:
    mov r11, #0
reply:
    mov r0, #0
    strh r0, [r4]
    str r11, [r5, #4]
halt:
    b halt

delay:
    mov r0, #2048
spin:
    subs r0, #1
    bne spin
    bx lr
address:
    mov r12, lr
    bl send
    lsr r0, r8, #16
    bl send
    lsr r0, r8, #8
    bl send
    mov r0, r8
    mov lr, r12
    b send
status:
    mov r12, lr
    mov r0, #5
    bl send
    mov r0, #0
    mov lr, r12
    b last
dummy:
    mov r0, #0
send:
    ldr r1, =0xa040
    b exchange
last:
    ldr r1, =0xa000
exchange:
    strh r1, [r4]
    strb r0, [r4, #2]
wait:
    ldrh r1, [r4]
    tst r1, #0x80
    bne wait
    ldrb r0, [r4, #2]
    bx lr
.ltorg
