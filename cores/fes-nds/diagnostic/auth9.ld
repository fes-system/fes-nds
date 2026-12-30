/* SPDX-License-Identifier: GPL-3.0-or-later */
ENTRY(_start)
MEMORY { bios (rx) : ORIGIN = 0xffff0000, LENGTH = 64K }
SECTIONS {
    .text : { KEEP(*(.text.reset)) *(.text*) *(.rodata*) *(.data.rel.ro*) } > bios
    .writable : { *(.data*) *(.bss*) *(COMMON) } > bios
    ASSERT(SIZEOF(.writable) == 0, "verifier contains uninitialized or writable global state")
    /DISCARD/ : { *(.ARM.exidx*) *(.ARM.extab*) }
}
