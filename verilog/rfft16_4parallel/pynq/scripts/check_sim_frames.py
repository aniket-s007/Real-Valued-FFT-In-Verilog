"""
check_sim_frames.py -- compares the frames the AXI testbench wrote
(log/sim_frames.txt: raw ints straight out of the simulated OUT registers)
against the python fixed-point model in host/rfft16_sw.py, and reports the
error against numpy.fft.rfft.

    python scripts/check_sim_frames.py [path/to/sim_frames.txt]
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "host"))
import rfft16_sw as sw


def read_frames(path):
    frames = []
    with open(path) as f:
        for line in f:
            parts = line.split()
            if not parts:
                continue
            if parts[0] == "frame":
                frames.append({})
            elif parts[0] in ("IN", "OUT"):
                frames[-1][parts[0]] = [int(v) for v in parts[1:]]
            elif parts[0] == "CYCLES":
                frames[-1]["CYCLES"] = int(parts[1])
    return frames


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "log", "sim_frames.txt")
    frames = read_frames(path)
    bad = 0
    for n, fr in enumerate(frames):
        model = sw.fixed_s4(fr["IN"])
        wrong = [i for i in range(16) if model[i] != fr["OUT"][i]]
        X_hw = sw.unscramble(fr["OUT"])
        X_np = sw.reference_rfft(fr["IN"])
        err = sw.max_abs_error(X_hw, X_np)
        ok = "PASS" if not wrong else "FAIL idx %s" % wrong
        print(f"frame {n}: model vs sim ints: {ok:<10}  cycles={fr['CYCLES']}  max |X_hw - numpy| = {err:.5f}")
        if wrong:
            bad += 1
            print("   model:", model)
            print("   sim:  ", fr["OUT"])
    if bad == 0:
        print(f"ALL {len(frames)} FRAMES: python fixed-point model == simulated hardware, bit for bit")
    else:
        print(f"{bad} FRAME(S) DISAGREE")
    sys.exit(1 if bad else 0)


main()
