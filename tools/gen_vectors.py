#!/usr/bin/env python3
"""gen_vectors.py -- generate randomized + directed test vectors.

Produces, under sim/vectors/:

  l2_tests.txt    stimulus + bit-exact expected results for tb_l2_engine
  l2_float.txt    per-test double-precision references (deviation check)
  gci_tests.txt   stimulus + bit-exact expected results for tb_gci_engine
  gci_float.txt   per-test double-precision references

Stimulus is shaped like real mesh-convergence data rather than white noise:
L2 jobs compare a smooth field sample against the same field plus an
h^p-scaled error component; GCI jobs are built from a chosen true order
p* and refinement ratio r so the recovered observed order can be checked
against ground truth.

Usage: gen_vectors.py [--nl2 300] [--ngci 500] [--seed 1]
"""
import argparse
import math
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from model.mce_ref import (l2_fixed, l2_float, gci_fixed, gci_float,
                           U32_MAX)  # noqa: E402

OUT = os.path.join(os.path.dirname(__file__), "..", "sim", "vectors")


def s32(x):
    return x & 0xFFFFFFFF


def fx16(v):                       # float -> signed Q16.16 raw (round)
    return s32(int(round(v * 65536.0)))


def fx824(v):                      # float -> signed Q8.24 raw (round)
    return s32(int(round(v * (1 << 24))))


def uq16(v):
    return min(int(round(v * 65536.0)), U32_MAX)


def uq824(v):
    return min(int(round(v * (1 << 24))), U32_MAX)


# ---------------------------------------------------------------- L2 vectors
def gen_l2(rng, ntests):
    tests = []

    def add(a_raw, b_raw, rel):
        exp = l2_fixed(a_raw, b_raw, relative=bool(rel))
        tests.append((rel, a_raw, b_raw, exp))

    # directed corners
    add([0], [0], 0)                                   # N=1, zero diff
    add([fx16(1.0)] * 8, [fx16(1.0)] * 8, 1)           # identical, rel mode
    add([fx16(100.0), fx16(-100.0)], [fx16(-100.0), fx16(100.0)], 0)
    add([fx16(32767.0)] * 16, [fx16(-32768.0)] * 16, 1)  # near-sat magnitudes
    add([fx16(0.0001)] * 4, [0] * 4, 1)                # tiny norm
    add([fx16(300.0)] * 32, [0] * 32, 0)               # norm >= 256 : F_SATQ

    while len(tests) < ntests:
        n = rng.randint(8, 400)
        amp = math.exp(rng.uniform(math.log(0.1), math.log(150.0)))
        errs = amp * math.exp(rng.uniform(math.log(1e-4), math.log(0.3)))
        kx = rng.uniform(0.5, 6.0)
        ph = rng.uniform(0, 6.28)
        rel = rng.random() < 0.5
        a, b = [], []
        for i in range(n):
            x = i / n
            base = amp * (0.4 + 0.6 * math.sin(kx * 6.283 * x + ph))
            err = errs * math.sin(2.5 * 6.283 * x + 3 * ph) \
                + 0.3 * errs * (rng.random() - 0.5)
            a.append(fx16(base))
            b.append(fx16(base + err))
        add(a, b, 1 if rel else 0)

    with open(os.path.join(OUT, "l2_tests.txt"), "w") as f, \
         open(os.path.join(OUT, "l2_float.txt"), "w") as g:
        f.write("%x\n" % len(tests))
        for idx, (rel, a, b, exp) in enumerate(tests):
            f.write("%x %x\n" % (rel, len(a)))
            for ai, bi in zip(a, b):
                f.write("%08x %08x\n" % (ai, bi))
            f.write("%016x %016x %08x %08x %08x %02x\n" % (
                exp["ssd"], exp["sumsq_a"], exp["l2_abs"],
                exp.get("norm_a", 0), exp.get("l2_rel", 0), exp["flags"]))
            fl = l2_float(a, b, relative=True)
            g.write("%d %d %.12e %.12e %.12e %d\n" % (
                idx, rel, fl["l2_abs"], fl["norm_a"], fl["l2_rel"],
                exp["flags"]))
    return len(tests)


# --------------------------------------------------------------- GCI vectors
def gen_gci(rng, ntests):
    rows = []

    def add(e21, e32, r, fs, fnorm, fp, p_in):
        exp = gci_fixed(e21, e32, r, fs, fnorm, fixed_p=bool(fp),
                        p_in_raw=p_in)
        rows.append((e21, e32, r, fs, fnorm, fp, p_in, exp))

    one = 1 << 16
    # directed corners
    add(0, fx824(0.1), 2 * one, uq16(1.25), 0, 0, 0)          # divzero
    add(fx824(0.1), 0, 2 * one, uq16(1.25), 0, 0, 0)          # logdomain
    add(fx824(0.1), fx824(0.2), one, uq16(1.25), 0, 0, 0)     # r == 1
    add(fx824(0.1), fx824(0.2), one // 2, uq16(1.25), 0, 0, 0)  # r < 1
    add(fx824(0.2), fx824(0.1), 2 * one, uq16(1.25), 0, 0, 0)  # nonconv
    add(fx824(0.1), fx824(-0.4), 2 * one, uq16(1.25), 0, 0, 0)  # oscillatory
    add(fx824(0.1), fx824(0.4), 2 * one, uq16(1.25),
        uq824(1.0), 1, fx824(2.0))                            # fixed-p basic
    add(fx824(1e-5), fx824(4e-5), 2 * one, uq16(1.25), 0, 0, 0)  # tiny eps
    add(fx824(100.0), fx824(220.0), uq16(1.1), uq16(3.0),
        uq824(120.0), 0, 0)                                   # large eps

    while len(rows) < ntests:
        p_true = rng.uniform(0.8, 3.5)
        r = rng.choice([1.5, 2.0, 3.0])
        f1 = math.exp(rng.uniform(math.log(0.05), math.log(100.0)))
        rel_err = math.exp(rng.uniform(math.log(1e-3), math.log(0.2)))
        sgn = -1 if rng.random() < 0.3 else 1
        e21 = sgn * rel_err * f1
        e32 = e21 * (r ** p_true)
        if rng.random() < 0.1:                 # oscillatory pair
            e32 = -e32
        fs = 1.25 if rng.random() < 0.8 else 3.0
        relmode = rng.random() < 0.7
        fnorm = uq824(f1) if relmode else 0
        fp = 1 if rng.random() < 0.3 else 0
        p_in = fx824(p_true if rng.random() < 0.5 else 2.0) if fp else 0
        add(fx824(e21), fx824(e32), uq16(r), uq16(fs), fnorm, fp, p_in)

    with open(os.path.join(OUT, "gci_tests.txt"), "w") as f, \
         open(os.path.join(OUT, "gci_float.txt"), "w") as g:
        f.write("%x\n" % len(rows))
        for idx, (e21, e32, r, fs, fnorm, fp, p_in, exp) in enumerate(rows):
            f.write("%08x %08x %08x %08x %08x %x %08x "
                    "%08x %08x %08x %02x\n" % (
                        e21, e32, r, fs, fnorm, fp, p_in,
                        exp["p"], exp["gci"], exp["ratio"], exp["flags"]))
            # float ground truth on the quantised inputs
            def sf824(v):
                v &= U32_MAX
                return (v - (1 << 32) if v >= (1 << 31) else v) / (1 << 24)
            fl = gci_float(sf824(e21), sf824(e32), r / 65536.0,
                           fs / 65536.0, fnorm / (1 << 24),
                           fixed_p=bool(fp), p_in=sf824(p_in))
            g.write("%d %.12e %.12e %d %d\n" % (
                idx, fl["p"], fl["gci"], int(fl["valid"]), exp["flags"]))
    return len(rows)


# ------------------------------------------------------- accel-level vectors
def gen_accel(rng, ntests, ram_words=28672):
    """System-level DMA tests: a RAM word image plus a manifest of jobs."""
    ram = []
    tests = []

    def synth(n):
        amp = math.exp(rng.uniform(math.log(0.1), math.log(120.0)))
        errs = amp * math.exp(rng.uniform(math.log(1e-4), math.log(0.25)))
        ph = rng.uniform(0, 6.28)
        a, b = [], []
        for i in range(n):
            x = i / n
            base = amp * (0.4 + 0.6 * math.sin(4.0 * 6.283 * x + ph))
            err = errs * math.sin(2.5 * 6.283 * x + 3 * ph) \
                + 0.3 * errs * (rng.random() - 0.5)
            a.append(fx16(base))
            b.append(fx16(base + err))
        return a, b

    while len(tests) < ntests:
        n = rng.randint(16, 512)
        a, b = synth(n)
        if len(ram) + 2 * n > ram_words:
            break
        off_a = len(ram); ram.extend(a)
        off_b = len(ram); ram.extend(b)
        rel = rng.random() < 0.6
        exp = l2_fixed(a, b, relative=rel)
        tests.append((1 if rel else 0, n, off_a, off_b, exp))

    with open(os.path.join(OUT, "accel_ram.hex"), "w") as f:
        for w in ram:
            f.write("%08x\n" % w)
    with open(os.path.join(OUT, "accel_tests.txt"), "w") as f:
        f.write("%x %x\n" % (len(tests), len(ram)))
        for rel, n, oa, ob, exp in tests:
            f.write("%x %x %x %x %016x %016x %08x %08x %08x %02x\n" % (
                rel, n, oa, ob, exp["ssd"], exp["sumsq_a"], exp["l2_abs"],
                exp.get("norm_a", 0), exp.get("l2_rel", 0), exp["flags"]))
    return len(tests), len(ram)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--nl2", type=int, default=300)
    ap.add_argument("--ngci", type=int, default=500)
    ap.add_argument("--naccel", type=int, default=40)
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    rng = random.Random(args.seed)
    nl2 = gen_l2(rng, args.nl2)
    ngci = gen_gci(rng, args.ngci)
    nacc, words = gen_accel(rng, args.naccel)
    print(f"gen_vectors: {nl2} L2, {ngci} GCI, {nacc} accel "
          f"({words} RAM words) -> sim/vectors/")


if __name__ == "__main__":
    main()
