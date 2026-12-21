# Startup for BriansRISCV bare-metal programs: every hart gets a 16 KB stack.
    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    la    sp, _stack_top
    slli  t0, a0, 14
    sub   sp, sp, t0
    call  main
1:  j     1b
