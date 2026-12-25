/* SPDX-License-Identifier: GPL-2.0-only */
ENTRY(_start)
PHDRS
{
    text PT_LOAD FLAGS(5);
    stack PT_GNU_STACK FLAGS(6);
}
SECTIONS
{
    . = 0x00010000;
    .text : {
        *(.text.startup)
        *(.text*)
        *(.rodata*)
    } :text
    /DISCARD/ : {
        *(.comment)
        *(.note*)
        *(.ARM.attributes)
        *(.ARM.exidx*)
        *(.ARM.extab*)
        *(.eh_frame*)
    }
}
