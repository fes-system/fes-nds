@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM7 initializes erased pages only. An existing record is always read-only.
.syntax unified
.cpu arm7tdmi
.arm
.global _start
_start:
    ldr r4, =0x040001a0           @ AUXSPICNT
    ldr r5, =0x04000184           @ IPCFIFOCNT
    mov r0, #0x8000
    strh r0, [r5]
wait_request:
    ldrh r0, [r5]
    tst r0, #0x100
    bne wait_request
    ldr r0, =0x04100000
    ldr r6, [r0]
    mov r11, #0                   @ set after both page writes complete
    bl status
    cmp r0, #0
    bne failed

read_record:
    mov r0, #3
    bl spi
    mov r0, #0x7f
    bl spi
    mov r0, #0x80
    bl spi
    add r9, r6, #256
    mov r10, #255
    mov r7, #256
read_byte:
    mov r0, #0
    bl spi
    strb r0, [r9], #1
    and r10, r10, r0
    subs r7, #1
    bne read_byte
    mov r0, #0
    strh r0, [r4]                 @ deselect after the held read
    cmp r11, #1
    beq reply
    cmp r10, #255
    movne r11, #2                 @ a nonblank record must survive untouched
    bne reply

    ldr r8, =0x7f80               @ cross a high address byte at the page boundary
    mov r7, #0
page:
    mov r0, #6                    @ WREN
    bl last
    bl status
    cmp r0, #2                    @ WEL set, WIP clear
    bne failed
    mov r0, #2                    @ WRITE
    bl spi
    lsr r0, r8, #8
    bl spi
    mov r0, r8
    bl spi
write_byte:
    ldrb r0, [r6, r7]
    add r7, #1
    tst r7, #127
    beq page_end
    bl spi
    b write_byte
page_end:
    bl last
    bl status
    cmp r0, #1                    @ WIP set and WEL consumed
    bne failed
    mov r10, #128
poll:
    bl status
    cmp r0, #0
    beq ready
    cmp r0, #1
    bne failed
    subs r10, #1
    bne poll
failed:
    mov r11, #0
    b reply
ready:
    add r8, #128
    cmp r7, #256
    bne page
    mov r11, #1
    b read_record
reply:
    mov r0, #0
    strh r0, [r4]
    str r11, [r5, #4]
done:
    b done

status:
    mov r12, lr
    mov r0, #5                    @ RDSR
    bl spi
    mov r0, #0
    bl last
    bx r12
spi:
    ldr r1, =0xa040               @ hold CS after transfer
    b send
last:
    mov r1, #0xa000
send:
    strh r1, [r4]
    strb r0, [r4, #2]
serial_busy:
    ldrh r1, [r4]
    tst r1, #128
    bne serial_busy
    ldrb r0, [r4, #2]
    bx lr
.ltorg
