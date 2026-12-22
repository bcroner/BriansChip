# Directed test: UART interrupt through the PLIC, to M mode and to S mode.
#
# 1. M mode: PLIC source 1 (UART) enabled for context 0 (hart 0 M). Setting
#    IER.ETBEI raises THR-empty at once; the trap must be a machine external
#    interrupt, the claim must return 1 and IIR must report THR empty. The
#    handler clears IER and completes; exactly one interrupt must arrive.
# 2. S mode: SEI delegated, source 1 enabled for context 1 (hart 0 S) only.
#    The same sequence must arrive as a supervisor external interrupt.
# 3. Regression: csrc mip while the PLIC drives SEIP must not latch SEIP.
# Also prints "irq ok" through the UART.

    .equ FINISHER, 0x00100000
    .equ UART, 0x10000000
    .equ PLIC, 0x0C000000

    .section .text
    .globl _start
_start:
    csrr  t0, mhartid
    bnez  t0, park
    la    t0, mtrap
    csrw  mtvec, t0
    li    t0, -1
    csrw  pmpaddr0, t0
    li    t0, 0x1F
    csrw  pmpcfg0, t0

    li    s0, UART
    li    t0, 0x03
    sb    t0, 3(s0)                 # LCR: 8N1
    li    t0, 0x01
    sb    t0, 2(s0)                 # FCR: FIFOs on

    li    s2, PLIC
    li    t0, 1
    sw    t0, 4(s2)                 # priority[1] = 1
    li    t1, 0x2000
    add   t1, t1, s2
    li    t0, 2
    sw    t0, 0(t1)                 # context 0 enables source 1
    li    t1, 0x200000
    add   t1, t1, s2
    sw    zero, 0(t1)               # context 0 threshold 0

    li    s3, 0                     # M interrupts seen
    li    t0, 0x800
    csrs  mie, t0                   # MEIE
    csrsi mstatus, 8                # MIE
    li    t0, 0x02
    sb    t0, 1(s0)                 # IER.ETBEI: interrupt now
    li    s5, 200                   # delay (s5: the handlers leave it alone)
1:  addi  s5, s5, -1
    bnez  s5, 1b
    li    t0, 1
    bne   s3, t0, fail
    csrci mstatus, 8

    # ---- S mode
    li    t1, 0x2000
    add   t1, t1, s2
    sw    zero, 0(t1)               # context 0: nothing
    li    t0, 2
    sw    t0, 0x80(t1)              # context 1 enables source 1
    li    t1, 0x201000
    add   t1, t1, s2
    sw    zero, 0(t1)               # context 1 threshold 0
    li    t0, 0x200
    csrs  mideleg, t0               # delegate SEI

    # Regression: a read-modify-write of mip while the PLIC drives SEIP must
    # not latch SEIP into mip's software bit. Raise the source (S context,
    # taken neither in M nor yet in S), csrc mip, silence, claim and complete
    # it, then SEIP must read 0.
    li    t0, 0x02
    sb    t0, 1(s0)                 # IER.ETBEI: PLIC raises SEIP
    li    s5, 50
1:  addi  s5, s5, -1
    bnez  s5, 1b
    csrr  t0, mip
    andi  t0, t0, 0x200
    beqz  t0, fail                  # SEIP should be visible now
    li    t0, 0x20
    csrc  mip, t0                   # RMW of mip (clears STIP)
    sb    zero, 1(s0)               # IER = 0: the line drops
    li    t1, 0x201004
    add   t1, t1, s2
    lw    t2, 0(t1)                 # claim (the PLIC keeps it pending until then)
    sw    t2, 0(t1)                 # and complete
    li    s5, 50
1:  addi  s5, s5, -1
    bnez  s5, 1b
    csrr  t0, mip
    andi  t0, t0, 0x200
    bnez  t0, fail                  # SEIP must be gone: nothing pending in the PLIC
    la    t0, strap
    csrw  stvec, t0
    li    t0, 0x200
    csrs  sie, t0                   # SEIE
    li    t0, 0x1800
    csrc  mstatus, t0
    li    t0, 0x0800
    csrs  mstatus, t0               # MPP = S
    la    t0, s_code
    csrw  mepc, t0
    mret

s_code:
    li    s4, 0                     # S interrupts seen
    csrsi sstatus, 2                # SIE
    li    t0, 0x02
    sb    t0, 1(s0)                 # IER.ETBEI
    li    s5, 200                   # delay (s5: the handlers leave it alone)
1:  addi  s5, s5, -1
    bnez  s5, 1b
    csrci sstatus, 2
    li    a1, 1
    bne   s4, a1, 2f
    li    a1, 0
2:  ecall                           # to M: a1 = 0 means S part passed

    .balign 4
strap:
    csrr  t0, scause
    li    t1, (1 << 63) | 9
    bne   t0, t1, s_bad
    li    t1, 0x201004
    add   t1, t1, s2
    lw    t2, 0(t1)                 # claim
    li    t3, 1
    bne   t2, t3, s_bad
    lbu   t3, 2(s0)                 # IIR: FIFOs + THR empty
    li    t4, 0xC2
    bne   t3, t4, s_bad
    sb    zero, 1(s0)               # IER = 0
    sw    t2, 0(t1)                 # complete
    addi  s4, s4, 1
    sret
s_bad:
    li    s4, 99
    csrci sstatus, 2
    sret

    .balign 4
mtrap:
    csrr  t0, mcause
    li    t1, 9                     # ecall from S: end of test
    beq   t0, t1, m_end
    li    t1, (1 << 63) | 11
    bne   t0, t1, fail
    li    t1, 0x200004
    add   t1, t1, s2
    lw    t2, 0(t1)                 # claim
    li    t3, 1
    bne   t2, t3, fail
    lbu   t3, 2(s0)
    li    t4, 0xC2
    bne   t3, t4, fail
    sb    zero, 1(s0)
    sw    t2, 0(t1)                 # complete
    addi  s3, s3, 1
    mret
m_end:
    bnez  a1, fail
    la    t0, msg
1:  lbu   t1, 0(t0)
    beqz  t1, pass
    sb    t1, 0(s0)
    addi  t0, t0, 1
    j     1b
pass:
    li    t0, FINISHER
    li    t1, 0x5555
    sw    t1, 0(t0)
1:  j     1b
fail:
    li    t0, FINISHER
    li    t1, 0x13333
    sw    t1, 0(t0)
1:  j     1b
park:
    wfi
    j     park

    .section .rodata
msg:
    .asciz "irq ok\n"
