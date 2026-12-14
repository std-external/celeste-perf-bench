#!/usr/bin/env python3
"""Reproducibility check: same config run twice (or two configs that should be identical) ->
per-map ratio distribution for each metric (B/A), so you can see the noise floor.

usage: noisecheck.py <runA.jsonl> <runB.jsonl> [--label A B]

Prints per metric: p5 / p25 / p50 / p75 / p95 of the per-map ratio, median absolute % deviation,
and the count of maps where |Δ%| > 5% / > 10%. CPU-time metrics should be far tighter than wall.
"""
import argparse
import json


def load(path):
    m = {}
    for line in open(path, encoding="utf-8", errors="replace"):
        try:
            r = json.loads(line)
        except Exception:
            continue
        if r.get("type") == "map" and r.get("status") == "ok":
            m[r["sid"]] = r
    return m


def pct(vals, p):
    s = sorted(vals)
    if not s:
        return 0.0
    i = (len(s) - 1) * p
    lo, hi = int(i), min(int(i) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (i - lo)


def nonformal(sid):
    return "/0-Gyms/" in sid or "/0-Lobbies/" in sid


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("a")
    ap.add_argument("b")
    ap.add_argument("--label-a", default="A")
    ap.add_argument("--label-b", default="B")
    args = ap.parse_args()
    a = load(args.a)
    b = load(args.b)
    sids = sorted(set(a) & set(b))
    sids = [s for s in sids if not nonformal(s)]
    metrics = [
        ("updateCpuMedian", "updateCPU"), ("levelUpdateCpuMedian", "levelUpdCPU"),
        ("renderCpuMedian", "renderCPU"), ("levelRenderCpuMedian", "levelRendCPU"),
        ("totalCpuMedian", "totalCPU"),
        ("updateMedian", "update wall"), ("renderMedian", "render wall"),
        ("totalMedian", "total wall"), ("frameMedian", "frameInterval"),
    ]
    print(f"noisecheck: {len(sids)} formal maps paired ({args.label_a} vs {args.label_b}), ratio = B/A")
    print(f"{'metric':16s} {'p5':>6s} {'p25':>6s} {'p50':>6s} {'p75':>6s} {'p95':>6s} {'med|Δ%|':>8s} {'>5%':>5s} {'>10%':>5s}")
    out = {}
    for key, lbl in metrics:
        vals = []
        pcts = []
        for s in sids:
            va = (a[s].get("stats") or {}).get(key, 0)
            vb = (b[s].get("stats") or {}).get(key, 0)
            if va and va > 0 and vb is not None:
                vals.append(vb / va)
                pcts.append(abs(vb / va - 1) * 100)
        if not vals:
            continue
        n5 = sum(1 for x in pcts if x > 5)
        n10 = sum(1 for x in pcts if x > 10)
        print(f"{lbl:16s} {pct(vals,.05):6.3f} {pct(vals,.25):6.3f} {pct(vals,.50):6.3f} {pct(vals,.75):6.3f} {pct(vals,.95):6.3f} {pct(pcts,.50):7.2f}% {n5:5d} {n10:5d}")
        out[lbl] = {"p5": pct(vals, .05), "p50": pct(vals, .5), "p95": pct(vals, .95), "mad": pct(pcts, .5)}
    if "updateCPU" in out and "update wall" in out:
        print()
        print(f"noise floor: updateCPU p50={out['updateCPU']['p50']:.3f} (med|Δ%| {out['updateCPU']['mad']:.2f}%) vs "
              f"update wall p50={out['update wall']['p50']:.3f} (med|Δ%| {out['update wall']['mad']:.2f}%)")
    return out


if __name__ == "__main__":
    main()
