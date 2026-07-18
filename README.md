# RISC-V Mesh Convergence Estimation Accelerator

A synthesizable Verilog/SystemVerilog accelerator, integrated into a small
32-bit RISC-V SoC, that computes finite-element **discretization-error
metrics** in hardware: the fixed-point **L2 error norm** between two solution
fields and the **Grid Convergence Index (GCI)** from a mesh-refinement study
(Celik et al., 2008).

The design is fully simulated and verified with Icarus Verilog against a
bit-accurate Python model *and* an independent double-precision reference.
Every number quoted below is measured from the RTL in simulation, not
estimated.

---

## What it does

A finite-element convergence study solves the same problem on successively
finer meshes and asks *how close is the discretization to zero error, and is
the mesh in the asymptotic range?* Two quantities answer that:

- **L2 error norm** — the root-mean-square difference between a field on two
  meshes, optionally normalized by the field norm (a relative error).
- **Grid Convergence Index** — a standardized, safety-factored error band
  derived from three meshes: it recovers the *observed order of accuracy*
  `p` and reports a fractional uncertainty on the finest solution.

Both are cheap per element but must run over every element of large meshes,
repeatedly. This accelerator streams the element data through a pipelined
fixed-point datapath so the host CPU is freed from the inner loop.

---

## Architecture

```mermaid
flowchart TB
    subgraph SoC[RISC-V SoC]
        CPU[rv32i_core<br/>RV32I + Zmmul<br/>multicycle]
        IMEM[IMEM<br/>16 KiB ROM]
        DMEM[DMEM 128 KiB<br/>true dual-port]
        SYS[SYSIO<br/>console + cycles + exit]
        subgraph ACC[MCE accelerator]
            CSR[CSR file]
            DMA[dual-stream<br/>read DMA]
            L2[L2 norm engine<br/>streaming]
            GCI[GCI engine<br/>scalar]
        end
    end
    CPU <-->|shared bus| IMEM
    CPU <-->|port A| DMEM
    CPU <-->|MMIO| CSR
    CPU <-->|MMIO| SYS
    CSR --> L2
    CSR --> GCI
    DMA -->|port B, dedicated| DMEM
    DMA --> L2
```

The accelerator has its **own read port** into the data RAM (port B of the
dual-port BRAM), so DMA streaming never arbitrates against CPU loads and
stores — the CPU can poll status while the engine runs at full rate.

- **`rv32i_core`** — small multicycle RV32I + Zmmul control processor
  (no divide, no CSRs, no interrupts); configures the accelerator, polls
  completion and runs the software baseline.
- **L2 engine** — accepts one `(a, b)` sample pair per cycle, accumulates a
  saturating 66-bit sum of squared differences and the field energy, then
  shares a single divide unit and a single digit-recurrence square root to
  finish the norm.
- **GCI engine** — a scalar FSM sharing one divider, one `log2` unit and one
  `pow2` unit; recovers `p` from the error ratio, handles oscillatory
  convergence, absolute/relative error and fixed-`p` mode.
- **Shared arithmetic library** — restoring divider, digit-recurrence
  `isqrt`, `log2` and `pow2`, each verified bit-exact in isolation.

See [`docs/architecture.md`](docs/architecture.md) for the datapath and FSM
details and [`docs/fixed_point.md`](docs/fixed_point.md) for the number
formats.

---

## Measured results

All figures are from Icarus Verilog simulation of the RTL, cross-checked
against `model/mce_ref.py`. Timing assumes a 100 MHz clock (a deliberately
conservative placeholder — see the note below).

### Throughput (L2 engine, `make perf`)

| Metric | Measured |
| --- | --- |
| Cycle cost | **`2N + 274` cycles** (exact, verified at N = 8192 / 32768) |
| Steady-state rate | **2.008 cycles / element** |
| Latency @ 100 MHz, N = 32768 | **0.658 ms** |
| Effective DMA read bandwidth | **398 MB/s** (2 × 4 B per element pair) |
| Projected @ 100k elements | **200,274 cycles = 2.003 ms** |

### Speedup vs software (`make soc`)

Measured on the *same* multicycle core, same workload, same arithmetic —
the software SSD loop versus the accelerator's O(N) streaming phase:

| Implementation | Cycles / element |
| --- | --- |
| Software (RV32I + Zmmul inner loop) | **64.0** |
| Accelerator | **2.27** (N = 1024) → 2.008 (large N) |
| **Speedup** | **≈ 28× at N = 1024, approaching ≈ 32× as N grows** |

### Accuracy (`make test` → `check_results.py`)

Hardware fixed-point results compared against a double-precision reference:

| Engine | Worst-case deviation | Mean deviation |
| --- | --- | --- |
| L2 norm | **0.165 %** | ~0.001 % |
| GCI | **0.007 %** | ~0.001 % |

Comfortably inside a 0.5 % bound. Results at magnitudes below ~1e-3 (fields
essentially converged to zero) sit at the fixed-point noise floor and are
checked with an absolute tolerance instead.

### Verification volume

**8,963** automated test vectors run bit-exact against the model:

| Suite | Vectors |
| --- | --- |
| Arithmetic library units | 8,023 |
| L2 engine | 300 |
| GCI engine | 500 |
| Accelerator system (DMA + CSR) | 140 + directed error/IRQ/ID cases |
| SoC firmware | demo self-check (13 comparisons) + SW baseline |

---

## Quickstart

Requirements: `iverilog` (≥ 11), `python3` with `numpy`. Optional:
`verilator` for linting.

```bash
make test     # generate vectors, run every functional testbench + checkers
make perf     # measured-throughput run and derived headline numbers
make soc      # run the demo self-check firmware and the software baseline
```

`make all` runs the full sequence. `make clean` removes generated artifacts.

---

## Register map (accelerator, base `0x4000_0000`)

| Offset | Name | Description |
| --- | --- | --- |
| 0x00 | CTRL | `[0]` start L2 `[1]` start GCI `[2]` clear `[3]` IRQ en `[4]` rel mode `[5]` fixed-p |
| 0x04 | STATUS | `[0]` busy L2 `[1]` busy GCI `[2]` done L2 `[3]` done GCI `[15:8]` flags `[16]` IRQ |
| 0x08 | N | element count (24-bit) |
| 0x0C / 0x10 | SRC_A / SRC_B | system byte addresses of vectors A / B |
| 0x14–0x28 | EPS21, EPS32, RREF, FS, FNORM, P_IN | GCI inputs |
| 0x30 / 0x34 / 0x38 | L2_ABS / NORM_A / L2_REL | L2 results (Q8.24) |
| 0x3C–0x48 | SSD, SUMSQ (64-bit each) | raw accumulators |
| 0x4C / 0x50 / 0x54 | P_OUT / GCI / RATIO | GCI results |
| 0x58 / 0x5C | CYCLES_L2 / CYCLES_GCI | measured cycle counts |
| 0x60 | ID | `0x4D43_4531` ("MCE1") |

Full details, including the flag-bit semantics, are in
[`docs/register_map.md`](docs/register_map.md).

---

## Repository layout

```
rtl/lib      shared fixed-point arithmetic (div, sqrt, log2, pow2)
rtl/accel    L2 + GCI engines, DMA, CSR, accelerator top
rtl/core     RV32I + Zmmul multicycle core
rtl/soc      SoC top (core + memories + accelerator + sysio)
model        bit-accurate Python model + double-precision reference
tools        LUT/vector generators, assembler, result checkers
tb           testbenches (unit, engine, system, SoC, performance)
fw           firmware sources + build (demo self-check, SW baseline)
docs         architecture, register map, fixed-point, verification, perf
```

---

## Notes and honest caveats

- **The 100 MHz clock is a placeholder.** No synthesis or place-and-route
  has been run, so `fMAX` is unknown. All millisecond and MB/s figures scale
  linearly with the real clock — the robust, technology-independent result
  is the **cycle count** (`2N + 274`) and the **~28–32× speedup** over
  software on the same core. Validate timing on an FPGA before quoting
  absolute latency.
- The software-baseline speedup is specific to this deliberately simple
  multicycle core; a superscalar host would narrow the gap. The comparison
  is apples-to-apples (identical arithmetic on the identical SoC), which is
  the honest way to report it.
- Fixed-point metrics are scale-invariant but assume inputs are pre-scaled
  into range; see [`docs/fixed_point.md`](docs/fixed_point.md).

## License

MIT — see [LICENSE](LICENSE).
