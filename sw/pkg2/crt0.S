# Startup for BriansOmnibus dies: 16 KB of stack per core, traps end the run.
    .section .text.init, "ax"
    .globl _start
_start:
    li      t0, 0x2000            # floating point on
    csrs    mstatus, t0
    csrr    a0, mhartid
    andi    a0, a0, 3
    la      sp, _stack_top
    slli    t0, a0, 14
    sub     sp, sp, t0
    la      t0, trap
    csrw    mtvec, t0
    call    main
1:  wfi
    j       1b
    .align  2
trap:
    li      t0, 0x100000
    csrr    t1, mcause
    andi    t1, t1, 0x7f
    ori     t1, t1, 0x400
    slli    t1, t1, 16
    li      t2, 0x3333
    or      t1, t1, t2
    sw      t1, 0(t0)
    j       1b
