# ===========================================================================
# l2_sw.s  --  software baseline for the L2 sum-of-squared-differences loop.
#
# Computes SSD = sum (a[i]-b[i])^2 over N Q16.16 samples in pure RV32I+Zmmul,
# accumulating a 64-bit fixed-point sum exactly the way the hardware does,
# then reports the elapsed cycle count.  This is the apples-to-apples
# reference for the accelerator speedup: the same arithmetic, executed by
# the CPU one element at a time.
#
# NOTE ON SCOPE: this measures only the O(N) streaming loop (the part the
# accelerator replaces with DMA + a pipelined datapath).  The O(1) scalar
# tail (divide + sqrt for the norm) is excluded from both sides.  The
# figure is specific to this multicycle core and is only meaningful
# relative to CYCLES_L2 measured on the same design.
#
# Data block at DMEM base (0x1000_0000), placed by tools/mk_fw_images.py:
#   word 0 : N
#   word 1 : SRC_A byte address
#   word 2 : SRC_B byte address
# Vectors A/B live further up in DMEM.
#
# Cycle counter is the sysio read port at 0x8000_0008.  Result written to
# the exit port: low 32 bits of SSD (for a cross-check) is *not* enough, so
# the program writes elapsed cycles to 0x8000_0004 and halts.  The full
# 64-bit SSD is left in s6:s5 for waveform inspection.
# ===========================================================================

    li   s0, 0x10000000        # data base
    li   s2, 0x80000000        # sysio

    lw   s1, 0(s0)             # N
    lw   a4, 4(s0)             # SRC_A (byte addr)
    lw   a5, 8(s0)             # SRC_B (byte addr)

    li   s5, 0                 # SSD low
    li   s6, 0                 # SSD high
    li   t0, 0                 # i = 0

    lw   s3, 8(s2)             # cycle counter, start

loop:
    beq  t0, s1, done
    lw   t1, 0(a4)             # a[i]
    lw   t2, 0(a5)             # b[i]
    sub  t3, t1, t2           # d = a-b  (Q16.16, signed)
    mul  t4, t3, t3           # d*d low  (Q32.32 low word)
    mulh t5, t3, t3           # d*d high (signed square -> high word)

    add  t6, s5, t4           # add low
    sltu a2, t6, s5           # carry out of low add
    mv   s5, t6
    add  s6, s6, t5
    add  s6, s6, a2           # propagate carry

    addi a4, a4, 4
    addi a5, a5, 4
    addi t0, t0, 1
    j    loop
done:
    lw   s4, 8(s2)            # cycle counter, end
    sub  s4, s4, s3           # elapsed cycles
    sw   s4, 4(s2)            # report to exit port
    ecall
