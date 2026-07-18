#!/usr/bin/env python3
"""rvasm.py -- minimal two-pass RV32I + Zmmul assembler.

Supports exactly the subset the firmware in fw/ uses:

  arith    : add sub and or xor slt sltu sll srl sra
             addi andi ori xori slti sltiu slli srli srai
  mul      : mul mulh mulhsu mulhu            (Zmmul)
  mem      : lw lb lbu sw sb                  (reg+imm addressing)
  ctrl     : beq bne blt bge bltu bgeu jal jalr ecall ebreak
  upper    : lui auipc
  pseudo   : li mv j nop ret
  misc     : labels, .word, '#' and '//' comments, ABI register names

Output is a flat $readmemh image (one 32-bit word per line) starting at
address 0.  Run with --selftest to check the encoder against known-good
instruction words.

Usage: rvasm.py in.s -o out.hex [--selftest]
"""
import argparse
import re
import sys

ABI = {"zero": 0, "ra": 1, "sp": 2, "gp": 3, "tp": 4,
       "t0": 5, "t1": 6, "t2": 7, "s0": 8, "fp": 8, "s1": 9,
       "a0": 10, "a1": 11, "a2": 12, "a3": 13, "a4": 14, "a5": 15,
       "a6": 16, "a7": 17, "s2": 18, "s3": 19, "s4": 20, "s5": 21,
       "s6": 22, "s7": 23, "s8": 24, "s9": 25, "s10": 26, "s11": 27,
       "t3": 28, "t4": 29, "t5": 30, "t6": 31}

R_OPS = {"add": (0, 0), "sub": (0, 0x20), "sll": (1, 0), "slt": (2, 0),
         "sltu": (3, 0), "xor": (4, 0), "srl": (5, 0), "sra": (5, 0x20),
         "or": (6, 0), "and": (7, 0),
         "mul": (0, 1), "mulh": (1, 1), "mulhsu": (2, 1), "mulhu": (3, 1)}
I_OPS = {"addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7}
SH_OPS = {"slli": (1, 0), "srli": (5, 0), "srai": (5, 0x20)}
L_OPS = {"lb": 0, "lw": 2, "lbu": 4}
S_OPS = {"sb": 0, "sw": 2}
B_OPS = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}


def reg(s):
    s = s.strip().lower()
    if s in ABI:
        return ABI[s]
    if s.startswith("x") and s[1:].isdigit() and 0 <= int(s[1:]) < 32:
        return int(s[1:])
    raise ValueError(f"bad register '{s}'")


def imm(s, labels=None):
    s = s.strip()
    if labels and s in labels:
        return labels[s]
    return int(s, 0)


def fits12(v):
    return -2048 <= v <= 2047


def enc_r(f7, rs2, rs1, f3, rd, op):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def enc_i(iv, rs1, f3, rd, op):
    return ((iv & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def enc_s(iv, rs2, rs1, f3):
    return (((iv >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | \
           (f3 << 12) | ((iv & 0x1F) << 7) | 0x23


def enc_b(iv, rs2, rs1, f3):
    return (((iv >> 12) & 1) << 31) | (((iv >> 5) & 0x3F) << 25) | \
           (rs2 << 20) | (rs1 << 15) | (f3 << 12) | \
           (((iv >> 1) & 0xF) << 8) | (((iv >> 11) & 1) << 7) | 0x63


def enc_j(iv, rd):
    return (((iv >> 20) & 1) << 31) | (((iv >> 1) & 0x3FF) << 21) | \
           (((iv >> 11) & 1) << 20) | (((iv >> 12) & 0xFF) << 12) | \
           (rd << 7) | 0x6F


def enc_u(iv, rd, op):
    return ((iv & 0xFFFFF) << 12) | (rd << 7) | op


def split_operands(rest):
    # split on commas, but keep "imm(rs1)" together
    return [p.strip() for p in rest.split(",")] if rest else []


MEM_RE = re.compile(r"^(-?\w+)\((\w+)\)$")


def li_words(imm_v):
    return 1 if fits12(imm_v) else 2


def size_of(mnem, ops):
    if mnem == "li":
        return li_words(imm(ops[1]))
    if mnem == ".word":
        return 1
    return 1


def assemble(lines):
    # pass 1: labels
    labels = {}
    pc = 0
    prog = []
    for raw in lines:
        line = raw.split("#")[0].split("//")[0].strip()
        if not line:
            continue
        while ":" in line:
            lab, line = line.split(":", 1)
            labels[lab.strip()] = pc
            line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        mnem = parts[0].lower()
        ops = split_operands(parts[1] if len(parts) > 1 else "")
        prog.append((pc, mnem, ops, raw))
        pc += 4 * size_of(mnem, ops)

    # pass 2: encode
    out = []

    def emit(w):
        out.append(w & 0xFFFFFFFF)

    for pc, mnem, ops, raw in prog:
        try:
            if mnem == ".word":
                emit(imm(ops[0], labels))
            elif mnem in R_OPS:
                f3, f7 = R_OPS[mnem]
                emit(enc_r(f7, reg(ops[2]), reg(ops[1]), f3, reg(ops[0]), 0x33))
            elif mnem in I_OPS:
                emit(enc_i(imm(ops[2], labels), reg(ops[1]), I_OPS[mnem],
                           reg(ops[0]), 0x13))
            elif mnem in SH_OPS:
                f3, f7 = SH_OPS[mnem]
                sh = imm(ops[2]) & 0x1F
                emit(enc_i((f7 << 5) | sh, reg(ops[1]), f3, reg(ops[0]), 0x13))
            elif mnem in L_OPS:
                m = MEM_RE.match(ops[1])
                emit(enc_i(imm(m.group(1)), reg(m.group(2)), L_OPS[mnem],
                           reg(ops[0]), 0x03))
            elif mnem in S_OPS:
                m = MEM_RE.match(ops[1])
                emit(enc_s(imm(m.group(1)), reg(ops[0]), reg(m.group(2)),
                           S_OPS[mnem]))
            elif mnem in B_OPS:
                off = imm(ops[2], labels) - pc if ops[2] in labels \
                    else imm(ops[2])
                emit(enc_b(off, reg(ops[1]), reg(ops[0]), B_OPS[mnem]))
            elif mnem == "lui":
                emit(enc_u(imm(ops[1], labels), reg(ops[0]), 0x37))
            elif mnem == "auipc":
                emit(enc_u(imm(ops[1], labels), reg(ops[0]), 0x17))
            elif mnem == "jal":
                if len(ops) == 1:
                    ops = ["ra", ops[0]]
                off = imm(ops[1], labels) - pc if ops[1] in labels \
                    else imm(ops[1])
                emit(enc_j(off, reg(ops[0])))
            elif mnem == "jalr":
                if len(ops) == 2 and MEM_RE.match(ops[1]):
                    m = MEM_RE.match(ops[1])
                    emit(enc_i(imm(m.group(1)), reg(m.group(2)), 0,
                               reg(ops[0]), 0x67))
                else:
                    emit(enc_i(imm(ops[2], labels), reg(ops[1]), 0,
                               reg(ops[0]), 0x67))
            elif mnem == "ecall":
                emit(0x00000073)
            elif mnem == "ebreak":
                emit(0x00100073)
            elif mnem == "nop":
                emit(enc_i(0, 0, 0, 0, 0x13))
            elif mnem == "mv":
                emit(enc_i(0, reg(ops[1]), 0, reg(ops[0]), 0x13))
            elif mnem == "j":
                off = imm(ops[0], labels) - pc if ops[0] in labels \
                    else imm(ops[0])
                emit(enc_j(off, 0))
            elif mnem == "ret":
                emit(enc_i(0, 1, 0, 0, 0x67))
            elif mnem == "li":
                v = imm(ops[1])
                rd = reg(ops[0])
                if fits12(v):
                    emit(enc_i(v, 0, 0, rd, 0x13))
                else:
                    hi = ((v + 0x800) >> 12) & 0xFFFFF
                    lo = v - ((hi << 12) if hi < 0x80000
                              else ((hi << 12) - (1 << 32)))
                    emit(enc_u(hi, rd, 0x37))
                    emit(enc_i(lo, rd, 0, rd, 0x13))
            else:
                raise ValueError(f"unknown mnemonic '{mnem}'")
        except Exception as e:
            sys.exit(f"rvasm: error at '{raw.strip()}': {e}")
    return out


def selftest():
    cases = [
        ("addi x1, x0, 5", 0x00500093),
        ("add x3, x1, x2", 0x002081B3),
        ("lui x5, 0x12345", 0x123452B7),
        ("sw x1, 0(x2)", 0x00112023),
        ("lw x1, 0(x2)", 0x00012083),
        ("jal x0, 0", 0x0000006F),
        ("jalr x0, 0(x1)", 0x00008067),
        ("ecall", 0x00000073),
        ("mul x5, x6, x7", 0x027302B3),
        ("mulh x5, x6, x7", 0x027312B3),
        ("sub x4, x2, x3", 0x40310233),
    ]
    ok = True
    for src, want in cases:
        got = assemble([src])[0]
        if got != want:
            print(f"SELFTEST FAIL: '{src}' -> {got:08x}, want {want:08x}")
            ok = False
    # branch: beq x0, x0, +8
    got = assemble(["beq x0, x0, 8"])[0]
    if got != 0x00000463:
        print(f"SELFTEST FAIL: beq -> {got:08x}, want 00000463")
        ok = False
    # label-relative branch/jump round trip
    prog = assemble(["top:", "addi x1, x1, 1", "bne x1, x2, top",
                     "j top"])
    if prog[1] != enc_b(-4, 2, 1, 1) or prog[2] != enc_j(-8, 0):
        print("SELFTEST FAIL: label-relative encodings")
        ok = False
    print("rvasm selftest:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src", nargs="?")
    ap.add_argument("-o", "--out")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        sys.exit(selftest())
    with open(args.src) as f:
        words = assemble(f.readlines())
    with open(args.out, "w") as f:
        for w in words:
            f.write(f"{w:08x}\n")
    print(f"rvasm: {args.src} -> {args.out} ({len(words)} words)")


if __name__ == "__main__":
    main()
