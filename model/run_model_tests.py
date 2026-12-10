#!/usr/bin/env python3
"""
run_model_tests.py -- Checks the register-level model (RxModel) against the
reference (the spec) for every configuration we plan to build.

Usage:  python3 run_model_tests.py [--quick]
"""
import sys
import time

from mac_model import RxModel, collect, compare, good_frame, make_stream, reference_rx

CONFIGS = [  # (W bytes/cycle, dpipe, label)
    (1, 0, "V1  W=1  CRC unsplit"),
    (8, 0, "V2  W=8  CRC unsplit"),
    (8, 1, "V3  W=8  CRC split"),
    (8, 2, "V3b W=8  CRC split, data half over 2 cycles"),
    (16, 0, "W=16 CRC unsplit"),
    (16, 1, "W=16 CRC split"),
    (16, 2, "V4  W=16 CRC split, data half over 2 cycles"),
    (2, 1, "W=2"),
    (4, 2, "W=4"),
]


def run(W, dpipe, seed, nframes):
    words, stream, notes = make_stream(W, seed=seed, nframes=nframes)
    want = reference_rx(stream)
    m = RxModel(W, dpipe)
    outs = [m.step(dv, d) for dv, d in words]
    for _ in range(m.D + 10):                      # flush the pipeline
        outs.append(m.step(0, 0))
    got, errs = collect(outs, W)
    errs += m.check_errors + compare(got, want)
    nbad = sum(f["bad"] for f in want)
    return errs, len(want), nbad, len(words)


def latency(W, dpipe):
    """Cycles from the first frame byte entering to it leaving."""
    import random
    stream = [(0, 0)] * (2 * W) + [(1, 0x55)] * 7 + [(1, 0xD5)]
    stream += [(1, b) for b in good_frame(random.Random(5), 100)] + [(0, 0)] * (40 * W)
    while len(stream) % W:
        stream.append((0, 0))
    words = []
    for k in range(0, len(stream), W):
        dv = sum(stream[k + i][0] << i for i in range(W))
        d = sum(stream[k + i][1] << (8 * i) for i in range(W))
        words.append((dv, d))
    first_byte_word = (2 * W + 8) // W
    m = RxModel(W, dpipe)
    for cyc, (dv, d) in enumerate(words):
        o = m.step(dv, d)
        if o["valid"] and o["first"]:
            return cyc - first_byte_word
    return None


def main():
    quick = "--quick" in sys.argv
    total_fail = 0
    for W, dpipe, label in CONFIGS:
        t0 = time.time()
        seeds = [1, 2] if quick else [1, 2, 3]
        nframes = 60 if W == 1 else (150 if quick else 300)
        fails, nf, nb, nw = [], 0, 0, 0
        for s in seeds:
            e, a, b, c = run(W, dpipe, s, nframes)
            fails += e
            nf += a
            nb += b
            nw += c
        status = "PASS" if not fails else "FAIL"
        total_fail += bool(fails)
        print(f"{status}  {label:45s} frames={nf:5d} (bad {nb:4d}) cycles={nw:7d} "
              f"latency={latency(W, dpipe)} cyc  [{time.time()-t0:.1f}s]")
        for e in fails[:5]:
            print("      ", e)
    print("\nALL PASS" if not total_fail else f"\n{total_fail} config(s) FAILED")
    return total_fail


if __name__ == "__main__":
    sys.exit(main())
