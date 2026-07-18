# Architecture

This document explains how the design works and why it is built the way it
is. It assumes you have skimmed the README's block diagram.

## 1. System overview

The SoC is a single-master system: the RV32I core owns the one shared bus.
Four slaves decode on `addr[31:28]`:

| Region | Base | Contents |
| --- | --- | --- |
| `0x0` | `0x0000_0000` | 16 KiB instruction ROM (`$readmemh` at load) |
| `0x1` | `0x1000_0000` | 128 KiB data RAM, true dual-port |
| `0x4` | `0x4000_0000` | accelerator CSR window (256 B) |
| `0x8` | `0x8000_0000` | SYSIO: console char, exit word, cycle counter |

The bus is a minimal valid/ready request channel with registered read data
(`m_rvalid` one cycle after acceptance) and byte write strobes. All slaves
are single-cycle, so `m_ready` is tied high and read data always returns the
cycle after the request. This is deliberately the simplest protocol that
still resembles how a real interconnect behaves (request/response split,
registered returns), so the core and accelerator would port to AXI-Lite
with a thin adapter.

### The dedicated DMA port

The data RAM is a true dual-port BRAM. Port A carries CPU loads/stores;
port B is a read-only port owned exclusively by the accelerator's DMA.
This is the key system-level decision: **accelerator streaming never
arbitrates with the CPU**. The CPU can sit in a status-polling loop at full
speed while the DMA reads one word per cycle, and neither slows the other.
The cost is one extra BRAM port, which block RAMs on FPGAs provide for
free.

## 2. The L2 datapath

The L2 job computes, over N Q16.16 samples:

```
SSD     = sum (a_i - b_i)^2          (Q32.32, 64-bit saturating)
l2_abs  = sqrt(SSD / N)              (Q8.24)
norm_a  = sqrt((sum a_i^2) / N)      (Q8.24, relative mode)
l2_rel  = l2_abs / norm_a            (Q8.24, relative mode)
```

### Streaming phase

The engine accepts one `(a, b)` pair per cycle through a valid/ready
stream. Per cycle it computes `d = a - b` (33-bit), squares it into a
66-bit product, and adds it to a 66-bit saturating accumulator; in relative
mode a second accumulator sums `a^2`. Both accumulators saturate to
all-ones with a sticky overflow flag rather than wrapping — a wrapped sum
of squares is silently, catastrophically wrong, while a saturated one is
detectably pessimistic.

### Scalar tail

After the last sample the FSM walks a fixed sequence sharing **one**
restoring divider and **one** digit-recurrence square root:

```
DIV_MEAN  : SSD / N                  (64/64 restoring divide, ~66 cycles)
SQRT      : isqrt of the mean        (32 iterations)
DIV_MEANA : (sum a^2) / N            (relative mode only)
SQRT_NA   : isqrt                    (relative mode only)
DIV_REL   : (l2_abs << 24) / norm_a  (relative mode only)
```

Sharing one divider and one root unit keeps area flat; the tail is O(1)
(~274 cycles total including handshakes) and amortizes to nothing at real
mesh sizes, so there is no reason to spend area pipelining it.

`sqrt(mean)` needs one subtlety: if `mean >= 2^48`, the true root is >=
256.0 and does not fit Q8.24. The result saturates to `0xFFFF_FFFF` with
the `SATQ` flag — again, detectable rather than wrong. The metrics are
scale-invariant, so oversized fields should simply be pre-scaled
(see `docs/fixed_point.md`).

## 3. The DMA read engine

`mce_dma_rd` fetches the A and B arrays through the dedicated RAM port:

- The issue counter walks `0 .. 2N-1`; the LSB is the stream tag
  (even = A, odd = B) and the remaining bits are the word offset, so A/B
  reads interleave perfectly and each stream advances every other cycle.
- BRAM reads have one cycle of latency, so a one-stage tag pipeline
  travels alongside the address and routes each returning word into a
  4-deep FIFO per stream.
- The issue logic counts in-flight words against FIFO space, so it can
  never overrun; the L2 engine consumes a pair whenever both FIFOs are
  non-empty.

Steady state issues one word per cycle: **~2 cycles per element pair**,
which is exactly what the measured `2N + 274` cycle cost shows. The
dedicated port means this rate is unconditional.

## 4. The GCI engine

The Grid Convergence Index (Celik et al., 2008, constant refinement ratio
`r`) takes the two successive error magnitudes `eps21 = f2 - f1`,
`eps32 = f3 - f2` (finest mesh = f1) and computes:

```
p      = log(|eps32| / |eps21|) / log(r)      observed order of accuracy
ratio  = |eps32| / |eps21|
ea     = |eps21| / fnorm    (or |eps21| if fnorm == 0)
GCI    = Fs * ea / (r^p - 1)
```

The engine is a scalar FSM sharing one divider, one `log2` unit and one
`pow2` unit. Design points worth knowing for an interview:

- **Logs instead of a general power.** `p` needs `log(ratio)/log(r)`; using
  base-2 logs makes the hardware a normalize-and-square mantissa iterator
  (16 iterations, one multiply each) instead of anything transcendental.
  The format offsets of Q16.16 inputs cancel in the subtraction.
- **Observed-p mode uses an identity.** With constant `r`,
  `r^p_observed == ratio` exactly, so the denominator `r^p - 1` is just
  `ratio - 1` — no `pow2` needed at all on the common path. `pow2` (LUT
  multiplies against `2^(2^-j)` constants) only runs in fixed-p mode, where
  the user supplies a formal order.
- **Oscillatory convergence** (sign change between eps21/eps32) sets the
  `OSC` flag and continues on magnitudes; `r <= 1`, zero epsilons and
  `ratio <= 1` (non-convergent) short-circuit with dedicated flags and
  zeroed results, mirroring how a numerical library would refuse the
  computation rather than emit nonsense.
- Every divide-state issues its request with a one-shot guard so the shared
  divider sees exactly one `start` pulse per operation.

## 5. The CSR block and job control

The CSR file lives inside `mce_accel_top`. Control semantics:

- `START_*` while the engine is busy is ignored (write-1-to-start,
  level-checked). Starting an engine clears that engine's sticky `done`
  and flag byte, so each job's flags describe that job only.
- The two engines run **concurrently** — an L2 stream and a GCI evaluation
  can overlap, since they share nothing but the CSR file.
- Bad L2 source addresses (misaligned, below DMEM base, or extending past
  the end of DMEM — checked with 33-bit arithmetic so address wrap cannot
  sneak past) set `ADDRERR`, set `done`, and never start the DMA.
- `CYCLES_L2` / `CYCLES_GCI` count from start-accept to done, giving
  firmware a free performance counter that the testbenches also use for
  the reported measurements.
- `IRQ = IRQ_EN & (done_l2 | done_gci)`, a level interrupt cleared by
  `CLEAR` or by starting the next job. The demo firmware polls instead —
  the core has no interrupt support by design — but the signal is exported
  for integration into a bigger system.

## 6. The RV32I core

`rv32i_core` is a multicycle (non-pipelined) RV32I + Zmmul core: FETCH →
FETCH_WAIT → EXECUTE (→ MEM_WAIT). Three cycles for ALU/branch/jump ops,
four for loads. ECALL/EBREAK halt the core, which the testbench treats as
end-of-program. No divide, no CSRs, no interrupts: the firmware needs none
of them, and every removed feature is a class of bugs that cannot exist.
It is a control processor; the accelerator is the point. The measured
64 cycles/element software baseline is exactly what this simplicity costs
on the inner loop — which is the honest motivation for the accelerator.

## 7. What would change for silicon/FPGA

- Timing: the 66-bit accumulate and the 32x32 products are the likely
  critical paths; both have obvious pipeline cuts (the engines are
  latency-insensitive behind valid/ready).
- The behavioral dual-port RAM maps directly to FPGA BRAM; the `pow2` LUT
  constants become a small ROM.
- The bus adapter to AXI-Lite is mechanical (one outstanding transaction,
  registered reads already match).
