#!/bin/bash
# Launch one Celeste+Everest benchmark process with an isolated HOME and wait for it to finish.
#
# usage: scripts/run_bench.sh <config-tag> <out-jsonl> [KEY=VALUE ...]
#
#   <config-tag>   label written into every JSONL record ("tag") and into the run dir name,
#                  e.g. baseline / perf / baseline-512mb / perf-throttle
#   <out-jsonl>    JSONL output file (appended; use a fresh path per run)
#   KEY=VALUE...   extra environment variables passed to the game process, e.g.
#                  PERFBENCH_MAPS=sid1,sid2  PERFBENCH_START=0 PERFBENCH_END=20
#                  PERFBENCH_WARMUP=60 PERFBENCH_FRAMES=180 PERFBENCH_LEVELSET=StrawberryJam2021
#
# environment knobs for this script:
#   GAME_DIR        game dir containing Celeste.app (default: game-bench-sj if present, else game-bench)
#   GAME_BASE       base for the above (default /var/cache/orange-tmp/task285)
#   DOTNET_BIN      dotnet executable (default task150/dotnet8/dotnet)
#   RUN_DIR         where the per-process HOME is created (default /var/cache/orange-tmp/task285/bench-runs)
#   TIMEOUT         seconds before the process is killed (default 1800)
#   THROTTLE=1      apply `taskpolicy -b -p <pid>` after THROTTLE_DELAY seconds (default 2)
#   MEM_LIMIT_MB    sets DOTNET_GCHeapHardLimit=<hex bytes> for the process
#   EXTRA_MODS="MobilePerf,..."  stage these mods (from EXTRA_MODS_SRC) into Mods/ for this run;
#                   staged mods not listed are removed (default EXTRA_MODS_SRC=$GAME_BASE/bench-extra-mods)
#   MODSETTINGS_DIR dir with *.celeste mod-settings files copied into this run's Saves/
#   BENCH_DRY=1     print the command instead of running
#
# exit code: 0 if the JSONL received a {"type":"done"} line, 1 otherwise (crashed/timeout)
set -u

if [ $# -lt 2 ]; then
  echo "usage: $0 <config-tag> <out-jsonl> [KEY=VALUE ...]" >&2
  exit 2
fi

CONFIG="$1"; OUT="$2"; shift 2

TASK150=/Users/microblock/orange/workspace/task150
GAME_BASE=${GAME_BASE:-/var/cache/orange-tmp/task285}
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR=${RUN_DIR:-$GAME_BASE/bench-runs}
DOTNET_BIN=${DOTNET_BIN:-$TASK150/dotnet8/dotnet}
TIMEOUT=${TIMEOUT:-1800}
THROTTLE=${THROTTLE:-0}
THROTTLE_DELAY=${THROTTLE_DELAY:-2}

if [ -z "${GAME_DIR:-}" ]; then
  for cand in "$GAME_BASE/game-bench-sj" "$GAME_BASE/game-bench" "$GAME_BASE/game"; do
    if [ -d "$cand/Celeste.app/Contents/Resources" ]; then GAME_DIR="$cand"; break; fi
  done
fi
if [ -z "${GAME_DIR:-}" ] || [ ! -d "$GAME_DIR/Celeste.app/Contents/Resources" ]; then
  echo "run_bench: no game dir found (set GAME_DIR)" >&2
  exit 2
fi
RES="$GAME_DIR/Celeste.app/Contents/Resources"

# pass-through env assignments
for kv in "$@"; do
  case "$kv" in
    *=*) export "$kv" ;;
    *) echo "run_bench: ignoring bad arg '$kv' (need KEY=VALUE)" >&2 ;;
  esac
done

SAFE=$(printf '%s' "$CONFIG" | tr -c 'A-Za-z0-9_.-' '_')
RUNID="$(date +%Y%m%d-%H%M%S)-$$"
WORK="$RUN_DIR/${SAFE}-${RUNID}"
HOMEDIR="$WORK/home"
SAVES="$HOMEDIR/Library/Application Support/Celeste/Saves"
mkdir -p "$SAVES" "$(dirname "$OUT")"
touch "$OUT"
LOGFILE="${OUT%.jsonl}.log"
[ "$LOGFILE" = "$OUT" ] && LOGFILE="${OUT}.log"
PIDFILE="$WORK/pid"

cat > "$SAVES/settings.celeste" <<'EOF'
<?xml version="1.0"?>
<Settings>
  <Fullscreen>false</Fullscreen>
  <WindowScale>2</WindowScale>
  <VSync>false</VSync>
</Settings>
EOF

# also copy any mod settings files the caller wants (e.g. modsettings-MobilePerf.celeste)
if [ -n "${MODSETTINGS_DIR:-}" ] && [ -d "$MODSETTINGS_DIR" ]; then
  cp "$MODSETTINGS_DIR"/*.celeste "$SAVES/" 2>/dev/null
fi

# optional mod staging: EXTRA_MODS="MobilePerf,Other" copies those mod folders from
# EXTRA_MODS_SRC (default $GAME_BASE/bench-extra-mods) into Mods/; any staged mod NOT
# listed is removed from Mods/. Without EXTRA_MODS, all staged mods are removed.
EXTRA_MODS_SRC=${EXTRA_MODS_SRC:-$GAME_BASE/bench-extra-mods}
EXTRA_MODS_LIST=${EXTRA_MODS:-}
if [ -d "$EXTRA_MODS_SRC" ]; then
  for d in "$EXTRA_MODS_SRC"/*; do
    [ -d "$d" ] || continue
    name=$(basename "$d")
    case ",$EXTRA_MODS_LIST," in
      *",$name,"*)
        rm -rf "$RES/Mods/$name"
        cp -R "$d" "$RES/Mods/$name"
        echo "run_bench: staged mod $name" >&2
        ;;
      *)
        if [ -d "$RES/Mods/$name" ]; then rm -rf "$RES/Mods/$name"; echo "run_bench: removed staged mod $name" >&2; fi
        ;;
    esac
  done
fi

export HOME="$HOMEDIR"
export DOTNET_ROOT="$TASK150/dotnet8"
export DOTNET_ROOT_X64="$TASK150/dotnet8"
export DYLD_LIBRARY_PATH="$RES/lib64-osx"
export PERFBENCH=1
export PERFBENCH_OUT="$OUT"
export PERFBENCH_TAG="$CONFIG"
export PERFBENCH_GAME_DIR="$GAME_DIR"
export PERFBENCH_MEM_LIMIT_MB="${MEM_LIMIT_MB:-}"
if [ -n "${MEM_LIMIT_MB:-}" ]; then
  export DOTNET_GCHeapHardLimit=$(printf '0x%X' $(( MEM_LIMIT_MB * 1048576 )))
  export PERFBENCH_MEM_LIMIT_MB="$MEM_LIMIT_MB"
fi
if [ "$THROTTLE" = "1" ] && [ -z "${PERFBENCH_THROTTLE:-}" ]; then
  export PERFBENCH_THROTTLE="taskpolicy-b"
fi
export COMPlus_EnableDiagnostics_ignore=1 2>/dev/null || true

# wake the display so the window can actually present frames
caffeinate -u -t 2 >/dev/null 2>&1 || true

if [ "${BENCH_DRY:-0}" = "1" ]; then
  echo "DRY: HOME=$HOMEDIR RES=$RES OUT=$OUT THROTTLE=$THROTTLE MEM_LIMIT_MB=${MEM_LIMIT_MB:-}"
  echo "DRY: env: $(env | grep -E '^(PERFBENCH|DOTNET_|DYLD_)' | sort | tr '\n' ' ')"
  exit 0
fi

cd "$RES"
PID=$(python3 "$SCRIPTS_DIR/detach.py" "$LOGFILE" "$PIDFILE" "$DOTNET_BIN" Celeste.dll)
if [ -z "$PID" ]; then echo "run_bench: failed to launch" >&2; exit 1; fi
# the dotnet host spawns the real game process in the same session/pgid (detach.py setsid);
# remember the pgid so the whole tree can be killed reliably (the game can hang on shutdown).
PGID=$(ps -o pgid= -p "$PID" 2>/dev/null | tr -d ' ')
[ -z "$PGID" ] && PGID="$PID"
echo "$PID $PGID" > "$PIDFILE"
echo "run_bench: config=$CONFIG pid=$PID pgid=$PGID out=$OUT log=$LOGFILE home=$HOMEDIR" >&2

THROTTLE_LOG="$WORK/throttle.log"
if [ "$THROTTLE" = "1" ]; then
  (
    sleep "$THROTTLE_DELAY"
    # taskpolicy applies to the dotnet host and to every process in its group (the real game)
    for p in "$PID" $(pgrep -g "$PGID" 2>/dev/null); do
      if kill -0 "$p" 2>/dev/null; then
        {
          echo "pid $p before $(date -u +%FT%TZ)"
          taskpolicy -p "$p" 2>&1 || true
          taskpolicy -b -p "$p" 2>&1 || true
          echo "pid $p after $(date -u +%FT%TZ)"
          taskpolicy -p "$p" 2>&1 || true
        } >> "$THROTTLE_LOG"
      fi
    done
    echo "throttle done $(date -u +%FT%TZ)" >> "$THROTTLE_LOG"
  ) &
fi

START=$(date +%s)
STATUS=timeout
ELAPSED=0
while true; do
  NOW=$(date +%s); ELAPSED=$((NOW - START))
  if grep -q '"type":"done"' "$OUT" 2>/dev/null; then STATUS=done; break; fi
  if ! kill -0 "$PID" 2>/dev/null; then
    sleep 0.5
    if grep -q '"type":"done"' "$OUT" 2>/dev/null; then STATUS=done; else STATUS=crashed; fi
    break
  fi
  if [ "$ELAPSED" -ge "$TIMEOUT" ]; then STATUS=timeout; break; fi
  sleep 1
done

if [ "$STATUS" = "done" ]; then
  # the game normally exits by itself, but with the SJ mod set shutdown can hang (atexit/SDL);
  # give it a short grace period, then kill the whole process group (host + game child)
  for i in $(seq 1 "${EXIT_GRACE:-4}"); do
    kill -0 "$PID" 2>/dev/null || break
    sleep 1
  done
  kill -KILL -- -"$PGID" 2>/dev/null || true
  kill -KILL "$PID" 2>/dev/null || true
else
  kill -KILL -- -"$PGID" 2>/dev/null || true
  kill -TERM "$PID" 2>/dev/null || true
  sleep 1
  kill -KILL -- -"$PGID" 2>/dev/null || true
  kill -KILL "$PID" 2>/dev/null || true
  printf '{"type":"%s","tag":"%s","time":"%s","elapsedS":%d}\n' "$STATUS" "$CONFIG" "$(date -u +%FT%TZ)" "$ELAPSED" >> "$OUT"
fi

echo "run_bench: RESULT config=$CONFIG status=$STATUS elapsed=${ELAPSED}s out=$OUT log=$LOGFILE work=$WORK"
[ "$STATUS" = "done" ] && exit 0 || exit 1
