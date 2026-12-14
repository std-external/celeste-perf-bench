#!/bin/bash
# Measure how much `taskpolicy -b` (background QoS) slows the game down, using the same
# benchmark driver and one map: runs run_bench.sh twice (unthrottled vs throttled) and prints
# the frame-time ratio.
#
# usage: scripts/throttle_check.sh <map-selector> [out-dir] [extra KEY=VALUE ...]
#   e.g. scripts/throttle_check.sh 5-Grandmaster/xplosives /var/cache/orange-tmp/task285/bench-sj/throttle
#
# outputs: <out-dir>/unthrottled.jsonl, <out-dir>/throttled.jsonl and a ratio table on stdout
set -u
if [ $# -lt 1 ]; then
  echo "usage: $0 <map-selector> [out-dir] [KEY=VALUE ...]" >&2
  exit 2
fi
MAP="$1"; shift
OUTDIR=${1:-/Users/microblock/orange/work285/bench-out/throttle}; shift || true
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$OUTDIR"
rm -f "$OUTDIR/unthrottled.jsonl" "$OUTDIR/throttled.jsonl"

TIMEOUT=${TIMEOUT:-300} "$SCRIPTS_DIR/run_bench.sh" unthrottled "$OUTDIR/unthrottled.jsonl" "PERFBENCH_MAPS=$MAP" "PERFBENCH_TAG=unthrottled" "$@" PERFBENCH_THROTTLE= 
TIMEOUT=${TIMEOUT:-300} THROTTLE=1 "$SCRIPTS_DIR/run_bench.sh" throttled "$OUTDIR/throttled.jsonl" "PERFBENCH_MAPS=$MAP" "PERFBENCH_TAG=throttled" "$@"

python3 - "$OUTDIR/unthrottled.jsonl" "$OUTDIR/throttled.jsonl" <<'PY'
import json, sys
def load(p):
    out = {}
    for line in open(p, encoding="utf-8", errors="replace"):
        try: r = json.loads(line)
        except Exception: continue
        if r.get("type") == "map":
            out[r.get("sid")] = r
    return out
a = load(sys.argv[1]); b = load(sys.argv[2])
print(f"{'map':60s} {'metric':16s} {'unthrottled':>12s} {'throttled':>12s} {'ratio':>7s}")
for sid in sorted(set(a) | set(b)):
    ra, rb = a.get(sid), b.get(sid)
    if not ra or not rb or ra.get("status") != "ok" or rb.get("status") != "ok":
        print(f"{sid:60s} SKIPPED status={ra and ra.get('status')}/{rb and rb.get('status')}")
        continue
    for k in ("updateMedian", "levelUpdateMedian", "renderMedian", "levelRenderMedian", "totalMedian", "frameMedian"):
        va = ra.get("stats", {}).get(k, 0); vb = rb.get("stats", {}).get(k, 0)
        ratio = vb / va if va else 0
        print(f"{sid:60s} {k:16s} {va:12.3f} {vb:12.3f} {ratio:7.2f}x")
    fa = ra.get("allocBytesPerFrame", 0); fb = rb.get("allocBytesPerFrame", 0)
    print(f"{sid:60s} {'allocBytesPerFrame':16s} {fa:12.1f} {fb:12.1f} {(fb/fa if fa else 0):7.2f}x")
PY
