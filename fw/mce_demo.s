# ===========================================================================
# mce_demo.s  --  accelerator demonstration and self-check firmware.
#
# A data block is preloaded at DMEM base (0x1000_0000) by tools/mk_fw_images.py:
#
#   word  0 : N                (element count for the L2 job)
#   word  1 : SRC_A            (system byte address of vector A)
#   word  2 : SRC_B            (system byte address of vector B)
#   word  3 : mode_rel         (1 = relative L2 norm)
#   word  4 : expected L2_ABS  (Q8.24)
#   word  5 : expected NORM_A  (Q8.24)
#   word  6 : expected L2_REL  (Q8.24)
#   word  7 : expected flags   (L2)
#   word  8 : EPS21   word  9 : EPS32   word 10 : RREF   word 11 : FS
#   word 12 : FNORM   word 13 : fixed_p word 14 : P_IN
#   word 15 : expected P_OUT   word 16 : expected GCI    word 17 : exp RATIO
#   word 18 : expected flags   (GCI)
#
# The vectors A/B themselves live further up in DMEM (placed by the builder).
# The program runs the L2 job over the DMA, then the GCI job, tolerance-
# compares every result against the expected words, and writes a status
# word to the exit port: 0x600D_0000 on success, or 0x600D_0000 | fail_count.
#
# Register map (byte offsets from the accelerator base 0x4000_0000):
#   CTRL 0x00  STATUS 0x04  N 0x08  SRC_A 0x0C  SRC_B 0x10
#   EPS21 0x14 EPS32 0x18  RREF 0x1C  FS 0x20  FNORM 0x24  P_IN 0x28
#   L2_ABS 0x30 NORM_A 0x34 L2_REL 0x38  P_OUT 0x4C GCI 0x50 RATIO 0x54
# ===========================================================================

    # ---- base pointers
    li   s0, 0x10000000        # DMEM / data block base
    li   s1, 0x40000000        # accelerator CSR base
    li   s2, 0x80000000        # sysio base
    li   s11, 0                # failure counter

    # ======================= L2 job =======================
    lw   t0, 0(s0)             # N
    sw   t0, 8(s1)
    lw   t0, 4(s0)             # SRC_A
    sw   t0, 12(s1)
    lw   t0, 8(s0)             # SRC_B
    sw   t0, 16(s1)

    lw   t1, 12(s0)            # mode_rel
    li   t2, 1                 # START_L2
    slli t1, t1, 4             # MODE_REL bit 4
    or   t2, t2, t1
    sw   t2, 0(s1)             # go

l2_wait:
    lw   t3, 4(s1)             # STATUS
    andi t4, t3, 4            # done_l2 (bit 2)
    beq  t4, zero, l2_wait

    lw   a0, 48(s1)           # L2_ABS  (0x30)
    lw   a1, 16(s0)           # expected
    jal  ra, check

    lw   t1, 12(s0)           # if relative mode, also check norm + rel
    beq  t1, zero, l2_done
    lw   a0, 52(s1)           # NORM_A (0x34)
    lw   a1, 20(s0)
    jal  ra, check
    lw   a0, 56(s1)           # L2_REL (0x38)
    lw   a1, 24(s0)
    jal  ra, check
l2_done:

    # ======================= GCI job =======================
    lw   t0, 32(s0)           # EPS21
    sw   t0, 20(s1)
    lw   t0, 36(s0)           # EPS32
    sw   t0, 24(s1)
    lw   t0, 40(s0)           # RREF
    sw   t0, 28(s1)
    lw   t0, 44(s0)           # FS
    sw   t0, 32(s1)
    lw   t0, 48(s0)           # FNORM
    sw   t0, 36(s1)
    lw   t0, 56(s0)           # P_IN
    sw   t0, 40(s1)

    lw   t1, 52(s0)           # fixed_p
    li   t2, 2                # START_GCI
    slli t1, t1, 5            # MODE_FIXEDP bit 5
    or   t2, t2, t1
    sw   t2, 0(s1)

g_wait:
    lw   t3, 4(s1)
    andi t4, t3, 8           # done_gci (bit 3)
    beq  t4, zero, g_wait

    lw   a0, 76(s1)          # P_OUT (0x4C)
    lw   a1, 60(s0)
    jal  ra, check
    lw   a0, 80(s1)          # GCI (0x50)
    lw   a1, 64(s0)
    jal  ra, check
    lw   a0, 84(s1)          # RATIO (0x54)
    lw   a1, 68(s0)
    jal  ra, check

    # ======================= report =======================
    li   t0, 0x600D0000
    or   t0, t0, s11
    sw   t0, 4(s2)           # exit port
    ecall

# ---------------------------------------------------------------------------
# check: compare a0 (actual) with a1 (expected), tolerance
#        tol = max(|expected| >> 7, 16).  Increments s11 on failure.
#        Clobbers t5, t6, a2, a3.
# ---------------------------------------------------------------------------
check:
    sub  a2, a0, a1          # diff
    bge  a2, zero, chk_abs
    sub  a2, zero, a2        # |diff|
chk_abs:
    # |expected|
    bge  a1, zero, chk_texp
    sub  a3, zero, a1
    j    chk_tol
chk_texp:
    mv   a3, a1
chk_tol:
    srli a3, a3, 7           # |expected| / 128
    li   t5, 16
    bge  a3, t5, chk_cmp     # tol = max(that, 16)
    mv   a3, t5
chk_cmp:
    bge  a2, a3, chk_fail    # diff >= tol -> fail (a3 is tol here if..)
    ret
chk_fail:
    addi s11, s11, 1
    ret
