OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
    . = 0x20000000;
    .text : { *(.text) }
    .dynamic_info ALIGN(8) : { KEEP(*(.dynamic_info)) }
    ASSERT(. - _start < 512, "EBBR BootROM must fit in 511 bytes")
}
