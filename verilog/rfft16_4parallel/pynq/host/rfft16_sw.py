"""
rfft16_sw.py -- software side of the PYNQ-Z2 test for the 4-parallel N=16
RFFT core (rtl/top_stage1_stage2_stage3_stage4.v).

Two software references live here, on purpose:

  1. fixed_s4(x_int) -- a bit-accurate integer twin of the RTL: same
     Q1.15 inputs, same 14-bit twiddles, same halving butterfly (floor, /2,
     no rounding, no clamp -- floor-halving never overflows) as real_bf.v.
     Valid for ANY Q1.15 input. The hardware must match this EXACTLY (0
     mismatching ints). Any difference means a hardware/board/wiring
     problem, not "rounding".

  2. numpy.fft.rfft -- the ideal floating-point FFT. The hardware will NOT
     match this exactly (16-bit words, 14-bit twiddles); the gap is the
     fixed-point quantization error and is what the notebook reports.

Written as plain loops/lists (numpy only for the reference FFT), mirroring
python/models/2013architecture_N16_4parallel.py stage by stage.
"""

N = 16
WIDTH = 16                      # data word width (rtl WIDTH)
TWIDDLE_WIDTH = 14              # twiddle width (rtl TWIDDLE_WIDTH)
SCALE = 1 << (WIDTH - 1)        # Q1.15: real value = int / 32768
GAIN = 16                       # 4 halvings (one per butterfly column) -> output is 1/16

# 40-bit master twiddles, copied from stage2.v / stage3.v: phi -> (cos, sin)
MASTER_WIDTH = 40
MASTER = {
    0: (549755813887, 0),
    1: (507908144330, -210382441821),
    2: (388736063997, -388736063997),
    3: (210382441821, -507908144330),
    4: (0, -549755813888),
}


# ---------------------------------------------------------------------------
# fixed-point helpers (each one mirrors a function/wire in the RTL)
# ---------------------------------------------------------------------------

def wrap(v, bits):
    """Two's-complement wrap to `bits` (what a Verilog assign to a narrower reg does)."""
    v &= (1 << bits) - 1
    if v >= 1 << (bits - 1):
        v -= 1 << bits
    return v


def sat(v, bits):
    """Clamp to the signed `bits` range."""
    hi = (1 << (bits - 1)) - 1
    lo = -(1 << (bits - 1))
    if v > hi:
        return hi
    if v < lo:
        return lo
    return v


def twiddle(phi):
    """(cos, sin) coefficients: top TWIDDLE_WIDTH bits of the 40-bit master constant."""
    c, s = MASTER[phi]
    return c >> (MASTER_WIDTH - TWIDDLE_WIDTH), s >> (MASTER_WIDTH - TWIDDLE_WIDTH)


def bf(in1, in2, pass_thru=False):
    """Halving BF box (real_bf.v): select (in1 + in2, in1 - in2), or in
    pass-through (in1, in2), THEN halve by 1 bit (floor, no rounding
    constant) -- same shift for every path, which is what keeps the
    pipeline's gain uniform (every path is halved at every column).
    Floor-halving can't go past +2^(W-1)-1, but it can reach -2^(W-1)
    (e.g. bf(-32768,-32768)). Stages 2, 3 and 4 each negate a butterfly
    output, and two's complement has no +2^(W-1), so negating that value
    would wrap back to itself. real_bf therefore clamps that one value
    to -2^(W-1)+1."""
    s = in1 if pass_thru else in1 + in2
    d = in2 if pass_thru else in1 - in2
    lo = -(1 << (WIDTH - 1))
    qs = s >> 1
    qd = d >> 1
    if qs == lo:
        qs = lo + 1
    if qd == lo:
        qd = lo + 1
    return qs, qd


def rotator(re_in, im_in, phi, in_width):
    """W^k box (rotator.v): unit gain; multiply by the twiddle, shift down
    (floor, no rounding constant), keep in_width+1 bits. No saturation: its
    outputs never reach the limit."""
    c, s = twiddle(phi)
    shift = TWIDDLE_WIDTH - 1
    r = wrap((re_in * c - im_in * s) >> shift, in_width + 1)
    im = wrap((im_in * c + re_in * s) >> shift, in_width + 1)
    return r, im


def halve1(v):
    """round, halve by 1 bit, keep WIDTH bits (rotator lane of stage 2)."""
    return wrap((v + 1) >> 1, WIDTH)


# ---------------------------------------------------------------------------
# the four pipeline columns, on ints, same index structure as the python model
# ---------------------------------------------------------------------------

def stage1(x):
    s1 = [0] * N
    for k in range(4):
        s1[k], s1[k + 8] = bf(x[k], x[k + 8])             # top BF
        s1[k + 4], s1[k + 12] = bf(x[k + 4], x[k + 12])   # bottom BF
    return s1


def stage2(s1):
    s2 = [0] * N
    for k in range(4):
        s2[k], s2[k + 4] = bf(s1[k], s1[k + 4])           # top BF
        A = s1[8 + k]
        B = wrap(-s1[12 + k], WIDTH)                      # Eq.(7) negate
        r, im = rotator(A, B, k, WIDTH)                   # twiddle k
        s2[8 + k], s2[12 + k] = halve1(r), halve1(im)
    return s2


def stage3(s2):
    s3 = [0] * N
    for i in range(2):                                    # rows 0-3: real BF
        s3[i], s3[i + 2] = bf(s2[i], s2[i + 2])
    for k in range(2):                                    # rows 4-7: Eq.(7), pass-through BF, twiddle 0, 2
        A, B = bf(s2[4 + k], wrap(-s2[6 + k], WIDTH), pass_thru=True)
        r, im = rotator(A, B, 2 * k, WIDTH)
        s3[4 + k], s3[6 + k] = wrap(r, WIDTH), wrap(im, WIDTH)
    for k in range(2):                                    # rows 8-15: complex BF, twiddle 0, 4
        s3[8 + k], dr = bf(s2[8 + k], s2[10 + k])
        s3[12 + k], di = bf(s2[12 + k], s2[14 + k])
        r, im = rotator(dr, di, 4 * k, WIDTH)
        s3[10 + k], s3[14 + k] = wrap(r, WIDTH), wrap(im, WIDTH)
    return s3


def stage4(s3):
    s4 = [0] * N
    s4[0], s4[1] = bf(s3[0], s3[1])                       # -> X0, X8
    a, b = bf(s3[2], s3[3], pass_thru=True)               # -> X4 (pass-through, imag negated)
    s4[2], s4[3] = a, -b
    s4[4], s4[5] = bf(s3[4], s3[5])                       # -> X2, X6
    s4[6], s4[7] = bf(s3[6], s3[7])
    s4[8], s4[9] = bf(s3[8], s3[9])                       # -> X1, X7
    s4[12], s4[13] = bf(s3[12], s3[13])
    s4[10], s4[11] = bf(s3[10], s3[11])                   # -> X5, X3
    s4[14], s4[15] = bf(s3[14], s3[15])
    return s4


def fixed_s4(x_int):
    """Bit-accurate model of the whole core: 16 Q1.15 ints in -> the 16 raw
    s4[] ints the hardware produces (same order as the OUT registers)."""
    return stage4(stage3(stage2(stage1(x_int))))


# ---------------------------------------------------------------------------
# input quantization + output reordering
# ---------------------------------------------------------------------------

def to_q15(x):
    """float in [-1, 1) -> Q1.15 int, round half away from zero, clamped."""
    out = []
    for v in x:
        scaled = v * SCALE
        q = int(scaled + 0.5) if scaled >= 0 else int(scaled - 0.5)
        out.append(sat(q, WIDTH))
    return out


def unscramble(s4):
    """Raw s4[] ints -> the 9 bins X[0..8] (complex, TRUE-FFT scale: the
    hardware's built-in 1/16 undone and Q1.15 converted back to float)."""
    raw_map = [
        (0, None, 0), (1, None, 8),
        (2, 3, 4),
        (4, 6, 2), (5, 7, 10),
        (8, 12, 1), (9, 13, 9),
        (10, 14, 5), (11, 15, 13),
    ]
    X = [0j] * (N // 2 + 1)
    for re_idx, im_idx, vbin in raw_map:
        re = s4[re_idx] * GAIN / SCALE
        im = s4[im_idx] * GAIN / SCALE if im_idx is not None else 0.0
        val = complex(re, im)
        if vbin <= N // 2:
            X[vbin] = val
        else:
            X[N - vbin] = val.conjugate()
    return X


def reference_rfft(x_int):
    """numpy's ideal FFT of the same quantized input the hardware sees."""
    import numpy as np
    return list(np.fft.rfft([v / SCALE for v in x_int]))


def max_abs_error(X_a, X_b):
    return max(abs(a - b) for a, b in zip(X_a, X_b))


# ---------------------------------------------------------------------------
# the fixed test frame every testbench in this project uses
# ---------------------------------------------------------------------------
NOMINAL_X = [
    0.10, -0.25, 0.40, -0.55,
    0.65, -0.05, 0.30, -0.80,
    0.15, 0.45, -0.35, 0.60,
    -0.70, 0.20, -0.10, 0.50,
]


if __name__ == "__main__":
    x_int = to_q15(NOMINAL_X)
    s4 = fixed_s4(x_int)
    X_hw = unscramble(s4)
    X_np = reference_rfft(x_int)
    print("x (Q1.15 ints):", x_int)
    print("s4 (raw ints):  ", s4)
    print(" k |      fixed-point model      |         numpy.fft.rfft        |  abs err")
    for k in range(N // 2 + 1):
        a, b = X_hw[k], X_np[k]
        print(f"{k:2d} | {a.real:+9.5f} {a.imag:+9.5f}j | {b.real:+9.5f} {b.imag:+9.5f}j | {abs(a - b):.2e}")
    print("max abs error vs numpy:", max_abs_error(X_hw, X_np))
