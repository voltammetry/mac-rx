#!/usr/bin/env python3
"""
check_sim.py -- Compares the testbench's output file with the expected frames.

  python3 check_sim.py W OUT_FILE EXPECTED_JSON

Each line of OUT_FILE is one output word:
  first last keep(hex) data(hex) bad crc_err runt long
Exit code 0 = pass.
"""
import json
import sys

from mac_model import collect, compare


def load_outputs(path):
    outs = []
    with open(path) as f:
        for line in f:
            p = line.split()
            if len(p) != 8:
                continue
            outs.append(dict(valid=1, first=int(p[0]), last=int(p[1]),
                             keep=int(p[2], 16), data=int(p[3], 16),
                             bad=int(p[4]), crc_err=int(p[5]),
                             runt=int(p[6]), long=int(p[7])))
    return outs


def main():
    W, out_path, exp_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    got, errs = collect(load_outputs(out_path), W)
    with open(exp_path) as f:
        want = [dict(data=bytes.fromhex(x["data"]), crc_err=x["crc_err"],
                     runt=x["runt"], long=x["long"], bad=x["bad"]) for x in json.load(f)]
    errs += compare(got, want)
    if errs:
        print(f"CHECK FAIL ({len(errs)} problems)")
        for e in errs[:10]:
            print("   ", e)
        return 1
    print(f"CHECK PASS: {len(got)} frames match ({sum(g['bad'] for g in got)} flagged bad)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
