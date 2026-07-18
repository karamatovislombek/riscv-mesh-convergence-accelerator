"""
mce_ref.py -- Reference models for the Mesh Convergence Estimation (MCE) accelerator.

Two levels of reference:

  1. Bit-accurate fixed-point model.  Mirrors the RTL arithmetic exactly
     (same truncation, same iteration counts, same saturation).  Used for
     exact, bit-for-bit checking of every hardware result.

  2. Floating-point model.  The "ground truth" the fixed-point pipeline
     approximates.  Used to measure end-to-end numerical deviation.

Number formats
  * Field samples / eps / fnorm inputs : signed Q16.16 (int32 raw) for streams,
    Q8.24 for GCI eps/fnorm scalars (so they chain from L2 results directly)
  * r (refinement ratio), Fs           : unsigned Q16.16
  * SSD / sum-of-squares accumulators  : unsigned 64-bit, semantic Q32.32, saturating
  * All metric results (L2, p, GCI)    : Q8.24
  * log2 unit                          : log2 of a raw u32 integer, Q16.16 out
  * pow2 unit                          : Q16.16 in/out, Q2.30 internal mantissa

All fixed-point ops truncate (floor) unless stated otherwise, matching RTL.
"""

import math

# ---------------------------------------------------------------------------
# constants
# ---------------------------------------------------------------------------
Q16_ONE = 1 << 16
Q24_ONE = 1 << 24
U32_MAX = (1 << 32) - 1
U64_MAX = (1 << 64) - 1
S32_MAX = (1 << 31) - 1
LOG_FRAC_BITS = 16           # fractional bits produced by the log2 unit
POW2_TERMS = 16              # number of 2^(2^-j) constants in the pow2 unit

# Q2.30 constants c_j = round(2^(2^-j) * 2^30), j = 1..16.
# The RTL LUT (rtl/lib/pow2_lut.svh) is generated from this exact table by
# tools/gen_luts.py -- single source of truth.
POW2_LUT = [round((2.0 ** (2.0 ** -j)) * (1 << 30)) for j in range(1, POW2_TERMS + 1)]

# status / error flag bit positions (match rtl/accel/mce_csr.sv STATUS[15:8])
F_OVF = 0        # 64-bit accumulator saturated
F_DIVZERO = 1    # divide by zero somewhere in the pipeline
F_OSC = 2        # oscillatory convergence: sign(eps21) != sign(eps32)
F_LOGDOMAIN = 3  # log2 of zero requested (eps32 == 0)
F_NONCONV = 4    # r^p <= 1 : GCI undefined for this study
F_SATQ = 5       # a Q-format result saturated during divide/scale
F_RERR = 6       # refinement ratio r <= 1.0 (illegal)

def to_q16(x: float) -> int:
    v = int(round(x * Q16_ONE))
    v = max(-(1 << 31), min(S32_MAX, v))
    return v & U32_MAX

def from_q16(raw: int) -> float:
    raw &= U32_MAX
    if raw & (1 << 31):
        raw -= 1 << 32
    return raw / Q16_ONE

def to_q824(x: float) -> int:
    v = int(round(x * Q24_ONE))
    v = max(-(1 << 31), min(S32_MAX, v))
    return v & U32_MAX

def from_q824(raw: int) -> float:
    raw &= U32_MAX
    if raw & (1 << 31):
        raw -= 1 << 32
    return raw / Q24_ONE

def _s32(raw: int) -> int:
    raw &= U32_MAX
    return raw - (1 << 32) if raw & (1 << 31) else raw

# ---------------------------------------------------------------------------
# bit-accurate primitive units (mirror rtl/lib/*.sv)
# ---------------------------------------------------------------------------
def divu(num: int, den: int, nw: int = 64):
    """Unsigned restoring divide, NW-bit numerator / 32-bit denominator.
    Returns (quotient, dbz).  On divide-by-zero the RTL returns all-ones."""
    num &= (1 << nw) - 1
    den &= U32_MAX
    if den == 0:
        return (1 << nw) - 1, True
    return num // den, False

def isqrt64(x: int) -> int:
    """Integer square root of a 64-bit value (floor).  RTL: sqrt64_seq.sv."""
    return math.isqrt(x & U64_MAX)

def log2_u32(u: int):
    """log2 of a raw unsigned 32-bit integer, Q16.16 result in [0, 32).

    Iterative binary logarithm: 16 mantissa-squaring iterations, truncating.
    Mirrors rtl/lib/log2_u32.sv.  Returns (q16_raw, err).  err on u == 0.
    The caller subtracts fmt_bits<<16 to interpret u as a Qx.f number.
    """
    u &= U32_MAX
    if u == 0:
        return 0, True
    msb = u.bit_length() - 1
    x = (u << (31 - msb)) & U32_MAX        # mantissa Q1.31 in [1, 2)
    frac = 0
    for _ in range(LOG_FRAC_BITS):
        p = x * x                          # Q2.62
        y = p >> 31                        # in [2^31, 2^33)
        if y >= (1 << 32):
            x = (y >> 1) & U32_MAX
            frac = (frac << 1) | 1
        else:
            x = y & U32_MAX
            frac = (frac << 1)
    return ((msb << 16) | frac), False     # always >= 0, < 32.0

def pow2_q16(y_raw: int):
    """2^y for signed Q16.16 y -> unsigned Q16.16.  Mirrors rtl/lib/pow2_q16.sv.
    Returns (q16_raw, ovf).  Saturates high, underflows to 0."""
    y = _s32(y_raw)
    i = y >> 16                            # floor toward -inf
    f = y & 0xFFFF
    acc = 1 << 30                          # Q2.30, starts at 1.0
    for j in range(1, POW2_TERMS + 1):
        if (f >> (16 - j)) & 1:
            acc = (acc * POW2_LUT[j - 1]) >> 30
    if i >= 15:
        return U32_MAX, True
    sh = 14 - i
    if sh >= 48:
        return 0, False
    return (acc >> sh) & U32_MAX, False

# ---------------------------------------------------------------------------
# bit-accurate L2 engine model (mirror rtl/accel/l2_engine.sv)
# ---------------------------------------------------------------------------
def _root_q824(mean_raw: int):
    """sqrt of a Q32.32 raw value, result Q8.24, with saturation.

    mean < 2^48 : root = isqrt(mean << 16)  -- full-precision Q8.24 grid
    mean >= 2^48: the true root is >= 256.0, outside the Q8.24 range;
                  saturate to 0xFFFF_FFFF and report satq.  (Metrics are
                  scale-invariant: pre-scale the field, see docs.)
    Returns (root_raw, satq).
    """
    if mean_raw < (1 << 48):
        return isqrt64((mean_raw << 16) & U64_MAX), False
    return U32_MAX, True

def l2_fixed(a_raw, b_raw, relative=False):
    """Streamed L2 job over Q16.16 raw sample lists a_raw, b_raw.

    Returns dict of raw register values:
      ssd, sumsq_a (u64, Q32.32, saturating)
      l2_abs, norm_a, l2_rel (Q8.24)
      flags
    """
    assert len(a_raw) == len(b_raw) and len(a_raw) >= 1
    n = len(a_raw)
    flags = 0
    ssd = 0
    sumsq_a = 0
    for ar, br in zip(a_raw, b_raw):
        a = _s32(ar)
        b = _s32(br)
        d = a - b                          # fits 33 bits signed
        ssd += d * d
        if ssd > U64_MAX:
            ssd = U64_MAX
            flags |= 1 << F_OVF
        sumsq_a += a * a
        if sumsq_a > U64_MAX:
            sumsq_a = U64_MAX
            flags |= 1 << F_OVF
    mean, dbz = divu(ssd, n)
    if dbz:
        flags |= 1 << F_DIVZERO
    l2_abs, sat = _root_q824(mean)
    if sat:
        flags |= 1 << F_SATQ
    out = dict(ssd=ssd, sumsq_a=sumsq_a, l2_abs=l2_abs, flags=flags,
               norm_a=0, l2_rel=0)
    if relative:
        mean_a, _ = divu(sumsq_a, n)
        norm_a, sat = _root_q824(mean_a)
        if sat:
            flags |= 1 << F_SATQ
        out["norm_a"] = norm_a
        if norm_a == 0:
            flags |= 1 << F_DIVZERO
            l2_rel = 0
        else:
            q, _ = divu((l2_abs << 24) & U64_MAX, norm_a)
            if q > U32_MAX:
                q = U32_MAX
                flags |= 1 << F_SATQ
            l2_rel = q
        out["l2_rel"] = l2_rel
        out["flags"] = flags
    return out

def l2_float(a_raw, b_raw, relative=False):
    """Floating-point ground truth on the same quantised inputs."""
    a = [from_q16(x) for x in a_raw]
    b = [from_q16(x) for x in b_raw]
    n = len(a)
    ssd = sum((x - y) ** 2 for x, y in zip(a, b))
    l2_abs = math.sqrt(ssd / n)
    if not relative:
        return dict(l2_abs=l2_abs)
    norm_a = math.sqrt(sum(x * x for x in a) / n)
    return dict(l2_abs=l2_abs, norm_a=norm_a,
                l2_rel=(l2_abs / norm_a) if norm_a > 0 else 0.0)

# ---------------------------------------------------------------------------
# bit-accurate GCI engine model (mirror rtl/accel/gci_engine.sv)
# ---------------------------------------------------------------------------
def gci_fixed(eps21_raw, eps32_raw, r_raw, fs_raw, fnorm_raw=0,
              fixed_p=False, p_in_raw=0):
    """Grid Convergence Index job, Celik et al. (2008) style, constant r.

    eps21/eps32 : signed Q8.24 raw (f2-f1, f3-f2; f1 = finest).  L2 norms
                  from the L2 engine can be written here directly.
    r, fs       : unsigned Q16.16 raw.  fnorm: unsigned Q8.24 (0 = absolute).
    fixed_p     : use user-supplied p (Q8.24) and denom = r^p - 1 via pow2;
                  otherwise observed p, denom = ratio - 1 (identity
                  r^p_obs == eps32/eps21 for constant r).
    Returns dict: p (Q8.24 signed raw), gci (Q8.24 raw), ratio (Q16.16), flags.
    """
    flags = 0
    e21 = _s32(eps21_raw)
    e32 = _s32(eps32_raw)
    r = r_raw & U32_MAX
    fs = fs_raw & U32_MAX
    fnorm = fnorm_raw & U32_MAX

    if r <= Q16_ONE:
        return dict(p=0, gci=0, ratio=0, flags=flags | (1 << F_RERR))
    if e21 == 0:
        return dict(p=0, gci=0, ratio=0, flags=flags | (1 << F_DIVZERO))
    if e32 == 0:
        return dict(p=0, gci=0, ratio=0, flags=flags | (1 << F_LOGDOMAIN))
    if (e21 < 0) != (e32 < 0):
        flags |= 1 << F_OSC                # oscillatory; continue on magnitudes

    a21 = abs(e21)
    a32 = abs(e32)

    # p = (log2 a32 - log2 a21) / log2 r    (format offsets cancel)
    la, _ = log2_u32(a21)
    lb, _ = log2_u32(a32)
    lrr_raw, _ = log2_u32(r)
    lrr = lrr_raw - (16 << 16)             # r is Q16.16; r > 1 => lrr > 0
    lnum = lb - la                         # signed Q16.16
    q, _ = divu((abs(lnum) << 24) & U64_MAX, lrr)
    if q > S32_MAX:
        q = S32_MAX
        flags |= 1 << F_SATQ
    p = -q if lnum < 0 else q              # signed Q8.24
    p_rep = p & U32_MAX

    # ratio = a32/a21 in Q16.16 (denominator source for observed-p mode)
    ratio, _ = divu((a32 << 16) & U64_MAX, a21)
    if ratio > U32_MAX:
        ratio = U32_MAX
        flags |= 1 << F_SATQ

    if fixed_p:
        p_use = _s32(p_in_raw)             # Q8.24
        y = (p_use * lrr) >> 24            # Q8.24 * Q16.16 -> >>24 -> Q16.16
        rp, povf = pow2_q16(y & U32_MAX)
        if povf:
            flags |= 1 << F_SATQ
        p_rep = p_in_raw & U32_MAX
    else:
        rp = ratio

    if rp <= Q16_ONE:
        return dict(p=p_rep, gci=0, ratio=ratio,
                    flags=flags | (1 << F_NONCONV))
    denom = rp - Q16_ONE                   # Q16.16, > 0

    # ea = |eps21| / fnorm (relative) or |eps21| (absolute), Q8.24
    if fnorm != 0:
        ea, _ = divu((a21 << 24) & U64_MAX, fnorm)
        if ea > U32_MAX:
            ea = U32_MAX
            flags |= 1 << F_SATQ
    else:
        ea = a21

    # gci = fs * ea / denom : Q16.16 * Q8.24 = Q24.40 ; / Q16.16 -> Q8.24
    numer = fs * ea
    if numer > U64_MAX:
        numer = U64_MAX
        flags |= 1 << F_OVF
    g, dbz = divu(numer, denom)
    if dbz:
        flags |= 1 << F_DIVZERO
        g = 0
    if g > U32_MAX:
        g = U32_MAX
        flags |= 1 << F_SATQ
    return dict(p=p_rep, gci=g & U32_MAX, ratio=ratio, flags=flags)

def gci_float(eps21, eps32, r, fs, fnorm=0.0, fixed_p=False, p_in=0.0):
    """Floating-point ground truth for the GCI job (on quantised inputs)."""
    if eps21 == 0 or eps32 == 0 or r <= 1.0:
        return dict(p=0.0, gci=0.0, valid=False)
    ratio = abs(eps32) / abs(eps21)
    p = math.log2(ratio) / math.log2(r)
    if fixed_p:
        rp = r ** p_in
        p_rep = p_in
    else:
        rp = ratio
        p_rep = p
    if rp <= 1.0:
        return dict(p=p_rep, gci=0.0, valid=False)
    ea = abs(eps21) / fnorm if fnorm else abs(eps21)
    return dict(p=p_rep, gci=fs * ea / (rp - 1.0), valid=True)

# ---------------------------------------------------------------------------
# quick self-test when run directly
# ---------------------------------------------------------------------------
if __name__ == "__main__":
    import random
    rng = random.Random(1)

    worst = 0.0
    for _ in range(20000):
        u = rng.randrange(1, U32_MAX)
        got, err = log2_u32(u)
        assert not err
        ref = math.log2(u)
        worst = max(worst, abs(got / Q16_ONE - ref))
    print(f"log2_u32 max abs err  : {worst:.3e}")
    assert worst < 4e-5

    worst = 0.0
    for _ in range(20000):
        y = rng.uniform(-2.0, 14.5)
        got, ovf = pow2_q16(to_q16(y))
        assert not ovf
        ref = 2.0 ** y
        if ref >= 0.25:
            worst = max(worst, abs(from_q16(got) - ref) / ref)
    print(f"pow2_q16 max rel err  : {worst:.3e}  (results >= 0.25)")
    assert worst < 1e-4

    # end-to-end GCI vs float on synthetic three-grid studies.
    # Accuracy spec (docs/fixed_point.md): relative error <= 0.5% for results
    # with magnitude >= 1e-4; below that, absolute error <= ~2e-6 (Q8.24 ulps).
    ABS_FLOOR = 2e-6
    worst_p = worst_g = 0.0
    for _ in range(8000):
        p_true = rng.uniform(0.8, 3.5)
        r = rng.choice([1.5, 2.0, 3.0])
        f1 = rng.uniform(0.5, 120.0)
        rel = rng.uniform(1e-3, 0.2) * rng.choice([-1, 1])
        e21 = rel * f1
        e32 = e21 * (r ** p_true)
        q21, q32 = to_q824(e21), to_q824(e32)
        fx = gci_fixed(q21, q32, to_q16(r), to_q16(1.25), to_q824(f1))
        fl = gci_float(from_q824(q21), from_q824(q32), r, 1.25, f1)
        worst_p = max(worst_p, abs(from_q824(fx["p"]) - fl["p"]) / abs(fl["p"]))
        eg = abs(from_q824(fx["gci"]) - fl["gci"])
        if abs(fl["gci"]) >= 1e-4:
            worst_g = max(worst_g, eg / abs(fl["gci"]))
        else:
            assert eg < ABS_FLOOR, (eg, fl["gci"])
    print(f"GCI p   max rel err   : {worst_p:.3e}")
    print(f"GCI gci max rel err   : {worst_g:.3e}  (|gci| >= 1e-4)")
    assert worst_p < 2e-3 and worst_g < 2e-3

    # end-to-end L2 vs float on smooth synthetic fields
    worst_a = worst_r = 0.0
    for _ in range(400):
        n = rng.randrange(8, 700)
        amp = rng.uniform(0.5, 150.0)
        err = rng.uniform(3e-3, 0.3) * amp
        a = [to_q16(amp * math.sin(0.05 * i) + rng.uniform(-amp, amp) * 0.1)
             for i in range(n)]
        b = [to_q16(from_q16(a[i]) + rng.uniform(-err, err)) for i in range(n)]
        fx = l2_fixed(a, b, relative=True)
        fl = l2_float(a, b, relative=True)
        worst_a = max(worst_a, abs(from_q824(fx["l2_abs"]) - fl["l2_abs"]) / fl["l2_abs"])
        worst_r = max(worst_r, abs(from_q824(fx["l2_rel"]) - fl["l2_rel"]) / fl["l2_rel"])
    print(f"L2 abs  max rel err   : {worst_a:.3e}")
    print(f"L2 rel  max rel err   : {worst_r:.3e}")
    assert worst_a < 2e-3 and worst_r < 2e-3
    print("mce_ref self-test OK")
