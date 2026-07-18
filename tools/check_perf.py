#!/usr/bin/env python3
"""check_perf.py -- validate the tb_perf run and derive headline numbers.

Replicates tb_perf's xorshift32 fill exactly, recomputes the job with the
bit-accurate model, requires an exact match of every result register, then
prints measured cycles/element, latency at 100 MHz and effective DMA read
bandwidth, plus the fixed-overhead extrapolation to a 100k-element mesh
(cycles = 2N + C, with C measured, not assumed).
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from model.mce_ref import l2_fixed  # noqa: E402

SIM = os.path.join(os.path.dirname(__file__), "..", "sim")
F_CLK_MHZ = 100.0


def xs32(x):
    x ^= (x << 13) & 0xFFFFFFFF
    x ^= x >> 17
    x ^= (x << 5) & 0xFFFFFFFF
    return x & 0xFFFFFFFF


def sext22(v):
    v &= 0x3FFFFF
    return v | 0xFFC00000 if v & 0x200000 else v


def main():
    with open(os.path.join(SIM, "perf_out.txt")) as f:
        parts = f.read().split()
    n = int(parts[0])
    cycles = int(parts[1])
    hw = dict(
        ssd=(int(parts[3], 16) << 32) | int(parts[2], 16),
        sumsq_a=(int(parts[5], 16) << 32) | int(parts[4], 16),
        l2_abs=int(parts[6], 16),
        norm_a=int(parts[7], 16),
        l2_rel=int(parts[8], 16),
        flags=int(parts[9], 16),
    )

    seed = 0xC0FFEE01
    draws = []
    for _ in range(2 * n):
        seed = xs32(seed)
        draws.append(sext22(seed) & 0xFFFFFFFF)
    a, b = draws[:n], draws[n:]

    exp = l2_fixed(a, b, relative=True)
    ok = all(hw[k] == exp[k] for k in
             ("ssd", "sumsq_a", "l2_abs", "norm_a", "l2_rel", "flags"))
    if not ok:
        print("check_perf: MISMATCH against model")
        for k in ("ssd", "sumsq_a", "l2_abs", "norm_a", "l2_rel", "flags"):
            print(f"  {k:8s} hw={hw[k]:x} exp={exp[k]:x}")
        sys.exit(1)

    cpe = cycles / n
    tail = cycles - 2 * n
    n100k = 100_000
    cyc100k = 2 * n100k + tail
    ms = cycles / (F_CLK_MHZ * 1e3)
    ms100k = cyc100k / (F_CLK_MHZ * 1e3)
    mbs = (8 * n) / (cycles / (F_CLK_MHZ * 1e6)) / 1e6

    print("check_perf: perf run bit-exact against model")
    print(f"  N                    : {n}")
    print(f"  measured cycles      : {cycles}  ({cpe:.4f} cyc/elem, "
          f"fixed tail {tail} cyc)")
    print(f"  latency @ 100 MHz    : {ms:.3f} ms")
    print(f"  DMA read bandwidth   : {mbs:.1f} MB/s")
    print(f"  100k-elem projection : {cyc100k} cyc = {ms100k:.3f} ms "
          f"(cycles = 2N + {tail})")


if __name__ == "__main__":
    main()
