# Fixed-point design

Every quantity in the design has a fixed binary-point format chosen for its
dynamic range. This document is the contract between the hardware, the
model and any user code.

## Formats

| Quantity | Format | Range / resolution |
| --- | --- | --- |
| Stream samples `a`, `b` | signed Q16.16 | ±32768, res 1.5e-5 |
| SSD, SUMSQ accumulators | unsigned Q32.32 (64-bit, saturating) | 0 .. ~4.3e9 |
| eps21, eps32, P_IN, P_OUT | signed Q8.24 | ±128, res 6.0e-8 |
| L2_ABS, NORM_A, L2_REL, GCI, FNORM, EA | unsigned Q8.24 | 0 .. 256, res 6.0e-8 |
| RREF (`r`), FS, RATIO | unsigned Q16.16 | 0 .. 65536, res 1.5e-5 |
| log2 outputs (internal) | signed Q16.16 | ±32768 |
| pow2 LUT constants (internal) | Q2.30 | ~1.0 .. 2.0, res 9.3e-10 |

Why Q8.24 for the metrics: error norms and GCI values are *small* numbers
in practice (a converged study reports fractions of a percent). Spending
24 fraction bits gives ~7 decimal digits of resolution where the answers
actually live, at the cost of capping results at 256 — see saturation
below.

## Rounding policy: truncation everywhere

All shifts and format conversions **truncate** (floor for the unsigned
magnitudes the datapath works on). One consistent rule keeps the RTL and
the Python model trivially bit-identical — the model uses plain integer
`>>` and so does the hardware. The cost is up to 1 LSB of downward bias
per conversion, which the measured accuracy numbers absorb without
approaching the 0.5 % bound. Round-to-nearest would add an adder per
conversion site for accuracy nobody needs here.

## Saturation, never wrap

Three places can exceed their format, and all three saturate with a sticky
flag instead of wrapping:

1. **The 64-bit accumulators** (`OVF`). A wrapped sum of squares is
   silently wrong in the worst way — small, plausible, meaningless.
   Saturation is pessimistic and detectable.
2. **The Q8.24 root** (`SATQ`): if `SSD/N >= 2^48`, the true norm is
   ≥ 256.0 and cannot be represented; the result pins to `0xFFFF_FFFF`.
3. **Division quotients** (`SATQ`): `l2_rel`, `p`, `ratio`, `ea` and `gci`
   clamp to their format maxima (signed quantities clamp to ±(2^31 - 1)
   in raw terms).

The design deliberately does **not** try to rescale internally: the
metrics are scale-invariant, so the correct fix for saturation lives with
the data producer.

## Pre-scaling guidance

If your fields are large (|a| approaching the Q16.16 limit or norms
approaching 256), scale both fields by a power of two before loading them
into DMEM:

- `l2_rel`, `p`, `ratio` and `GCI`-with-`fnorm` are ratios — completely
  unchanged by common scaling.
- `l2_abs` and `norm_a` scale by exactly the factor you applied; multiply
  back in software (a shift).

Powers of two are exact in binary fixed point, so pre-scaling costs zero
accuracy.

## Where the error actually comes from

Measured against a double-precision reference (`make test`):

| Path | Worst deviation | Dominant source |
| --- | --- | --- |
| L2 norm | 0.165 % | input quantization to Q16.16, then `isqrt` truncation |
| GCI (observed p) | 0.007 % | `log2` mantissa iteration (16 fraction bits) |
| model `log2` vs exact | 1.5e-5 abs | 16 squaring iterations |
| model `pow2` vs exact | 6.1e-5 rel | Q2.30 LUT constants, 16 terms |

Results with magnitude below ~1e-3 sit at the compounded truncation floor
of the divide→sqrt pipeline (up to ~1e-4 absolute); they are reported
against an absolute tolerance since a relative error on a value that is
numerically zero is not meaningful. In a convergence study those values
mean "converged below measurement resolution", which the flags make
explicit rather than hiding.

## Conversion cheat sheet

```
float -> Q16.16 :  raw = round(x * 65536)
float -> Q8.24  :  raw = round(x * 16777216)
Q8.24 -> float  :  x = raw / 16777216.0        (unsigned results)
                   x = sext32(raw) / 16777216.0 (signed: eps, p)
```

`model/mce_ref.py` exposes the exact conversions the test suite uses.
