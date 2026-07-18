# Performance

Every number here is measured from RTL simulation, with the measurement
method stated. Nothing is estimated. Reproduce with `make perf` and
`make soc`.

## Measurement method

- The accelerator's own `CYCLES_L2` counter (start-accept → done) is the
  primary instrument; it is the same counter firmware reads.
- `tb_perf` fills a 256 KiB RAM configuration with a seeded xorshift32
  stream (replicated exactly in `tools/check_perf.py`, which also verifies
  the run's results bit-exactly against the model — a perf run that
  computed the wrong answer would fail).
- The software baseline runs on the SoC's own core, timed with the SYSIO
  free-running cycle counter around the inner loop only.

## Accelerator throughput

Measured cost, exact at both sizes tried:

```
cycles(N) = 2N + 274
```

| N | Cycles | Cycles/elem |
| --- | --- | --- |
| 8,192 | 16,658 | 2.033 |
| 32,768 | 65,810 | 2.008 |
| 100,000 (projected) | 200,274 | 2.003 |

The `2N` term is the DMA: two 32-bit words fetched per element through one
read port at one word per cycle. The 274-cycle tail is the O(1) scalar
finish (divide → sqrt → divide → sqrt → divide for relative mode) plus
handshakes, and is independent of N. The projection to 100k elements is a
two-parameter linear model with both parameters measured — the design has
no caches or arbitration that could bend the line.

At 100 MHz: **0.658 ms** for N = 32768, **2.003 ms** for 100k elements,
and an effective **398 MB/s** DMA read rate (8 bytes per element pair /
2.008 cycles at 10 ns).

## Software baseline and speedup

The baseline (`fw/l2_sw.s`) is the same computation the streaming phase
performs — Q16.16 subtract, 32×32→64 square via `mul`+`mulh`, 64-bit
accumulate with carry — executed by the SoC's own RV32I core:

| Implementation | N | Cycles | Cycles/elem |
| --- | --- | --- | --- |
| Software loop | 1,024 | 65,546 | 64.0 |
| Accelerator | 1,024 | 2,322 | 2.27 |
| Accelerator | 32,768 | 65,810 | 2.008 |

**Speedup: 28.2× at N = 1024**, approaching **31.9×** asymptotically as
the fixed tail amortizes. At 100k elements the software loop would need
~6.4 M cycles (64 ms at 100 MHz) versus the accelerator's 2.0 ms.

### What this comparison does and does not claim

- Both sides run on the identical SoC and identical arithmetic, so the
  ratio isolates exactly what the accelerator contributes: it replaces a
  ~13-instruction, ~64-cycle-per-element scalar loop on a multicycle core
  with a 2-cycle-per-element DMA-fed datapath.
- The 64 cyc/elem software figure is a property of this deliberately
  simple 3–4 CPI core. A pipelined RV32IM core at ~1.3 CPI would run the
  loop in roughly 17 cycles/element, for a ~8× speedup; a superscalar
  host with SIMD would narrow it further. The honest, portable claims are
  the accelerator's **absolute** cost (2 cycles/element, `2N + 274`) and
  the measured ratio **on this SoC**.
- The software figure times the O(N) loop only. The O(1) scalar tail
  (~274 cycles in hardware; a software sqrt would cost a few thousand
  cycles once) is excluded from both sides; including it would slightly
  favor the accelerator.

## GCI engine latency

A GCI evaluation is a fixed scalar sequence — three `log2` runs (~18
cycles each), two ~65-cycle divides on the common path, plus control:
`CYCLES_GCI` measures ~200–420 cycles depending on mode and early exits.
It is negligible next to any L2 job and exists so the whole study
(two norms + index) completes without CPU arithmetic.

## Clock-frequency caveat

**100 MHz is a reporting convention, not a synthesis result.** No
synthesis, place-and-route or static timing has been run, so fMAX is
unknown. The likely critical paths (the 66-bit saturating accumulate and
the 32×32 products) have straightforward pipeline cuts if a target clock
needs them — the engines are latency-insensitive behind valid/ready, so
adding a register stage changes the tail constant, not the architecture.
Cycle counts and the speedup ratio are clock-independent; validate on an
FPGA before quoting absolute milliseconds or MB/s.
