#!/usr/bin/env python3
"""build_report.py - turn fio JSON results into a Markdown performance profile.

Usage: build_report.py <results_dir>   (files: <LABEL>.<test>.json, <LABEL>.env)
"""
import glob
import json
import os
import sys
from datetime import datetime

TEST_LABELS = {
    "seq_read_1M_qd1": "Sequential read (1M, QD1)",
    "seq_write_1M_qd1": "Sequential write (1M, QD1)",
    "rand_read_4k_qd1": "Random read (4K, QD1)",
    "rand_write_4k_qd1": "Random write (4K, QD1)",
    "rand_read_4k_qd32": "Random read (4K, QD32)",
    "rand_write_4k_qd32": "Random write (4K, QD32)",
}

def load_env(d, label):
    env = {}
    p = os.path.join(d, f"{label}.env")
    if os.path.exists(p):
        for line in open(p):
            k, _, v = line.strip().partition("=")
            if v:
                env[k] = v
    return env

def fmt(n, unit=""):
    if n is None:
        return "-"
    if n >= 1000:
        return f"{n:,.0f}{unit}"
    return f"{n:,.1f}{unit}"

def main(outdir):
    labels = sorted(os.path.basename(p).split(".", 1)[0]
                    for p in glob.glob(os.path.join(outdir, "*.env")))
    if not labels:
        sys.exit("no results found")

    # results[label][testkey] = dict(iops, bw, lat_avg, lat_p99)
    results = {}
    for label in labels:
        results[label] = {}
        for jf in glob.glob(os.path.join(outdir, f"{label}.*.json")):
            test = os.path.basename(jf)[len(label) + 1:-5]
            if test not in TEST_LABELS:
                continue
            with open(jf) as fh:
                data = json.load(fh)
            job = data["jobs"][0]
            side = job["write"] if "write" in test else job["read"]
            if not side.get("io_bytes"):
                continue
            clat = side.get("clat_ns") or side.get("lat_ns", {})
            pct = clat.get("percentile", {})
            results[label][test] = {
                "iops": side.get("iops"),
                "bw": side.get("bw_bytes"),
                "lat_avg": clat.get("mean"),
                "lat_p99": pct.get("99.000000"),
            }

    md = [f"# SSD Performance Profile",
          f"",
          f"Generated: {datetime.now():%Y-%m-%d %H:%M} | fio direct=1, incompressible data, "
          f"runtime per test as noted below.",
          f"",
          f"## Environment",
          f"",
          f"| Drive | Device | Mount | FS / options | Temp before → after |",
          f"|---|---|---|---|---|"]
    envs = {}
    for label in labels:
        e = load_env(outdir, label)
        envs[label] = e
        md.append(f"| {label} | `{e.get('dev','?')}` | `{e.get('dir','?')}` "
                  f"| {e.get('fstype','?')} ({e.get('mount_opts','?')}) "
                  f"| {e.get('temp_before','?')}°C → {e.get('temp_after','?')}°C |")

    md += ["", "## Results", "",
           "| Test | " + " | ".join(f"**{l}**<br>IOPS / MB/s / avg / p99" for l in labels) + " |",
           "|---|" + "---|" * len(labels)]
    for test, desc in TEST_LABELS.items():
        row = [desc]
        for label in labels:
            r = results[label].get(test)
            if r:
                row.append(f"{fmt(r['iops'])} / {fmt((r['bw'] or 0)/1048576)} / "
                           f"{fmt((r['lat_avg'] or 0)/1000, 'µs')} / {fmt((r['lat_p99'] or 0)/1000, 'µs')}")
            else:
                row.append("-")
        md.append("| " + " | ".join(row) + " |")

    # ---- workload implications (data-driven) ----
    md += ["", "## What this means for workloads", ""]
    if len(labels) == 2:
        a, b = labels
        def ratio(test, key):
            ra, rb = results[a].get(test), results[b].get(test)
            if ra and rb and rb.get(key):
                return ra[key] / rb[key]
            return None

        def faster(test, key, unit=""):
            """Return 'X is N.Nx faster than Y' string, or None."""
            r = ratio(test, key)
            if not r or r <= 0:
                return None
            if r >= 1:
                return f"`{a}` is {r:.1f}x faster than `{b}`{unit}"
            return f"`{b}` is {1/r:.1f}x faster than `{a}`{unit}"

        notes = []
        s = faster("seq_read_1M_qd1", "bw", " (sequential read)")
        sw = faster("seq_write_1M_qd1", "bw", " (sequential write)")
        if s or sw:
            notes.append(f"- **Large file copies / media / game & asset loading**: "
                         + "; ".join(x for x in (s, sw) if x) + ".")
        q1r = ratio("rand_read_4k_qd1", "lat_avg")
        q1w = ratio("rand_write_4k_qd1", "lat_avg")
        if q1r or q1w:
            parts = ([f"read {q1r:.1f}x"] if q1r else []) + \
                    ([f"write {q1w:.1f}x"] if q1w else [])
            snappier = b if (q1r or q1w) > 1 else a
            notes.append(f"- **Boot, app launch, desktop responsiveness** (4K QD1 latency): "
                         f"`{a}` latency is " + ", ".join(parts) + f" that of `{b}` "
                         f"(lower is better — `{snappier}` is the snappier drive). "
                         "QD1 latency is what you feel day to day; differences under ~2x "
                         "are barely perceptible in practice.")
        q32 = faster("rand_read_4k_qd32", "iops", " on random 4K reads")
        q32w = faster("rand_write_4k_qd32", "iops", " on random 4K writes")
        if q32 or q32w:
            notes.append(f"- **Databases, VMs, containers, parallel builds** (4K QD32 IOPS): "
                         + "; ".join(x for x in (q32, q32w) if x)
                         + " — deep-queue workloads amplify the gap between drives.")
        notes.append(f"- **Caveats**: `{a}` was measured through its real mount stack "
                     f"({envs[a].get('mount_opts','')}); `{b}` through "
                     f"({envs[b].get('mount_opts','')}). Short write runs stay inside the "
                     f"SLC cache — sustained heavy writes will settle lower on DRAM-less "
                     f"designs. Near-full drives also write slower.")
        for label in labels:
            try:
                t_after = int(envs[label].get("temp_after", "0"))
            except ValueError:
                continue
            if t_after >= 70:
                notes.append(f"- **Thermal warning**: `{label}` reached {t_after}°C during "
                             f"the run — its write results may be throttled, not "
                             f"representative of a cool drive.")
        md += notes

    report = os.path.join(outdir, "performance_profile.md")
    with open(report, "w") as fh:
        fh.write("\n".join(md) + "\n")

    print("\n".join(md))

if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] in ("-h", "--help"):
        print(__doc__.strip() or "usage: build_report.py <results_dir>")
        sys.exit(0 if len(sys.argv) == 2 else 2)
    main(sys.argv[1])
