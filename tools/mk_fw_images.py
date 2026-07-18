#!/usr/bin/env python3
"""mk_fw_images.py -- assemble firmware and build matching DMEM images.

Produces, under fw/build/:

  demo_imem.hex / demo_dmem.hex   for the accelerator self-check program
  sw_imem.hex   / sw_dmem.hex     for the software L2 baseline

The DMEM images contain a small config/expected-values block at the data
base followed by the sample vectors.  Expected accelerator results are
computed with the bit-accurate model so the on-chip comparison in
mce_demo.s checks hardware against the exact reference.

The N used for the SW-vs-accelerator comparison is intentionally modest
(default 1024) so the multicycle software loop finishes quickly in
simulation; the throughput numbers come from tb_perf, not from here.
"""
import argparse
import math
import os
import subprocess
import sys

HERE = os.path.dirname(__file__)
sys.path.insert(0, os.path.join(HERE, ".."))
from model.mce_ref import l2_fixed, gci_fixed  # noqa: E402

BUILD = os.path.join(HERE, "..", "fw", "build")
DBASE = 0x1000_0000
AWORDS = 1 << 15                          # 32K-word DMEM


def s32(x):
    return x & 0xFFFFFFFF


def fx16(v):
    return s32(int(round(v * 65536.0)))


def fx824(v):
    return s32(int(round(v * (1 << 24))))


def uq16(v):
    return min(int(round(v * 65536.0)), 0xFFFFFFFF)


def uq824(v):
    return min(int(round(v * (1 << 24))), 0xFFFFFFFF)


def _pad_imem(path, n):
    lines = open(path).read().split()
    lines += ["00000000"] * (n - len(lines))
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")


def asm(src, out):
    subprocess.check_call([sys.executable, os.path.join(HERE, "rvasm.py"),
                           src, "-o", out])


def write_hex(path, words, pad_to=None):
    out = list(words)
    if pad_to is not None and len(out) < pad_to:
        out += [0] * (pad_to - len(out))
    with open(path, "w") as f:
        for w in out:
            f.write("%08x\n" % (w & 0xFFFFFFFF))


def build_vectors(n, seed=1234):
    import random
    rng = random.Random(seed)
    amp = 12.0
    a, b = [], []
    for i in range(n):
        x = i / n
        base = amp * (0.4 + 0.6 * math.sin(4.0 * 6.283 * x + 0.3))
        err = 0.02 * amp * math.sin(2.5 * 6.283 * x) \
            + 0.005 * amp * (rng.random() - 0.5)
        a.append(fx16(base))
        b.append(fx16(base + err))
    return a, b


def build_demo(n):
    a, b = build_vectors(n)
    rel = 1
    l2 = l2_fixed(a, b, relative=bool(rel))

    # a representative convergent GCI job
    p_true, r, f1, relerr = 2.0, 2.0, 10.0, 0.02
    e21 = relerr * f1
    e32 = e21 * (r ** p_true)
    eps21, eps32 = fx824(e21), fx824(e32)
    rref, fs = uq16(r), uq16(1.25)
    fnorm, fixed_p, p_in = uq824(f1), 0, 0
    g = gci_fixed(eps21, eps32, rref, fs, fnorm,
                  fixed_p=bool(fixed_p), p_in_raw=p_in)

    # layout: config block (19 words) then vectors, word-aligned
    vec_off = 32                          # start vectors at word 32
    src_a = DBASE + vec_off * 4
    src_b = DBASE + (vec_off + n) * 4

    dmem = [0] * (vec_off + 2 * n)
    blk = [
        n, src_a, src_b, rel,
        l2["l2_abs"], l2.get("norm_a", 0), l2.get("l2_rel", 0), l2["flags"],
        eps21, eps32, rref, fs, fnorm, fixed_p, p_in,
        g["p"], g["gci"], g["ratio"], g["flags"],
    ]
    for i, w in enumerate(blk):
        dmem[i] = s32(w)
    for i in range(n):
        dmem[vec_off + i] = a[i]
        dmem[vec_off + n + i] = b[i]

    os.makedirs(BUILD, exist_ok=True)
    imem_path = os.path.join(BUILD, "demo_imem.hex")
    asm(os.path.join(HERE, "..", "fw", "mce_demo.s"), imem_path)
    _pad_imem(imem_path, 4096)
    write_hex(os.path.join(BUILD, "demo_dmem.hex"), dmem, AWORDS)
    print(f"demo: N={n}, vectors at 0x{src_a:08x}/0x{src_b:08x}, "
          f"{len(dmem)} DMEM words")


def build_sw(n):
    a, b = build_vectors(n)
    ssd = 0
    for ai, bi in zip(a, b):
        d = ((ai - bi + (1 << 31)) & 0xFFFFFFFF) - (1 << 31)
        ssd += d * d
    ssd &= (1 << 64) - 1

    vec_off = 8
    src_a = DBASE + vec_off * 4
    src_b = DBASE + (vec_off + n) * 4
    dmem = [0] * (vec_off + 2 * n)
    for i, w in enumerate([n, src_a, src_b]):
        dmem[i] = s32(w)
    for i in range(n):
        dmem[vec_off + i] = a[i]
        dmem[vec_off + n + i] = b[i]

    os.makedirs(BUILD, exist_ok=True)
    imem_path = os.path.join(BUILD, "sw_imem.hex")
    asm(os.path.join(HERE, "..", "fw", "l2_sw.s"), imem_path)
    _pad_imem(imem_path, 4096)
    write_hex(os.path.join(BUILD, "sw_dmem.hex"), dmem, AWORDS)
    # record the expected SSD for the checker/testbench cross-reference
    with open(os.path.join(BUILD, "sw_expect.txt"), "w") as f:
        f.write("N %d\nSSD %016x\n" % (n, ssd))
    print(f"sw:   N={n}, expected SSD=0x{ssd:016x}, {len(dmem)} DMEM words")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--demo-n", type=int, default=256)
    ap.add_argument("--sw-n", type=int, default=1024)
    args = ap.parse_args()
    build_demo(args.demo_n)
    build_sw(args.sw_n)


if __name__ == "__main__":
    main()
