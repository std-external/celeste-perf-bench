#!/bin/bash
# Kill leftover Celeste/Everest benchmark game processes.
#
# usage: scripts/cleanup.sh [--quiet]
#
# A game process is identified by scripts/bench_procs.py regardless of whether it currently shows
# as `.../Resources/Celeste` or as the re-exec'd `dotnet Celeste.dll` (matched by its cwd).
# By default only game dirs matching "/task285/game-bench|/work285/game-bench" are killed
# (game-bench, game-bench-sj, game-bench-sj-shard*); other copies (game-moddev*, game-moddev-sj)
# are never touched. The current shell and its ancestors are always spared.
#   CLEANUP_PATTERN   override the regex matched against the game dir
set -u
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATTERN="${CLEANUP_PATTERN:-/task285/game-bench|/work285/game-bench}"
QUIET_ARG=""
[ "${1:-}" = "--quiet" ] && QUIET_ARG="--quiet"

python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "$PATTERN" --kill $QUIET_ARG
left=$(python3 "$SCRIPTS_DIR/bench_procs.py" --pattern "$PATTERN" --count)
[ -z "$QUIET_ARG" ] && echo "cleanup: remaining_bench_game_processes=$left"
exit 0
