#!/usr/bin/env python3
"""
gen_vectors.py -- Writes test vectors for tb_mac_rx.sv.

  python3 gen_vectors.py W OUTDIR [--seed N] [--frames N]

Creates
  OUTDIR/stim_W<W>.txt       one line per clock: "<rx_dv hex> <rx_data hex>"
  OUTDIR/expected_W<W>.json  the frames the reference model says should come
                             out, with their good/bad flags
"""
import argparse
import json
import os

from mac_model import make_stream, reference_rx


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("W", type=int)
    ap.add_argument("outdir")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--frames", type=int, default=300)
    a = ap.parse_args()
    nframes = min(a.frames, 80) if a.W == 1 else a.frames
    words, stream, notes = make_stream(a.W, seed=a.seed, nframes=nframes)
    want = reference_rx(stream)
    os.makedirs(a.outdir, exist_ok=True)
    stim = os.path.join(a.outdir, f"stim_W{a.W}.txt")
    with open(stim, "w") as f:
        for dv, d in words:
            f.write(f"{dv:0{(a.W + 3) // 4}x} {d:0{2 * a.W}x}\n")
    exp = os.path.join(a.outdir, f"expected_W{a.W}.json")
    with open(exp, "w") as f:
        json.dump([dict(data=x["data"].hex(), crc_err=x["crc_err"], runt=x["runt"],
                        long=x["long"], bad=x["bad"]) for x in want], f)
    print(f"W={a.W}: {len(words)} words, {len(want)} expected frames "
          f"({sum(x['bad'] for x in want)} bad) -> {stim}")


if __name__ == "__main__":
    main()
