/* SPDX-License-Identifier: GPL-2.0-only */
ENTRY(_start)
PHDRS
{
    text PT_LOAD FLAGS(5);
}
SECTIONS
{
    . = 0x00000000;
    .text : {
        *(.text.startup)
        *(.text*)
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
