# Register map

Accelerator CSR window, base `0x4000_0000`, 32-bit registers, byte offsets.
All registers are word-access only (the SoC decodes `addr[7:0]`).

## Registers

| Offset | Name | Access | Description |
| --- | --- | --- | --- |
| 0x00 | CTRL | R/W | control — see bit table below |
| 0x04 | STATUS | RO | status — see bit table below |
| 0x08 | N | R/W | element count for the L2 job, 24-bit |
| 0x0C | SRC_A | R/W | system byte address of vector A (in DMEM) |
| 0x10 | SRC_B | R/W | system byte address of vector B (in DMEM) |
| 0x14 | EPS21 | R/W | GCI: `f2 - f1`, signed Q8.24 |
| 0x18 | EPS32 | R/W | GCI: `f3 - f2`, signed Q8.24 |
| 0x1C | RREF | R/W | GCI: refinement ratio `r`, unsigned Q16.16, must be > 1.0 |
| 0x20 | FS | R/W | GCI: safety factor `Fs`, unsigned Q16.16 (1.25 or 3.0 typical) |
| 0x24 | FNORM | R/W | GCI: normalization `|f1|`, unsigned Q8.24; 0 = absolute mode |
| 0x28 | P_IN | R/W | GCI: formal order `p`, signed Q8.24 (fixed-p mode only) |
| 0x30 | L2_ABS | RO | absolute L2 norm, unsigned Q8.24 |
| 0x34 | NORM_A | RO | field norm `sqrt(mean(a^2))`, unsigned Q8.24 (rel mode) |
| 0x38 | L2_REL | RO | relative L2 norm, unsigned Q8.24 (rel mode) |
| 0x3C | SSD_LO | RO | sum of squared differences, low word (Q32.32) |
| 0x40 | SSD_HI | RO | sum of squared differences, high word |
| 0x44 | SUMSQ_LO | RO | sum of `a^2`, low word (Q32.32) |
| 0x48 | SUMSQ_HI | RO | sum of `a^2`, high word |
| 0x4C | P_OUT | RO | observed (or echoed fixed) order `p`, signed Q8.24 |
| 0x50 | GCI | RO | Grid Convergence Index, unsigned Q8.24 |
| 0x54 | RATIO | RO | `|eps32| / |eps21|`, unsigned Q16.16 |
| 0x58 | CYCLES_L2 | RO | cycles from L2 start-accept to done |
| 0x5C | CYCLES_GCI | RO | cycles from GCI start-accept to done |
| 0x60 | ID | RO | `0x4D43_4531` — ASCII "MCE1" |

Unmapped offsets read as zero; writes to them are ignored.

## CTRL (0x00)

| Bit | Name | Type | Meaning |
| --- | --- | --- | --- |
| 0 | START_L2 | W1P | start the L2 job; ignored while L2 side is busy |
| 1 | START_GCI | W1P | start the GCI job; ignored while GCI engine is busy |
| 2 | CLEAR | W1P | clear both done bits and both flag bytes |
| 3 | IRQ_EN | R/W | enable the level interrupt |
| 4 | MODE_REL | R/W | L2: also compute NORM_A and L2_REL |
| 5 | MODE_FIXEDP | R/W | GCI: use P_IN and `r^p - 1` denominator |

`W1P` = write-1-to-pulse. Mode and IRQ_EN bits are stored and readable;
they may be written in the same word as a START bit (they take effect for
that job).

## STATUS (0x04)

| Bit | Name | Meaning |
| --- | --- | --- |
| 0 | BUSY_L2 | DMA or L2 engine active |
| 1 | BUSY_GCI | GCI engine active |
| 2 | DONE_L2 | sticky; cleared by CLEAR or the next START_L2 |
| 3 | DONE_GCI | sticky; cleared by CLEAR or the next START_GCI |
| 15:8 | FLAGS | OR of the two per-engine flag bytes (bit layout below) |
| 16 | IRQ | `IRQ_EN & (DONE_L2 | DONE_GCI)` |

## Flag byte (STATUS[15:8], bit positions within the byte)

| Bit | Name | Set by | Meaning |
| --- | --- | --- | --- |
| 0 | OVF | L2 | an accumulator saturated (SSD or SUMSQ) |
| 1 | DIVZERO | both | N = 0, eps21 = 0, or a zero denominator |
| 2 | OSC | GCI | eps21/eps32 signs differ — oscillatory convergence; computation continued on magnitudes |
| 3 | LOGDOMAIN | GCI | eps32 = 0 (log of zero requested) |
| 4 | NONCONV | GCI | `r^p <= 1` — not in the convergent regime; GCI forced to 0 |
| 5 | SATQ | both | a result saturated its output format |
| 6 | RERR | GCI | `r <= 1.0` — invalid refinement ratio |
| 7 | ADDRERR | L2 | SRC_A/SRC_B misaligned or outside DMEM; job refused |

Flags are per-engine sticky: starting an engine clears only that engine's
byte, so after a job completes its flags describe exactly that job.
Error-terminating conditions (DIVZERO, LOGDOMAIN, RERR, ADDRERR, NONCONV)
still set the engine's DONE bit so polling firmware always terminates.

## Programming sequences

L2 job (relative mode):

```
write N       = element count
write SRC_A   = 0x1000_xxxx     ; byte address of A in DMEM
write SRC_B   = 0x1000_yyyy
write CTRL    = (1<<4) | (1<<0) ; MODE_REL + START_L2
poll  STATUS until bit 2 (DONE_L2)
read  L2_ABS, NORM_A, L2_REL    ; check STATUS[15:8] == 0
```

GCI job (observed-p): write EPS21/EPS32/RREF/FS/FNORM, then
`CTRL = (1<<1)`, poll STATUS bit 3, read P_OUT/GCI/RATIO.

A convenient chaining pattern: run the L2 job on mesh pairs (2,1) and
(3,2) first, then write the resulting `L2_ABS` values straight into
EPS21/EPS32 — both are Q8.24, no conversion needed.
