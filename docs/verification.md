# Verification

## Methodology: two independent checks

Every result is verified at two levels, and the levels answer different
questions:

1. **RTL vs bit-accurate model (exact equality).** `model/mce_ref.py`
   implements the datapath with plain Python integers — same formats, same
   truncation, same saturation, same flags. Every testbench compares every
   result register against it with `!==`. A single-bit discrepancy anywhere
   is a failure. This proves the RTL implements *the intended algorithm*.
2. **Hardware vs double-precision reference (tolerance).** The same jobs
   are computed in floating point (`l2_float`, `gci_float` — NumPy-style
   double math on the quantized inputs). `tools/check_results.py` converts
   the hardware's fixed-point outputs to floats and enforces a **< 0.5 %**
   relative deviation (absolute floor 1e-4 for near-zero magnitudes, where
   relative error is meaningless). This proves the intended algorithm is
   *numerically adequate*.

Splitting the claim this way means a failure is immediately attributable:
bit mismatch → RTL bug; tolerance miss → fixed-point design problem.

## Test inventory

| Suite | Testbench | Vectors | Checked |
| --- | --- | --- | --- |
| divider | `tb_lib_units` | 2,006 | quotient, remainder, div-zero flag |
| isqrt64 | `tb_lib_units` | 2,006 | root |
| log2 | `tb_lib_units` | 2,005 | Q16.16 log, zero-input flag |
| pow2 | `tb_lib_units` | 2,006 | Q16.16 result, overflow flag |
| L2 engine | `tb_l2_engine` | 300 | all 6 result fields + 3 flags, streamed with random bubbles |
| GCI engine | `tb_gci_engine` | 500 | p, gci, ratio + 6 flags |
| accelerator | `tb_accel_top` | 140 + directed | full CSR/DMA path: 40 DMA L2 jobs, 100 GCI jobs via CSR, address-error, N=0, CLEAR, IRQ, ID |
| SoC | `tb_soc` | 2 programs | demo firmware self-checks 13 results on-chip; SW baseline cross-checked against precomputed SSD |
| perf | `tb_perf` | 1 large job | bit-exact result + cycle count at N = 8192 / 32768 |

**Total: 8,963 automated vectors**, all bit-exact, plus the tolerance sweep.

## Stimulus quality

Random vectors are shaped like real convergence-study data, not white
noise:

- L2 jobs compare a smooth field (sinusoid, random amplitude 0.1–150,
  random wavenumber/phase) against the same field plus an error component
  spanning 1e-4–0.3 relative magnitude — so the suite covers six decades
  of error norm, from near the fixed-point floor to near saturation.
- GCI jobs are constructed *backwards from ground truth*: choose a true
  order `p* ∈ [0.8, 3.5]` and ratio `r ∈ {1.5, 2, 3}`, synthesize
  `eps32 = eps21 · r^p*`, then check the engine recovers `p ≈ p*`. About
  10 % of pairs get a sign flip (oscillatory), ~30 % run fixed-p mode,
  ~70 % use relative normalization.
- Directed corners in every suite: zero inputs, identical fields, N = 1,
  values at saturation, `r = 1`, `r < 1`, non-convergent ratios, tiny
  epsilons, misaligned and out-of-range DMA addresses.

## Protocol-level coverage

- The L2 stream is driven with random bubbles (10 % gap probability) to
  exercise the valid/ready backpressure path, and the DMA's in-flight
  credit check is stressed by the FIFO depth being much smaller than N.
- The accelerator testbench runs everything through the same CSR BFM
  sequences the firmware uses, and the SoC test then repeats a subset
  through the *actual* CPU executing assembled RV32I code — so the CSR
  path is validated twice, once fast and once end-to-end.
- The demo firmware's on-chip comparison uses a tolerance
  (`max(|expected|/128, 16 LSB)`) as a realistic driver pattern, although
  the results match exactly.

## Reproducing

```bash
make test    # everything above except perf/soc
make perf    # throughput measurement + bit-exact check
make soc     # both firmware programs on the full SoC
```

Vector generation is seeded (`--seed`, default 1), so runs are exactly
reproducible; change the seed in `tools/gen_vectors.py` invocations to
resample. CI runs `make test` on every push.

## Known limitations

- Simulation-only: no formal properties, no coverage closure metrics, no
  gate-level or timing simulation. `verilator --lint-only` is wired into
  `make lint` as a static sanity pass.
- The RV32I core is verified implicitly by running firmware, not by an
  ISA compliance suite; it exists to exercise the accelerator, and only
  the instructions the firmware uses are exercised.
- Icarus Verilog is the reference simulator; the RTL avoids constructs it
  handles differently from the standard.
