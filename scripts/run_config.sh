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
#                   SHARDS=4 PERFBENCH_FRAMES=120 PERFBENCH_WARMUP=30
#
# env knobs:
#   SHARDS (default 5)        parallel shard processes (keep <= 5: each game is multi-threaded + shares the GPU)
#   GAME_DIR                  default $GAME_BASE/game-bench-sj if present
#   PERFBENCH_FRAMES (120) PERFBENCH_WARMUP (30)
#   SKIP_SELECTORS            default "0-Gyms,0-Lobbies" -> the 116 formal SJ maps;
#                             set to "" to include gyms/lobbies (128), or e.g. "0-Gyms"
#   PERFBENCH_MAPS            optional explicit subset (skips the default skip)
#   PERFBENCH_LEVELSET        default StrawberryJam2021
#   ALLOW_CONCURRENT=1        skip the "other Celeste.dll running" guard
#   REFRESH_MAPLIST=1, TIMEOUT, MAX_PARALLEL, RUN_DIR, ...
set -u

if [ $# -lt 2 ]; then
  echo "usage: $0 <round> <name> [KEY=VALUE ...]" >&2
  exit 2
fi
ROUND="$1"; NAME="$2"; shift 2

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAME_BASE=${GAME_BASE:-/var/cache/orange-tmp/task285}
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
if ! apply_preset "$BASE"; then exit 2; fi
export EXTRA_MODS
export THROTTLE
[ -n "$MEM_LIMIT_MB" ] && export MEM_LIMIT_MB

# defaults (overridable by KEY=VALUE args)
: "${PERFBENCH_LEVELSET:=StrawberryJam2021}"
: "${PERFBENCH_FRAMES:=120}"
: "${PERFBENCH_WARMUP:=30}"
if [ -z "${PERFBENCH_MAPS:-}" ]; then
  : "${SKIP_SELECTORS:=0-Gyms,0-Lobbies}"
  [ -n "$SKIP_SELECTORS" ] && PERFBENCH_SKIP="$SKIP_SELECTORS"
fi
SHARDS=${SHARDS:-5}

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
  esac
done

OUTDIR="$BENCH_RESULTS/$ROUND"
mkdir -p "$OUTDIR"
OUT="$OUTDIR/$NAME.jsonl"
rm -f "$OUT" "${OUT%.jsonl}.part"*.jsonl "${OUT%.jsonl}.part"*.log

if [ "${ALLOW_CONCURRENT:-0}" != "1" ]; then
  others=$(pgrep -f "Celeste.dll" | grep -v "^$$\$" || true)
  if [ -n "$others" ]; then
    echo "run_config: WARNING other Celeste.dll processes are running: $(echo $others | tr '\n' ' ')" >&2
    echo "run_config: (set ALLOW_CONCURRENT=1 to silence; results may be noisy)" >&2
  fi
fi

export PERFBENCH_LEVELSET PERFBENCH_FRAMES PERFBENCH_WARMUP
[ -n "${PERFBENCH_SKIP:-}" ] && export PERFBENCH_SKIP
[ -n "${PERFBENCH_MAPS:-}" ] && export PERFBENCH_MAPS

echo "run_config: round=$ROUND name=$NAME preset=$BASE EXTRA_MODS='$EXTRA_MODS' THROTTLE=$THROTTLE MEM_LIMIT_MB='$MEM_LIMIT_MB' shards=$SHARDS frames=$PERFBENCH_FRAMES warmup=$PERFBENCH_WARMUP skip='${PERFBENCH_SKIP:-}' maps='${PERFBENCH_MAPS:-}'" >&2

"$SCRIPTS_DIR/run_shards.sh" "$NAME" "$OUT" "$SHARDS" "$@"
rc=$?
echo "run_config: DONE rc=$rc -> $OUT" >&2
if [ "$rc" = "0" ]; then
  python3 "$SCRIPTS_DIR/summarize.py" "$OUT" -o "${OUT%.jsonl}.summary" >/dev/null 2>&1 && echo "run_config: summary ${OUT%.jsonl}.summary.md" >&2
fi
exit $rc
