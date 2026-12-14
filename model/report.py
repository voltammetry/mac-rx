#!/usr/bin/env python3
"""
report.py
turns build/synth/results.csv into tables and plots for the report

  python3 model/report.py build/synth/results.csv

writes next to the csv:
  results.md            markdown tables (receiver versions and crc sweep)
  results_table.tex     the receiver table as an ieee style latex table
  crc_fmax.png          max clock vs bytes per cycle for the crc loop
  crc_throughput.png    throughput vs bytes per cycle for the crc loop
latency (cycles) comes from the python model, which matches the rtl cycle
for cycle
"""
import csv
import os
import sys

from run_model_tests import latency


def load(path):
    with open(path) as f:
        rows = list(csv.DictReader(f))
    for r in rows:
        for k in ("W", "DPIPE", "NPARTS", "luts", "ffs", "logic_levels"):
            r[k] = int(float(r[k]))
        for k in ("period_ns", "wns_ns", "fmax_mhz", "path_delay_ns"):
            r[k] = float(r[k])
        r["gbps"] = r["fmax_mhz"] * 8 * r["W"] / 1000.0
    return rows


def short_pin(p):
    """turns 'dut/crc_q_reg[5]/D' into 'crc_q', just the register name"""
    p = p.strip('"').split("/")
    names = [x for x in p if x not in ("C", "D", "Q", "CE", "R", "S")]
    reg = names[-1] if names else "?"
    return reg.split("_reg")[0] if "_reg" in reg else reg


SPLIT = {0: "unsplit", 1: "split", 2: "split, 2-cycle data half"}


def main():
    path = sys.argv[1]
    outdir = os.path.dirname(os.path.abspath(path))
    rows = load(path)
    rx = [r for r in rows if r["kind"] == "rx"]
    crc = [r for r in rows if r["kind"] == "crc"]

    md = ["# Results", "", f"Part: {rows[0]['part']}, requested period {rows[0]['period_ns']} ns", ""]
    if rx:
        md += ["## Receiver versions", "",
               "| Version | Bytes/cycle | CRC | Fmax (MHz) | Throughput (Gb/s) | Latency (cycles) "
               "| Latency (ns) | LUTs | FFs | Logic levels | Slowest path |",
               "|---|---|---|---|---|---|---|---|---|---|---|"]
        for r in rx:
            lat = latency(r["W"], r["DPIPE"])
            r["lat"] = lat
            md.append(f"| {r['name']} | {r['W']} | {SPLIT[r['DPIPE']]} | {r['fmax_mhz']:.0f} "
                      f"| {r['gbps']:.2f} | {lat} | {lat * 1000 / r['fmax_mhz']:.1f} | {r['luts']} "
                      f"| {r['ffs']} | {r['logic_levels']} "
                      f"| {short_pin(r['start'])} to {short_pin(r['end'])} |")
        md.append("")
    if crc:
        md += ["## CRC loop only (crc_loop_bench)", "",
               "| Bytes/cycle | CRC | Fmax (MHz) | Throughput (Gb/s) | LUTs | FFs | Logic levels "
               "| Slowest path |", "|---|---|---|---|---|---|---|---|"]
        for r in sorted(crc, key=lambda r: (r["W"], r["DPIPE"])):
            md.append(f"| {r['W']} | {SPLIT[r['DPIPE']]} | {r['fmax_mhz']:.0f} | {r['gbps']:.1f} "
                      f"| {r['luts']} | {r['ffs']} | {r['logic_levels']} "
                      f"| {short_pin(r['start'])} to {short_pin(r['end'])} |")
        md.append("")
    with open(os.path.join(outdir, "results.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(md))
    print("\n".join(md))

    if rx:
        tex = [r"\begin{table}[htbp]", r"\caption{Measured Results}", r"\begin{center}",
               r"\begin{tabular}{@{}lrrrrrr@{}}", r"\toprule",
               r"\textbf{Ver.} & \textbf{B/cyc} & \textbf{Fmax} & \textbf{Gb/s} & "
               r"\textbf{Lat.} & \textbf{LUTs} & \textbf{FFs} \\",
               r" & & \textbf{(MHz)} & & \textbf{(cyc)} & & \\", r"\midrule"]
        for r in rx:
            tex.append(f"{r['name']} & {r['W']} & {r['fmax_mhz']:.0f} & {r['gbps']:.2f} & "
                       f"{r['lat']} & {r['luts']} & {r['ffs']} \\\\")
        tex += [r"\bottomrule", r"\end{tabular}", r"\label{tab:results}", r"\end{center}",
                r"\end{table}"]
        with open(os.path.join(outdir, "results_table.tex"), "w", encoding="utf-8") as f:
            f.write("\n".join(tex) + "\n")

    if crc:
        try:
            import matplotlib
            matplotlib.use("Agg")
            import matplotlib.pyplot as plt
        except ImportError:
            print("(matplotlib not installed -- skipping plots)")
            return
        colors = {0: "#c0392b", 1: "#2471a3", 2: "#229954"}
        for what, ylabel, fname in (("fmax_mhz", "Max clock (MHz)", "crc_fmax.png"),
                                    ("gbps", "Throughput (Gb/s)", "crc_throughput.png")):
            fig, ax = plt.subplots(figsize=(6, 4))
            for D in (0, 1, 2):
                pts = sorted((r["W"], r[what]) for r in crc if r["DPIPE"] == D)
                if pts:
                    ax.plot([p[0] for p in pts], [p[1] for p in pts], "o-",
                            color=colors[D], label=SPLIT[D])
            ax.set_xscale("log", base=2)
            ax.set_xticks([1, 2, 4, 8, 16, 32, 64])
            ax.set_xticklabels(["1", "2", "4", "8", "16", "32", "64"])
            ax.set_xlabel("Bytes per clock cycle")
            ax.set_ylabel(ylabel)
            if what == "gbps":
                ax.set_yscale("log")
                for g in (10, 100, 400):
                    ax.axhline(g, color="gray", lw=0.8, ls=":")
                    ax.text(1, g * 1.05, f"{g} Gb/s", color="gray", fontsize=8)
            ax.grid(alpha=0.3)
            ax.legend(frameon=False)
            ax.set_title("CRC-32 loop on " + rows[0]["part"])
            fig.tight_layout()
            fig.savefig(os.path.join(outdir, fname), dpi=200)
            plt.close(fig)
        print(f"\nwrote results.md, results_table.tex, crc_fmax.png, crc_throughput.png in {outdir}")


if __name__ == "__main__":
    main()
