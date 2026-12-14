#!/usr/bin/env python3
"""Merge PerfBench JSONL outputs, summarise per map, and compare two configs (A/B).

usage:
  summarize.py <run.jsonl> [-o <prefix>]                  # single config summary
  summarize.py <baseline.jsonl> <perf.jsonl> [-o <prefix>] # paired A/B comparison

Multiple files can be given for one config by separating groups with '--' or giving
comma-separated lists; any jsonl for the same config is merged (rows are keyed by sid,
the last ok row wins).

outputs (when -o <prefix> is given):
  <prefix>.md   markdown report
  <prefix>.csv  per-map table
The markdown report + an "OVERALL:" conclusion line are also printed to stdout.
"""
import argparse
import csv
import json
import math
import os
import statistics
import sys

# Primary metrics are thread CPU time (clock_gettime(CLOCK_THREAD_CPUTIME_ID)): stable against
# preemption by other processes. Wall-clock (wall) metrics and frame interval are kept as secondary.
METRICS = [
    # key in stats, column label, unit
    ("updateCpuMedian", "updateCPU", "ms"),
    ("levelUpdateCpuMedian", "levelUpdCPU", "ms"),
    ("renderCpuMedian", "renderCPU", "ms"),
    ("levelRenderCpuMedian", "levelRendCPU", "ms"),
    ("totalCpuMedian", "totalCPU", "ms"),
    ("updateCpuMean", "updateCPUm", "ms"),
    ("levelUpdateCpuMean", "levelUpdCPUm", "ms"),
    ("renderCpuMean", "renderCPUm", "ms"),
    ("totalCpuMean", "totalCPUm", "ms"),
    ("fps", "fps", "1/s"),
    ("cpuMsPerSec", "CPUms/s", "ms/s"),
    ("updateMedian", "update", "ms"),
    ("levelUpdateMedian", "levelUpd", "ms"),
    ("renderMedian", "render", "ms"),
    ("levelRenderMedian", "levelRend", "ms"),
    ("totalMedian", "total", "ms"),
    ("frameMedian", "frame", "ms"),
    ("allocBytesPerFrame", "allocB", "B/f"),
]
# metrics that only exist with CPU-time instrumentation; excluded from the "primary" table when absent
CPU_KEYS = ["updateCpuMedian", "levelUpdateCpuMedian", "renderCpuMedian", "levelRenderCpuMedian", "totalCpuMedian"]
MAP_FIELDS = ["entities", "components", "heapMB", "loadMs", "gc0", "gc1", "gc2", "frames"]


def percentile(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    i = int(math.ceil(p * len(s))) - 1
    return s[max(0, min(i, len(s) - 1))]


def median(vals):
    return statistics.median(vals) if vals else 0.0


def load_run(paths):
    """Load one config (one or more jsonl files). Returns dict with meta, maps, done, files."""
    meta = None
    done = None
    maps = {}
    failures = []
    for path in paths:
        if not os.path.exists(path):
            continue
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except Exception:
                    continue
                t = rec.get("type")
                if t == "meta":
                    if meta is None:
                        meta = rec
                elif t == "map":
                    sid = rec.get("sid") or "?"
                    prev = maps.get(sid)
                    # later run wins if ok, or if previous was not ok
                    if prev is None or rec.get("status") == "ok" or prev.get("status") != "ok":
                        maps[sid] = rec
                elif t in ("timeout", "crashed"):
                    failures.append(rec)
                elif t == "done":
                    done = rec
    return {"meta": meta or {}, "maps": maps, "done": done, "runFailures": failures, "files": paths}


def row_metrics(row):
    """Return dict metric->value for one map row."""
    st = row.get("stats") or {}
    out = {}
    for key, label, _unit in METRICS:
        if key in st:
            out[key] = float(st[key])
        elif key == "allocBytesPerFrame":
            out[key] = float(row.get("allocBytesPerFrame", 0.0))
        else:
            out[key] = 0.0
    out["allocBytesPerFrame"] = float(row.get("allocBytesPerFrame", st.get("allocBytesPerFrameFromStats", 0.0)))
    for f in MAP_FIELDS:
        out[f] = float(row.get(f, 0.0) or 0.0)
    out["hasCpu"] = 1.0 if "updateCpuMedian" in st else 0.0
    # time-normalised metrics (needed when comparing configurations that change the frame rate,
    # e.g. MotionSmoothing at 120 Hz where updates run every 2nd tick):
    #   fps          = 1000 / mean(frameMs)
    #   cpuMsPerSec  = (sum(updateCpuMs) + sum(renderCpuMs)) / (sum(frameMs) / 1000)
    fr = row.get("frameMs")
    if isinstance(fr, list) and fr and all(isinstance(x, (int, float)) for x in fr):
        total_frame = sum(fr)
    else:
        total_frame = out["frameMedian"] * out["frames"] if out.get("frames") else 0.0
    out["fps"] = (1000.0 * out["frames"] / total_frame) if total_frame > 0 and out.get("frames") else (
        1000.0 / out["frameMedian"] if out["frameMedian"] > 0 else 0.0)
    uc = row.get("updateCpuMs")
    rc = row.get("renderCpuMs")
    if isinstance(uc, list) and isinstance(rc, list) and uc and rc and total_frame > 0:
        out["cpuMsPerSec"] = (sum(uc) + sum(rc)) / (total_frame / 1000.0)
    elif out["frameMedian"] > 0:
        out["cpuMsPerSec"] = (out["updateCpuMean"] + out["renderCpuMean"]) / (out["frameMedian"] / 1000.0)
    else:
        out["cpuMsPerSec"] = 0.0
    return out


def has_cpu(rows):
    return any(r.get("base") and r["base"].get("hasCpu") for r in rows) or any(
        r.get("perf") and r["perf"].get("hasCpu") for r in rows)


def fmt(x, nd=3):
    if x is None:
        return ""
    if isinstance(x, float):
        if abs(x) >= 1000:
            return f"{x:,.0f}"
        if abs(x) >= 100:
            return f"{x:.1f}"
        return f"{x:.{nd}f}"
    return str(x)


def fmt_signed(x, nd=3):
    if x is None:
        return ""
    return ("+" if x > 0 else "") + fmt(x, nd)


def fmt_pct(p):
    if p is None:
        return ""
    return ("+" if p > 0 else "") + f"{p:.1f}%"


def collect_failures(run, label):
    """Map rows whose status is not ok, plus crash/timeout records."""
    out = []
    for sid, r in sorted(run["maps"].items()):
        st = r.get("status", "?")
        if st != "ok":
            out.append({"config": label, "sid": sid, "status": st, "error": r.get("error", ""), "frames": r.get("frames", 0)})
    for f in run["runFailures"]:
        out.append({"config": label, "sid": "(process)", "status": f.get("type", "?"), "error": json.dumps(f, ensure_ascii=False), "frames": ""})
    return out


def write_csv(path, rows):
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["sid", "name", "status"] + [v for _, v, _ in METRICS] +
                   [f"base_{v}" for _, v, _ in METRICS] + [f"perf_{v}" for _, v, _ in METRICS] +
                   [f"delta_{v}" for _, v, _ in METRICS] + [f"pct_{v}" for _, v, _ in METRICS] +
                   ["entities", "components", "base_heapMB", "perf_heapMB", "base_gc0", "perf_gc0", "base_gc2", "perf_gc2", "modstats"])
        for r in rows:
            line = [r["sid"], r.get("name", ""), r.get("status", "")]
            line += [f"{r['perf'][k]:.4f}" if r.get("perf") else "" for k, _, _ in METRICS]
            if r.get("base"):
                line += [f"{r['base'][k]:.4f}" for k, _, _ in METRICS]
                line += [f"{r['perf'][k]:.4f}" for k, _, _ in METRICS]
                line += [f"{r['delta'][k]:.4f}" for k, _, _ in METRICS]
                line += [f"{r['pct'][k]:.2f}" if r["pct"].get(k) is not None else "" for k, _, _ in METRICS]
            else:
                line += [""] * (3 * len(METRICS))
            line += [int(r["perf"].get("entities", 0)), int(r["perf"].get("components", 0))]
            if r.get("base"):
                line += [f"{r['base'].get('heapMB', 0):.1f}", f"{r['perf'].get('heapMB', 0):.1f}",
                         int(r["base"].get("gc0", 0)), int(r["perf"].get("gc0", 0)),
                         int(r["base"].get("gc2", 0)), int(r["perf"].get("gc2", 0))]
            else:
                line += [""] * 6
            line += [r.get("modstatsText", "")]
            w.writerow(line)


def modstats_text(row):
    ms = row.get("modStats")
    if not ms:
        return ""
    if isinstance(ms, dict):
        return " ".join(f"{k}={v}" for k, v in ms.items())
    return str(ms)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+", help="jsonl files; for A/B: baseline.jsonl perf.jsonl (use --list-style comma lists if needed)")
    ap.add_argument("-o", "--out-prefix", default=None)
    ap.add_argument("--top", type=int, default=15)
    ap.add_argument("--label-a", default="baseline")
    ap.add_argument("--label-b", default="perf")
    ap.add_argument("--include-nonformal", action="store_true", help="count gym/lobby maps (SID contains /0-Gyms/ or /0-Lobbies/) in the overall numbers")
    ap.add_argument("--nonformal-pattern", default="/0-Gyms/,/0-Lobbies/")
    args = ap.parse_args()

    files = args.files
    if len(files) == 2 and "," in files[0] and "," in files[1]:
        files = [files[0].split(","), files[1].split(",")]
    elif len(files) == 1 and "," in files[0]:
        files = [files[0].split(",")]
    elif len(files) == 2:
        files = [[files[0]], [files[1]]]
    else:
        files = [files]

    nonformal_pats = [x for x in args.nonformal_pattern.split(",") if x]
    def is_formal(sid):
        return not any(pat in sid for pat in nonformal_pats)

    md = []
    A = load_run(files[0])
    B = load_run(files[1]) if len(files) > 1 else None
    labelA = args.label_a
    labelB = args.label_b

    def header(run, label):
        m = run["meta"]
        mods = m.get("modules")
        modnames = []
        if isinstance(mods, list):
            modnames = [x.get("name", "?") if isinstance(x, dict) else str(x) for x in mods]
        return (f"- **{label}**: files={','.join(os.path.basename(f) for f in run['files'])} "
                f"tag={m.get('tag', '?')} frames={m.get('frames', '?')} warmup={m.get('warmup', '?')} "
                f"fixedTimeStep={m.get('fixedTimeStep', '?')} vsync={m.get('vsync', '?')} "
                f"throttle={m.get('throttle')} gcHeapHardLimit={m.get('gcHeapHardLimit')} memLimitMb={m.get('memLimitMb')} "
                f"cpuClock={m.get('cpuClock', '?')} modules={len(modnames)}"
                + (f" modenv=[{m.get('modenv')}]" if m.get('modenv') else ""))

    rows = []
    if B is None:
        # single config
        md.append(f"# PerfBench summary — {labelA}\n")
        md.append(header(A, labelA))
        md.append("")
        ok_rows = []
        n_nonformal = 0
        for sid, r in sorted(A["maps"].items()):
            mt = row_metrics(r)
            rows.append({"sid": sid, "name": r.get("name", ""), "status": r.get("status", "?"), "base": None, "perf": mt,
                         "delta": {}, "pct": {}, "modstatsText": modstats_text(r), "modStats": r.get("modStats")})
            if not (is_formal(sid) or args.include_nonformal):
                n_nonformal += 1
                continue
            if r.get("status") == "ok":
                ok_rows.append(mt)
        fails = collect_failures(A, labelA)
        summary_line = f"{len(ok_rows)} 张正式图成功" + (f"（另有 {n_nonformal} 张 gym/lobby 未计入）" if n_nonformal else "") + f"，{len(fails)} 失败；"
        cpu_single = any(r.get("hasCpu") for r in ok_rows)
        if cpu_single:
            summary_line += "中位 updateCPU {} ms / renderCPU {} ms / totalCPU {} ms (mean {} ms) / CPUms/s {} / fps {} / (wall update {} ms / render {} ms / frame {} ms) / alloc {} B/f".format(
                fmt(median([r["updateCpuMedian"] for r in ok_rows])),
                fmt(median([r["renderCpuMedian"] for r in ok_rows])),
                fmt(median([r["totalCpuMedian"] for r in ok_rows])),
                fmt(median([r["totalCpuMean"] for r in ok_rows])),
                fmt(median([r["cpuMsPerSec"] for r in ok_rows]), 0),
                fmt(median([r["fps"] for r in ok_rows]), 1),
                fmt(median([r["updateMedian"] for r in ok_rows])),
                fmt(median([r["renderMedian"] for r in ok_rows])),
                fmt(median([r["frameMedian"] for r in ok_rows])),
                fmt(median([r["allocBytesPerFrame"] for r in ok_rows]), 0))
        else:
            summary_line += "中位 update {} ms / render {} ms / frame {} ms / alloc {} B/f".format(
                fmt(median([r["updateMedian"] for r in ok_rows])),
                fmt(median([r["renderMedian"] for r in ok_rows])),
                fmt(median([r["frameMedian"] for r in ok_rows])),
                fmt(median([r["allocBytesPerFrame"] for r in ok_rows]), 0))
        md.append("## Overall\n")
        md.append("**OVERALL:** " + summary_line + "\n")
        md.append("| map | status | frames | entities | components | updCPU ms | lvUpdCPU ms | renCPU ms | lvRenCPU ms | totalCPU ms | totalCPUm ms | CPUms/s | fps | update ms | render ms | frame ms | alloc B/f | gc0/gc1/gc2 | heap MB | load ms |")
        md.append("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
        for r in rows:
            p = r["perf"]
            row = A["maps"][r["sid"]]
            st = r["status"]
            md.append("| `{}` | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {}/{}/{} | {} | {} |".format(
                r["sid"], st, int(p["frames"]), int(p["entities"]), int(p["components"]),
                fmt(p["updateCpuMedian"]), fmt(p["levelUpdateCpuMedian"]), fmt(p["renderCpuMedian"]), fmt(p["levelRenderCpuMedian"]),
                fmt(p["totalCpuMedian"]), fmt(p["totalCpuMean"]), fmt(p["cpuMsPerSec"], 0), fmt(p["fps"], 1),
                fmt(p["updateMedian"]), fmt(p["renderMedian"]), fmt(p["frameMedian"]), fmt(p["allocBytesPerFrame"], 0),
                int(p["gc0"]), int(p["gc1"]), int(p["gc2"]), fmt(p["heapMB"], 1), fmt(p["loadMs"], 0)))
        if fails:
            md.append("\n## Failures\n")
            md.append("| config | sid | status | error |")
            md.append("|---|---|---|---|")
            for f in fails:
                md.append(f"| {f['config']} | `{f['sid']}` | {f['status']} | {str(f['error'])[:160]} |")
        md.append("")
        text = "\n".join(md)
        out_metrics = {}
    else:
        paired = []
        allpaired = []
        failsA = collect_failures(A, labelA)
        failsB = collect_failures(B, labelB)
        sids = sorted(set(A["maps"].keys()) | set(B["maps"].keys()))
        for sid in sids:
            ra = A["maps"].get(sid)
            rb = B["maps"].get(sid)
            row = {"sid": sid, "name": (rb or ra).get("name", ""), "status": "", "base": None, "perf": None, "delta": {}, "pct": {},
                   "modstatsText": modstats_text(rb or ra or {})}
            if ra and rb and ra.get("status") == "ok" and rb.get("status") == "ok":
                ma = row_metrics(ra)
                mb = row_metrics(rb)
                delta = {k: mb[k] - ma[k] for k, _, _ in METRICS}
                pct = {}
                for k, _, _ in METRICS:
                    pct[k] = (delta[k] / ma[k] * 100.0) if ma[k] > 0 else None
                row.update({"base": ma, "perf": mb, "delta": delta, "pct": pct, "status": "ok",
                            "entities": mb["entities"], "components": mb["components"]})
                allpaired.append(row)
                if is_formal(sid) or args.include_nonformal:
                    paired.append(row)
            else:
                sts = []
                if ra:
                    sts.append(f"{labelA}:{ra.get('status', '?')}")
                if rb:
                    sts.append(f"{labelB}:{rb.get('status', '?')}")
                row["status"] = " ".join(sts) or "missing"
                if ra:
                    row["base"] = row_metrics(ra)
                if rb:
                    row["perf"] = row_metrics(rb)
                # keep one-sided rows with perf if present so the csv is still useful
                if row["perf"] is None and row["base"] is not None:
                    row["perf"] = row["base"]
            rows.append(row)

        def med_pct(metric):
            vals = [r["pct"][metric] for r in paired if r["pct"].get(metric) is not None]
            return median(vals) if vals else None

        def sum_pct(metric):
            sa = sum(r["base"][metric] for r in paired)
            sb = sum(r["perf"][metric] for r in paired)
            return ((sb - sa) / sa * 100.0) if sa > 0 else None

        def med_val(side, metric):
            return median([r[side][metric] for r in paired]) if paired else 0.0

        md.append(f"# PerfBench A/B: {labelA} vs {labelB}\n")
        md.append(header(A, labelA))
        md.append(header(B, labelB))
        md.append("")
        md.append("## Overall\n")
        base_ok = sum(1 for r in A["maps"].values() if r.get("status") == "ok")
        perf_ok = sum(1 for r in B["maps"].values() if r.get("status") == "ok")
        n = len(paired)
        cpu = has_cpu(paired)
        metric_rows = []
        if cpu:
            metric_rows += [("updateCpuMean", "updateCPU mean", "ms"), ("renderCpuMean", "renderCPU mean", "ms"),
                            ("totalCpuMean", "updateCPU+renderCPU mean", "ms"),
                            ("updateCpuMedian", "updateCPU median", "ms"), ("levelUpdateCpuMedian", "Level.Update CPU median", "ms"),
                            ("renderCpuMedian", "renderCPU median", "ms"), ("levelRenderCpuMedian", "Level.Render CPU median", "ms"),
                            ("totalCpuMedian", "updateCPU+renderCPU median", "ms"),
                            ("cmpu", "CPU ms per wall second", "ms/s"), ("fps", "fps", "1/s")]
        metric_rows += [("updateMedian", "update wall", "ms"), ("levelUpdateMedian", "Level.Update wall", "ms"),
                        ("renderMedian", "render wall", "ms"), ("levelRenderMedian", "Level.Render wall", "ms"),
                        ("totalMedian", "update+render wall", "ms"), ("frameMedian", "frame interval", "ms"),
                        ("allocBytesPerFrame", "alloc/frame", "B")]
        metric_rows = [("cpuMsPerSec" if k == "cmpu" else k, lbl, unit) for k, lbl, unit in metric_rows]
        parts = []
        for key, lbl, unit in metric_rows:
            parts.append(f"{lbl} {fmt_pct(med_pct(key))}（中位；合计 {fmt_pct(sum_pct(key))}）")
        excluded = len(rows) - n
        conclusion = (f"{n} 张正式图配对成功（{labelA} {base_ok} 成功，{labelB} {perf_ok} 成功，其余 {excluded} 张失败/缺失/gym-lobby 未计入）；"
                      + "，".join(parts))
        md.append("**OVERALL:** " + conclusion + "\n")
        md.append("| 指标 | " + labelA + " 中位 | " + labelB + " 中位 | Δ 中位 | Δ% 中位 | Δ% 合计 |")
        md.append("|---|---|---|---|---|---|")
        for key, lbl, unit in metric_rows:
            a_med = med_val("base", key)
            b_med = med_val("perf", key)
            parts2 = [r["delta"][key] for r in paired]
            md.append(f"| {lbl} | {fmt(a_med)} | {fmt(b_med)} | {fmt_signed(median(parts2))} {unit} | {fmt_pct(med_pct(key))} | {fmt_pct(sum_pct(key))} |")
        # GC & heap
        if paired:
            md.append("| gc0 / 图 (中位) | {} | {} | {} | | |".format(
                fmt(median([r["base"]["gc0"] for r in paired]), 1), fmt(median([r["perf"]["gc0"] for r in paired]), 1),
                fmt_signed(median([r["perf"]["gc0"] - r["base"]["gc0"] for r in paired]), 1)))
            md.append("| gc2 / 图 (中位) | {} | {} | {} | | |".format(
                fmt(median([r["base"]["gc2"] for r in paired]), 1), fmt(median([r["perf"]["gc2"] for r in paired]), 1),
                fmt_signed(median([r["perf"]["gc2"] - r["base"]["gc2"] for r in paired]), 1)))
            md.append("| heap MB (中位) | {} | {} | {} | | |".format(
                fmt(median([r["base"]["heapMB"] for r in paired]), 1), fmt(median([r["perf"]["heapMB"] for r in paired]), 1),
                fmt_signed(median([r["perf"]["heapMB"] - r["base"]["heapMB"] for r in paired]), 1)))
        md.append("")

        # top gains / regressions by total pct, update pct
        top_keys = ([("cpuMsPerSec", "CPU ms per wall second"), ("totalCpuMean", "updateCPU+renderCPU mean"), ("totalCpuMedian", "updateCPU+renderCPU median")] if cpu else []) + \
                   [("totalMedian", "update+render"), ("updateMedian", "update"), ("renderMedian", "render")]
        for key, lbl in top_keys:
            valid = [r for r in paired if r["pct"].get(key) is not None]
            gains = sorted(valid, key=lambda r: r["pct"][key])[: args.top]
            md.append(f"### Top {args.top} 收益（按 {lbl} Δ%）\n")
            md.append(f"| map | {labelA} {lbl} ms | {labelB} {lbl} ms | Δ ms | Δ% | entities |")
            md.append("|---|---|---|---|---|---|")
            for r in gains:
                md.append(f"| `{r['sid']}` | {fmt(r['base'][key])} | {fmt(r['perf'][key])} | {fmt_signed(r['delta'][key])} | {fmt_pct(r['pct'][key])} | {int(r['perf'].get('entities', 0))} |")
            md.append("")
            regs = sorted(valid, key=lambda r: -r["pct"][key])[: 5]
            md.append(f"### Top 5 变慢（{lbl}）\n")
            md.append(f"| map | {labelA} ms | {labelB} ms | Δ ms | Δ% |")
            md.append("|---|---|---|---|---|")
            for r in regs:
                md.append(f"| `{r['sid']}` | {fmt(r['base'][key])} | {fmt(r['perf'][key])} | {fmt_signed(r['delta'][key])} | {fmt_pct(r['pct'][key])} |")
            md.append("")

        # per-map table (paired), sorted by total delta
        md.append("## Per-map（按 CPU ms/s Δ% 升序）\n")
        if cpu:
            md.append(f"| map | status | ent/comp | {labelA} updCPU | {labelB} updCPU | updCPU Δ% | {labelA} renCPU | {labelB} renCPU | renCPU Δ% | totalCPU Δ% | totalCPUm Δ% | CPUms/s | CPUms/s Δ% | fps {labelA}→{labelB} | wall total Δ% | frame Δ% | alloc/frame Δ% |")
            md.append("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
        else:
            md.append(f"| map | status | ent/comp | {labelA} upd | {labelB} upd | upd Δ% | {labelA} ren | {labelB} ren | ren Δ% | total Δ% | frame Δ% | alloc/frame Δ% |")
            md.append("|---|---|---|---|---|---|---|---|---|---|---|---|")
        def keyfn(r):
            k = "cpuMsPerSec" if cpu else "totalMedian"
            return r["pct"].get(k) if r["pct"].get(k) is not None else 1e9
        for r in sorted(rows, key=keyfn):
            if r["status"] == "ok":
                if cpu:
                    md.append("| `{}` | ok | {}/{} | {} | {} | {} | {} | {} | {} | {} | {} | {} ({}→{}) | {} | {}→{} | {} | {} | {} |".format(
                        r["sid"], int(r["perf"]["entities"]), int(r["perf"]["components"]),
                        fmt(r["base"]["updateCpuMedian"]), fmt(r["perf"]["updateCpuMedian"]), fmt_pct(r["pct"].get("updateCpuMedian")),
                        fmt(r["base"]["renderCpuMedian"]), fmt(r["perf"]["renderCpuMedian"]), fmt_pct(r["pct"].get("renderCpuMedian")),
                        fmt_pct(r["pct"].get("totalCpuMedian")), fmt_pct(r["pct"].get("totalCpuMean")),
                        fmt(r["perf"]["cpuMsPerSec"], 0), fmt(r["base"]["cpuMsPerSec"], 0), fmt(r["perf"]["cpuMsPerSec"], 0),
                        fmt_pct(r["pct"].get("cpuMsPerSec")), fmt(r["base"]["fps"], 1), fmt(r["perf"]["fps"], 1),
                        fmt_pct(r["pct"].get("totalMedian")),
                        fmt_pct(r["pct"].get("frameMedian")), fmt_pct(r["pct"].get("allocBytesPerFrame"))))
                else:
                    md.append("| `{}` | ok | {}/{} | {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
                        r["sid"], int(r["perf"]["entities"]), int(r["perf"]["components"]),
                        fmt(r["base"]["updateMedian"]), fmt(r["perf"]["updateMedian"]), fmt_pct(r["pct"].get("updateMedian")),
                        fmt(r["base"]["renderMedian"]), fmt(r["perf"]["renderMedian"]), fmt_pct(r["pct"].get("renderMedian")),
                        fmt_pct(r["pct"].get("totalMedian")), fmt_pct(r["pct"].get("frameMedian")),
                        fmt_pct(r["pct"].get("allocBytesPerFrame"))))
            else:
                md.append(f"| `{r['sid']}` | {r['status']} |" + (" |" * (15 if cpu else 10)) + "")
        md.append("")

        nonformal = [r for r in allpaired if r not in paired]
        if nonformal:
            md.append("## gym/lobby（不计入总体）\n")
            md.append("| map | entities/components | base updCPU ms / frame ms | perf updCPU ms / frame ms | totalCPU Δ% | total wall Δ% |")
            md.append("|---|---|---|---|---|---|")
            for r in nonformal:
                md.append("| `{}` | {}/{} | {} / {} | {} / {} | {} | {} |".format(
                    r["sid"], int(r["perf"]["entities"]), int(r["perf"]["components"]),
                    fmt(r["base"]["updateCpuMedian"]), fmt(r["base"]["frameMedian"]),
                    fmt(r["perf"]["updateCpuMedian"]), fmt(r["perf"]["frameMedian"]),
                    fmt_pct(r["pct"].get("totalCpuMedian")), fmt_pct(r["pct"].get("totalMedian"))))
            md.append("")

        # mod stats (e.g. MobilePerf culled/slept)
        stats_rows = [r for r in paired if r.get("modstatsText")]
        if stats_rows:
            keys = sorted({k for r in stats_rows for k in (r.get("modStats") or {}).keys() if isinstance(r.get("modStats"), dict)})
            if keys:
                md.append("## modStats（perf 侧，中位/合计）\n")
                md.append("| key | 中位 | 合计 |")
                md.append("|---|---|---|")
                for k in keys:
                    vals = []
                    for r in stats_rows:
                        v = r.get("modStats", {}).get(k)
                        if isinstance(v, (int, float)) and not isinstance(v, bool):
                            vals.append(float(v))
                    if vals:
                        md.append(f"| {k} | {fmt(median(vals), 1)} | {fmt(sum(vals), 1)} |")
                md.append("")

        all_fails = failsA + failsB
        if all_fails:
            md.append("## Failures\n")
            md.append("| config | sid | status | error |")
            md.append("|---|---|---|---|")
            for f in all_fails:
                md.append(f"| {f['config']} | `{f['sid']}` | {f['status']} | {str(f['error'])[:160]} |")
            md.append("")

        out_metrics = {"paired": n}
        text = "\n".join(md)

    if args.out_prefix:
        os.makedirs(os.path.dirname(os.path.abspath(args.out_prefix)), exist_ok=True)
        with open(args.out_prefix + ".md", "w", encoding="utf-8") as f:
            f.write(text + "\n")
        write_csv(args.out_prefix + ".csv", rows)
        print(f"wrote {args.out_prefix}.md and {args.out_prefix}.csv")
    print(text)
    print()
    print("OVERALL: " + (conclusion if B is not None else summary_line))


if __name__ == "__main__":
    main()
