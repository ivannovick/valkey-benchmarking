#!/usr/bin/env python3
"""Median-of-reps summary of results.csv -> results.md + summary.json.

    summarize.py results/results.csv
"""
import csv
import json
import os
import statistics
import sys
from collections import defaultdict

METRICS = ["bytes", "save_sec", "cpu_sec", "load_cold_sec", "load_warm_sec"]


def num(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def med(vals):
    vals = [v for v in vals if v is not None]
    return statistics.median(vals) if vals else None


def fmt(v, kind):
    if v is None:
        return "n/a"
    if kind == "bytes":
        return "%.1f MB" % (v / 1e6)
    if kind == "pct":
        return "%+.0f%%" % v
    return "%.2f" % v


def main(path):
    rows = list(csv.DictReader(open(path)))
    cells = defaultdict(list)
    skipped = []
    order = []
    for r in rows:
        key = (r["dataset"], r["version"], r["mode"])
        if key not in order:
            order.append(key)
        if r["status"] != "ok":
            skipped.append((key, r["status"]))
            continue
        cells[key].append(r)

    summary = {}
    for key, rs in cells.items():
        s = {m: med([num(r[m]) for r in rs]) for m in METRICS}
        s["reps"] = len(rs)
        s["keys"] = int(rs[0]["keys"])
        s["used_memory"] = int(rs[0]["used_memory"])
        summary[key] = s

    lines = []
    warnings = []
    for ds in dict.fromkeys(k[0] for k in order):
        lines.append("\n### %s\n" % ds)
        lines.append("| Version / mode | RDB size | vs 9.2 `no` | Save s | CPU s | Load cold s | Load warm s |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|")
        base = next((summary[k]["bytes"] for k in summary if k[0] == ds and k[2] == "no" and k[1].startswith("9.2") and "forkless" not in k[1]), None)
        for key in order:
            if key[0] != ds:
                continue
            if key not in summary:
                st = next(s for k, s in skipped if k == key)
                lines.append("| %s `%s` | **%s** | | | | | |" % (key[1], key[2], st))
                continue
            s = summary[key]
            pct = (s["bytes"] / base - 1) * 100 if base else None
            lines.append("| %s `%s` | %s | %s | %s | %s | %s | %s |" % (
                key[1], key[2], fmt(s["bytes"], "bytes"), fmt(pct, "pct"),
                fmt(s["save_sec"], "s"), fmt(s["cpu_sec"], "s"),
                fmt(s["load_cold_sec"], "s"), fmt(s["load_warm_sec"], "s")))
        # Control: same mode across versions must give (nearly) the same size.
        for mode in ("no", "yes"):
            a = [v for k, v in summary.items() if k[0] == ds and k[2] == mode and k[1].startswith("9.1")]
            b = [v for k, v in summary.items() if k[0] == ds and k[2] == mode and k[1].startswith("9.2") and "forkless" not in k[1]]
            if a and b:
                d = abs(a[0]["bytes"] / b[0]["bytes"] - 1) * 100
                msg = "control %s `%s`: 9.1 vs 9.2 size differ by %.2f%%" % (ds, mode, d)
                (warnings if d > 0.5 else lines).append(("WARNING " if d > 0.5 else "") + msg)
        lines.append("")
        lines.append("keys: %d, used_memory: %.1f MB" % (
            next(v["keys"] for k, v in summary.items() if k[0] == ds),
            next(v["used_memory"] for k, v in summary.items() if k[0] == ds) / 1e6))

    out_dir = os.path.dirname(os.path.abspath(path))
    md = "\n".join(lines + [""] + warnings) + "\n"
    open(os.path.join(out_dir, "results.md"), "w").write(md)
    json.dump([dict(dataset=k[0], version=k[1], mode=k[2], **v) for k, v in summary.items()],
              open(os.path.join(out_dir, "summary.json"), "w"), indent=1)
    print(md)
    return 1 if warnings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "results/results.csv"))
