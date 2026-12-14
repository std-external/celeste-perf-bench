#!/bin/bash
# Fixed entry point: run one named config over the map set, results under
#   $BENCH_RESULTS/<round>/<name>.jsonl   (default BENCH_RESULTS=/Users/microblock/orange/workspace/task285/bench-results)
#
# usage: scripts/run_config.sh <round> <name> [KEY=VALUE ...]
#
#   <name>        preset from scripts/configs.sh (baseline, perf, perf-no-cull, perf-no-sleep,
#                 perf-visual, perf-fancy, perf-off, ...) with optional modifiers:
#                   -throttled     -> THROTTLE=1 (taskpolicy -b after launch)
#                   -<N>m          -> MEM_LIMIT_MB=N (DOTNET_GCHeapHardLimit)
#                 e.g. baseline-throttled, perf-512m; presets combine: baseline-256m-throttled
#   KEY=VALUE...  extra env for the run (appended after the preset, so they win), e.g.
#                   SHARDS=3 PERFBENCH_FRAMES=240 PERFBENCH_WARMUP=60
#
# env knobs:
#   SHARDS (default 3)        parallel shard processes (each shard has its own game dir + HOME)
#   GAME_BASE (default /Users/microblock/orange/work285) · GAME_DIR (default $GAME_BASE/game-bench-sj)
#   PERFBENCH_FRAMES (240) PERFBENCH_WARMUP (60)
#   SKIP_SELECTORS            default "0-Gyms,0-Lobbies" -> the 116 formal SJ maps;
#                             set to "" to include gyms/lobbies (128), or e.g. "0-Gyms"
#   PERFBENCH_MAPS            optional explicit subset (skips the default skip)
#   PERFBENCH_LEVELSET        default StrawberryJam2021
#   ALLOW_CONCURRENT=1        skip the "other Celeste running" guard
#   REFRESH_MAPLIST=1, TIMEOUT, MAX_PARALLEL, RUN_DIR, ...
#
# The preset's MOBILEPERF_* variables and EXTRA_MODS/THROTTLE/MEM_LIMIT_MB are exported to the
# game processes, written to <out>.env.txt and embedded in each JSONL meta row ("modenv").
set -u

if [ $# -lt 2 ]; then
  echo "usage: $0 <round> <name> [KEY=VALUE ...]" >&2
  exit 2
fi
ROUND="$1"; NAME="$2"; shift 2

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAME_BASE=${GAME_BASE:-${WORK_ROOT:-/Users/microblock/orange/work285}}
if [ ! -d "$GAME_BASE" ]; then GAME_BASE=/var/cache/orange-tmp/task285; fi
BENCH_RESULTS=${BENCH_RESULTS:-/Users/microblock/orange/workspace/task285/bench-results}
# shellcheck source=/dev/null
. "$SCRIPTS_DIR/configs.sh"

# split modifiers: -throttled, -<N>m (can appear in any order, repeatable)
THROTTLE=${THROTTLE:-0}
MEM_LIMIT_MB=${MEM_LIMIT_MB:-}
BASE="$NAME"
while :; do
  case "$BASE" in
    *-throttled) THROTTLE=1; BASE="${BASE%-throttled}" ;;
    *-throttled-*) THROTTLE=1; BASE="${BASE%-throttled-*}-${BASE#*-throttled-}" ;;
    *m)
      # -<digits>m suffix
      _n="${BASE##*-}"; _n="${_n%m}"
      if [ -n "$_n" ] && [ -z "${_n//[0-9]/}" ]; then MEM_LIMIT_MB="$_n"; BASE="${BASE%-"$_n"m}"; continue; fi
      break ;;
    *) break ;;
  esac
done

EXTRA_MODS=""
# PRESET_OVERRIDE=<preset> lets the output file be named differently from the preset (e.g. two
# runs of `baseline` saved as noisecheck-baseline-a / noisecheck-baseline-b)
if [ -n "${PRESET_OVERRIDE:-}" ]; then BASE="$PRESET_OVERRIDE"; fi
# `set -a` makes every assignment inside apply_preset (MOBILEPERF_*=...) exported to the children
# A name may carry a group prefix: <group>-<preset> (e.g. lobbies-baseline, gyms-perf) -- the
# prefix only names the run; the remainder selects the preset.
set -a
_ok=0
_cand="$BASE"
while :; do
  if apply_preset "$_cand"; then _ok=1; break; fi
  case "$_cand" in
    *-*) _cand="${_cand#*-}" ;;
    *) break ;;
  esac
done
if [ "$_ok" != "1" ]; then
  set +a; echo "run_config: unknown preset '$NAME' (see scripts/configs.sh)" >&2; exit 2
fi
BASE="$_cand"
set +a
export EXTRA_MODS
export THROTTLE
[ -n "$MEM_LIMIT_MB" ] && export MEM_LIMIT_MB

# defaults (overridable by KEY=VALUE args)
: "${PERFBENCH_LEVELSET:=StrawberryJam2021}"
: "${PERFBENCH_FRAMES:=240}"
: "${PERFBENCH_WARMUP:=60}"
if [ -z "${PERFBENCH_MAPS:-}" ]; then
  : "${SKIP_SELECTORS:=0-Gyms,0-Lobbies}"
  [ -n "$SKIP_SELECTORS" ] && PERFBENCH_SKIP="$SKIP_SELECTORS"
fi
SHARDS=${SHARDS:-3}

# allow KEY=VALUE args to override everything above
ARGS=("$@")
for kv in "${ARGS[@]}"; do
  case "$kv" in
    SHARDS=*) SHARDS="${kv#SHARDS=}" ;;
    PERFBENCH_FRAMES=*) PERFBENCH_FRAMES="${kv#PERFBENCH_FRAMES=}" ;;
    PERFBENCH_WARMUP=*) PERFBENCH_WARMUP="${kv#PERFBENCH_WARMUP=}" ;;
    PERFBENCH_SKIP=*) PERFBENCH_SKIP="${kv#PERFBENCH_SKIP=}" ;;
    PERFBENCH_MAPS=*) PERFBENCH_MAPS="${kv#PERFBENCH_MAPS=}"; unset PERFBENCH_SKIP ;;
    THROTTLE=*) THROTTLE="${kv#THROTTLE=}"; export THROTTLE ;;
    MEM_LIMIT_MB=*) MEM_LIMIT_MB="${kv#MEM_LIMIT_MB=}"; export MEM_LIMIT_MB ;;
    EXTRA_MODS=*) EXTRA_MODS="${kv#EXTRA_MODS=}"; export EXTRA_MODS ;;
    MOBILEPERF_*=*) export "${kv%%=*}=${kv#*=}" ;;
    *=*) export "$kv" ;;
  esac
done

# hung shards are killed after TIMEOUT s; throttled runs are much slower, so allow more time
if [ -z "${TIMEOUT:-}" ]; then
  if [ "$THROTTLE" = "1" ]; then TIMEOUT=1800; else TIMEOUT=400; fi
fi
export TIMEOUT

export PERFBENCH_LEVELSET PERFBENCH_FRAMES PERFBENCH_WARMUP
[ -n "${PERFBENCH_SKIP:-}" ] && export PERFBENCH_SKIP
[ -n "${PERFBENCH_MAPS:-}" ] && export PERFBENCH_MAPS

# snapshot of everything that changes game behaviour, embedded in meta.modenv and <out>.env.txt
ENVNOTES="EXTRA_MODS=${EXTRA_MODS} THROTTLE=${THROTTLE} MEM_LIMIT_MB=${MEM_LIMIT_MB}"
for kv in $(env | grep -E '^MOBILEPERF_' | sort); do
  ENVNOTES="$ENVNOTES $kv"
done
export PERFBENCH_ENVNOTES="$ENVNOTES"

OUTDIR="$BENCH_RESULTS/$ROUND"
mkdir -p "$OUTDIR"
OUT="$OUTDIR/$NAME.jsonl"
rm -f "$OUT" "${OUT%.jsonl}.part"*.jsonl "${OUT%.jsonl}.part"*.log
printf '%s\n' "$ENVNOTES" > "${OUT%.jsonl}.env.txt"

if [ "${ALLOW_CONCURRENT:-0}" != "1" ]; then
  others=$(python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "" --count)
  bench_others=$(python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "$GAME_BASE/game-bench" --count)
  if [ "$others" != "0" ] || [ "$bench_others" != "0" ]; then
    echo "run_config: WARNING $others Celeste game process(es) running ($bench_others of them our own bench copies):" >&2
    python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "" >&2 || true
    echo "run_config: (set ALLOW_CONCURRENT=1 to silence)" >&2
  fi
fi

echo "run_config: round=$ROUND name=$NAME preset=$BASE shards=$SHARDS frames=$PERFBENCH_FRAMES warmup=$PERFBENCH_WARMUP skip='${PERFBENCH_SKIP:-}' maps='${PERFBENCH_MAPS:-}'" >&2
echo "run_config: env: $ENVNOTES" >&2

"$SCRIPTS_DIR/run_shards.sh" "$NAME" "$OUT" "$SHARDS" "$@"
rc=$?
echo "run_config: DONE rc=$rc -> $OUT" >&2
if [ "$rc" = "0" ]; then
  python3 "$SCRIPTS_DIR/summarize.py" "$OUT" -o "${OUT%.jsonl}.summary" >/dev/null 2>&1 && echo "run_config: summary ${OUT%.jsonl}.summary.md" >&2
fi
exit $rc
