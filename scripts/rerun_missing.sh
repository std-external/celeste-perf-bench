#!/bin/bash
# Re-run maps that are missing or failed in an existing config output, and append the new rows
# to the same JSONL (summarize picks the last ok row per SID).
#
# usage: scripts/rerun_missing.sh <round> <name> [KEY=VALUE ...]
#   env: BENCH_RESULTS (default /Users/microblock/orange/workspace/task285/bench-results)
#        SHARDS (default min(5, missing count)), plus everything run_shards.sh accepts
#        (GAME_BASE, TIMEOUT, MAX_PARALLEL, ..., and the same presets/env the original run used
#         are NOT recomputed here: pass EXTRA_MODS/MOBILEPERF_* explicitly if the config needs them)
set -u
if [ $# -lt 2 ]; then
  echo "usage: $0 <round> <name> [KEY=VALUE ...]" >&2
  exit 2
fi
ROUND="$1"; NAME="$2"; shift 2
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BENCH_RESULTS=${BENCH_RESULTS:-/Users/microblock/orange/workspace/task285/bench-results}
OUT="$BENCH_RESULTS/$ROUND/$NAME.jsonl"
[ -f "$OUT" ] || { echo "rerun_missing: $OUT not found" >&2; exit 1; }

# inherit the environment of the original run (EXTRA_MODS / THROTTLE / MEM_LIMIT_MB / MOBILEPERF_*)
# from <out>.env.txt so the rerun measures the same configuration
ENVFILE="${OUT%.jsonl}.env.txt"
if [ -f "$ENVFILE" ] && [ "${RERUN_IGNORE_ENVFILE:-0}" != "1" ]; then
  for kv in $(cat "$ENVFILE"); do
    case "$kv" in
      EXTRA_MODS=*|THROTTLE=*|MEM_LIMIT_MB=*|MOBILEPERF_*) export "$kv" ;;
    esac
  done
  echo "rerun_missing: inherited env: $(cat "$ENVFILE")" >&2
fi

MISSING=$(python3 - "$OUT" <<'PY'
import json, sys
meta_maps = []
ok = set()
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        r = json.loads(line)
    except Exception:
        continue
    if r.get("type") == "meta" and not meta_maps:
        meta_maps = [m.get("sid") for m in (r.get("maps") or [])]
    elif r.get("type") == "map" and r.get("status") == "ok":
        ok.add(r.get("sid"))
missing = [s for s in meta_maps if s not in ok]
print(",".join(missing))
PY
)
if [ -z "$MISSING" ]; then
  echo "rerun_missing: nothing missing in $OUT"
  exit 0
fi
N=$(printf '%s' "$MISSING" | tr ',' '\n' | grep -c .)
SHARDS=${SHARDS:-5}
[ "$SHARDS" -gt "$N" ] && SHARDS=$N
RERUN_OUT="${OUT%.jsonl}.rerun.jsonl"
rm -f "$RERUN_OUT" "${RERUN_OUT%.jsonl}.part"*
echo "rerun_missing: $N maps missing in $OUT -> rerun with $SHARDS shards into $RERUN_OUT" >&2
"$SCRIPTS_DIR/run_shards.sh" "${NAME}-rerun" "$RERUN_OUT" "$SHARDS" "PERFBENCH_MAPS=$MISSING" "$@"
rc=$?
if [ -s "$RERUN_OUT" ]; then
  grep '"type":"map"' "$RERUN_OUT" >> "$OUT"
  python3 - "$OUT" <<'PY'
import json, sys
ok = 0; bad = 0
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try: r = json.loads(line)
    except Exception: continue
    if r.get("type") == "map":
        if r.get("status") == "ok": ok += 1
        else: bad += 1
print(f"rerun_missing: after merge ok={ok} bad={bad} (last row per sid wins in summarize)")
PY
fi
exit $rc
