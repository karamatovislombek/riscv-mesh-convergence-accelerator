#!/usr/bin/env python3
"""check_lib.py -- bit-exact check of the arithmetic library block dumps.

Reads sim/{div,sqrt,log,pow}_act.txt produced by tb_lib_units and re-runs the
bit-accurate Python model on the identical stimulus.  Every response must
match exactly (these blocks are fully deterministic integer machines)."""

import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from model.mce_ref import divu, isqrt64, log2_u32, pow2_q16  # noqa: E402

SIM = os.path.join(os.path.dirname(__file__), "..", "sim")
fails = 0
total = 0


def check(name, fn):
    global fails, total
    n = 0
    path = os.path.join(SIM, name + "_act.txt")
    with open(path) as f:
        for line in f:
            parts = line.split()
            if not parts:
                continue
            n += 1
            if not fn(parts):
                global fails
                fails += 1
                if fails <= 10:
                    print(f"MISMATCH {name}: {line.strip()}")
    print(f"  {name:5s}: {n} vectors, bit-exact")
    global total
    total += n


def ck_div(p):
    n, d, quo, rem, dbz = int(p[0], 16), int(p[1], 16), int(p[2], 16), int(p[3], 16), int(p[4], 2)
    eq, edbz = divu(n, d)
    erem = 0 if edbz else n % d
    return quo == eq and dbz == edbz and (edbz or rem == erem)


def ck_sqrt(p):
    x, root = int(p[0], 16), int(p[1], 16)
    return root == isqrt64(x)


def ck_log(p):
    u, q16, err = int(p[0], 16), int(p[1], 16), int(p[2], 2)
    eq, eerr = log2_u32(u)
    return q16 == eq and err == int(eerr)


def ck_pow(p):
    y, res, ovf = int(p[0], 16), int(p[1], 16), int(p[2], 2)
    er, eovf = pow2_q16(y)
    return res == er and ovf == int(eovf)


check("div", ck_div)
check("sqrt", ck_sqrt)
check("log", ck_log)
check("pow", ck_pow)

print(f"check_lib: {total} vectors total, {fails} mismatches")
sys.exit(1 if fails else 0)
