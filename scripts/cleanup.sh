#!/bin/bash
# Kill leftover Celeste/Everest processes belonging to the benchmark game copies.
#
# usage: scripts/cleanup.sh [--quiet]
#
# By default only processes whose executable path contains "/task285/game-bench" are killed
# (the benchmark copies: game-bench, game-bench-sj, game-bench-sj-shard*); other game copies
# (e.g. game-moddev*, game/ used by other agents) are never touched.
#   CLEANUP_PATTERN   regex matched against the game process's comm (default: task285/game-bench)
#   KEEP_PIDS         space separated pids to spare (the current shell and its ancestors are always spared)
#
# Matching is done on `ps comm` (the executable path), not on command lines, so the calling
# shell/script is never caught by its own pattern.
set -u
QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

PATTERN="${CLEANUP_PATTERN:-/task285/game-bench}"
KEEP="${KEEP_PIDS:-} $$"
p=$$
while [ "$p" -gt 1 ]; do
  KEEP="$KEEP $p"
  p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  [ -z "$p" ] && break
done

is_kept() {
  case " $KEEP " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

killed=0
# 1) game processes: comm is ".../Resources/Celeste" under one of our game dirs
for pid in $(ps -eo pid=,comm= | awk -v pat="$PATTERN" '$2 ~ /\/Resources\/Celeste$/ && $2 ~ pat {print $1}'); do
  is_kept "$pid" && continue
  kill -9 "$pid" 2>/dev/null && killed=$((killed + 1))
  [ "$QUIET" = "1" ] || echo "cleanup: killed game pid $pid"
done
# 2) dotnet hosts that launched our game (argv contains Celeste.dll and cwd is one of our game dirs)
for pid in $(ps -eo pid=,comm=,args= | awk '$2 ~ /(^|\/)dotnet$/ && $0 ~ /Celeste\.dll/ {print $1}'); do
  is_kept "$pid" && continue
  cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | grep '^n' | cut -c2-)
  case "$cwd" in
    *"$PATTERN"*)
      kill -9 "$pid" 2>/dev/null && killed=$((killed + 1))
      [ "$QUIET" = "1" ] || echo "cleanup: killed host pid $pid (cwd=$cwd)"
      ;;
  esac
done
sleep 0.3
left=$(ps -eo comm= | awk -v pat="$PATTERN" '$0 ~ /\/Resources\/Celeste$/ && $0 ~ pat' | wc -l | tr -d ' ')
[ "$QUIET" = "1" ] || echo "cleanup: killed=$killed remaining_bench_game_processes=$left"
exit 0
