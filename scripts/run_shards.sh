#!/bin/bash
# Run one config over all maps in N parallel shards (each shard is its own game process with its
# own HOME, sliced via PERFBENCH_START / PERFBENCH_END), then merge the shard JSONLs into <out-jsonl>.
#
# usage: scripts/run_shards.sh <config-tag> <out-jsonl> <nshards> [KEY=VALUE ...]
#
#   KEY=VALUE...   forwarded to every shard and to the map-list probe (e.g.
#                  PERFBENCH_LEVELSET=StrawberryJam2021 PERFBENCH_FRAMES=180 EXTRA_MODS=MobilePerf)
#   NMAPS          override the map count (skip the list probe)
#   MAX_PARALLEL   max concurrent game processes (default = nshards, capped at 8)
#   TIMEOUT        per-shard timeout seconds (default 1800)
#   MAPLIST_JSON   cached map-list probe output (default $GAME_BASE/bench-maplist.jsonl)
#   REFRESH_MAPLIST=1  redo the probe (needed when mods/filters change)
#   KEEP_PARTS=1   keep *.partN.jsonl (default: kept)
#
# requires: bash, python3; env knobs of run_bench.sh (GAME_DIR, RUN_DIR, THROTTLE, MEM_LIMIT_MB) apply.
set -u

if [ $# -lt 3 ]; then
  echo "usage: $0 <config-tag> <out-jsonl> <nshards> [KEY=VALUE ...]" >&2
  exit 2
fi

CONFIG="$1"; OUT="$2"; NSHARDS="$3"; shift 3
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAME_BASE=${GAME_BASE:-${WORK_ROOT:-/Users/microblock/orange/work285}}
if [ ! -d "$GAME_BASE" ]; then GAME_BASE=/var/cache/orange-tmp/task285; fi
# benchmark processes live under game-bench*; match both roots in the cleanup/sanity checks
BENCH_PROC_PATTERN=${BENCH_PROC_PATTERN:-/task285/game-bench|/work285/game-bench}
MAX_PARALLEL=${MAX_PARALLEL:-$NSHARDS}
[ "$MAX_PARALLEL" -gt 8 ] && MAX_PARALLEL=8
[ "$MAX_PARALLEL" -lt 1 ] && MAX_PARALLEL=1
TIMEOUT=${TIMEOUT:-1800}
MAPLIST_JSON=${MAPLIST_JSON:-$GAME_BASE/bench-maplist.jsonl}

# kill leftover benchmark Celeste processes from earlier runs so they don't steal CPU/GPU
if [ "${CLEANUP:-1}" = "1" ]; then
  "$SCRIPTS_DIR/cleanup.sh" >&2
fi

# Per-shard game directories: several Everest processes cannot share one game dir (boot renames
# Resources/log.txt, writes Mods/Cache). Each shard therefore gets an APFS clone of the template
# game dir at $GAME_BASE/<template>-shard<i>. Template is $GAME_DIR or auto-detected.
TEMPLATE_GAME_DIR=${TEMPLATE_GAME_DIR:-${GAME_DIR:-}}
if [ -z "$TEMPLATE_GAME_DIR" ]; then
  for cand in "$GAME_BASE/game-bench-sj" "$GAME_BASE/game-bench" "/var/cache/orange-tmp/task285/game-bench-sj"; do
    if [ -d "$cand/Celeste.app/Contents/Resources" ]; then TEMPLATE_GAME_DIR="$cand"; break; fi
  done
fi
if [ -z "$TEMPLATE_GAME_DIR" ] || [ ! -d "$TEMPLATE_GAME_DIR/Celeste.app/Contents/Resources" ]; then
  echo "run_shards: no template game dir found" >&2
  exit 2
fi
SHARD_GAME_PREFIX="${TEMPLATE_GAME_DIR}-shard"
CLONE_SHARDS=${CLONE_SHARDS:-1}
if [ "$CLONE_SHARDS" = "1" ]; then
  for ((i = 0; i < NSHARDS; i++)); do
    d="${SHARD_GAME_PREFIX}${i}"
    if [ "${REFRESH_SHARDS:-0}" = "1" ] || [ ! -d "$d/Celeste.app/Contents/Resources" ]; then
      rm -rf "$d"
      cp -Rc "$TEMPLATE_GAME_DIR" "$d" 2>/dev/null || cp -R "$TEMPLATE_GAME_DIR" "$d"
    fi
  done
else
  SHARD_GAME_PREFIX="$TEMPLATE_GAME_DIR"
fi

# level-set / filter vars need to be forwarded to the probe too; only pass PERFBENCH_* env args
PROBE_ENV=()
for kv in "$@"; do
  case "$kv" in
    PERFBENCH_LEVELSET=*|PERFBENCH_MAPS=*|PERFBENCH_SKIP=*) PROBE_ENV+=("$kv") ;;
  esac
done

NMAPS=""
if [ -z "${NMAPS:-}" ]; then
  # map-list probe (cached; keyed by a hash of the filter args)
  KEY=$(printf '%s|%s|%s|%s|%s' "$TEMPLATE_GAME_DIR" "${PERFBENCH_LEVELSET:-}" "${PERFBENCH_MAPS:-}" "${PERFBENCH_SKIP:-}" "${PROBE_ENV[*]+${PROBE_ENV[*]}}" | shasum | cut -c1-12)
  CACHE="$MAPLIST_JSON"
  METAKEY="$CACHE.key"
  if [ "${REFRESH_MAPLIST:-0}" = "1" ] || [ ! -s "$CACHE" ] || [ "$(cat "$METAKEY" 2>/dev/null)" != "$KEY" ]; then
    echo "run_shards: map-list probe (key=$KEY)..." >&2
    rm -f "$CACHE"
    if [ ${#PROBE_ENV[@]} -gt 0 ]; then
      GAME_DIR="$TEMPLATE_GAME_DIR" TIMEOUT=300 "$SCRIPTS_DIR/run_bench.sh" "${CONFIG}-list" "$CACHE" "${PROBE_ENV[@]}" PERFBENCH_LIST=1 >&2 || { echo "run_shards: list probe failed" >&2; exit 1; }
    else
      GAME_DIR="$TEMPLATE_GAME_DIR" TIMEOUT=300 "$SCRIPTS_DIR/run_bench.sh" "${CONFIG}-list" "$CACHE" PERFBENCH_LIST=1 >&2 || { echo "run_shards: list probe failed" >&2; exit 1; }
    fi
    echo "$KEY" > "$METAKEY"
  fi
  NMAPS=$(python3 - "$CACHE" <<'PY'
import json, sys
n = 0
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        r = json.loads(line)
    except Exception:
        continue
    if r.get("type") == "meta":
        n = len(r.get("maps") or [])
print(n)
PY
)
else
  NMAPS=${NMAPS}
fi
if ! [ "$NMAPS" -gt 0 ] 2>/dev/null; then
  echo "run_shards: could not determine map count (NMAPS=$NMAPS)" >&2
  exit 1
fi
echo "run_shards: config=$CONFIG maps=$NMAPS shards=$NSHARDS parallel=$MAX_PARALLEL" >&2

PARTS=()
for ((i = 0; i < NSHARDS; i++)); do
  start=$((i * NMAPS / NSHARDS))
  end=$(((i + 1) * NMAPS / NSHARDS))
  part="${OUT%.jsonl}.part${i}.jsonl"
  rm -f "$part" "${part%.jsonl}.log" "${part%.jsonl}.list.jsonl"
  PARTS+=("$part")
done

STATUSES=()
batch_start=0
while [ "$batch_start" -lt "$NSHARDS" ]; do
  batch_end=$((batch_start + MAX_PARALLEL))
  [ "$batch_end" -gt "$NSHARDS" ] && batch_end=$NSHARDS
  pids=()
  for ((i = batch_start; i < batch_end; i++)); do
    start=$((i * NMAPS / NSHARDS))
    end=$(((i + 1) * NMAPS / NSHARDS))
    part="${PARTS[$i]}"
    (
      if [ "$CLONE_SHARDS" = "1" ]; then
        export GAME_DIR="${SHARD_GAME_PREFIX}${i}"
      else
        export GAME_DIR="$TEMPLATE_GAME_DIR"
      fi
      TIMEOUT=$TIMEOUT "$SCRIPTS_DIR/run_bench.sh" "$CONFIG" "$part" "$@" PERFBENCH_START=$start PERFBENCH_END=$end \
        > "${part%.jsonl}.sh.out" 2> "${part%.jsonl}.sh.err"
    ) &
    pids+=($!)
    echo "run_shards: shard $i maps [$start,$end) -> $part (pid $!)" >&2
  done
  # sanity: exactly one live game process per shard of this batch
  sleep 8
  game_procs=$(python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "$GAME_BASE/game-bench" --count)
  expected=$((batch_end - batch_start))
  if [ "$game_procs" -ne "$expected" ]; then
    echo "run_shards: WARNING expected $expected game processes for this batch, found $game_procs" >&2
    python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "$GAME_BASE/game-bench" >&2 || true
  fi
  for pid in "${pids[@]}"; do
    wait "$pid"
    STATUSES+=("$?")
  done
  batch_start=$batch_end
done

# merge parts into the canonical output (meta lines first come from whichever shard finished first; fine)
: > "$OUT"
fail=0
for ((i = 0; i < NSHARDS; i++)); do
  part="${PARTS[$i]}"
  if [ -s "$part" ]; then
    cat "$part" >> "$OUT"
  else
    echo "run_shards: shard $i produced no output (see ${part%.jsonl}.log)" >&2
    fail=1
  fi
  outf="${part%.jsonl}.sh.out"
  if ! grep -q "status=done" "$outf" 2>/dev/null; then
    echo "run_shards: shard $i did not finish cleanly" >&2
    fail=1
  fi
done

echo "run_shards: merged ${#PARTS[@]} parts -> $OUT"
python3 - "$OUT" <<'PY'
import json, sys
ok = bad = 0
sids_ok = set(); sids_bad = set()
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        r = json.loads(line)
    except Exception:
        continue
    if r.get("type") == "map":
        if r.get("status") == "ok":
            ok += 1; sids_ok.add(r.get("sid"))
        else:
            bad += 1; sids_bad.add(r.get("sid"))
print(f"run_shards: merged rows ok={ok} bad={bad} unique_ok={len(sids_ok)} unique_bad={len(sids_bad)}")
PY
exit $fail
