# celeste-perf-bench — PerfBench

An Everest mod + scripts that measure **per-frame cost of Celeste (Everest)** map by map, for
comparing "vanilla" vs "vanilla + optimization mod" (e.g. MobilePerf) on the whole
Strawberry Jam (草莓酱) map pack, optionally under CPU throttling (`taskpolicy -b`) and/or a
managed-heap cap (`DOTNET_GCHeapHardLimit`).

```
src/PerfBenchModule.cs   the mod (driver + timing hooks + JSONL writer)
bin/PerfBench.dll        built DLL (deploy as Mods/PerfBench/bin/PerfBench.dll + everest.yaml)
scripts/run_bench.sh     launch ONE game process (isolated HOME, settings, optional throttle/mem limit/mod staging)
scripts/run_shards.sh    split maps over N parallel game processes and merge their JSONL
scripts/throttle_check.sh  same map unthrottled vs `taskpolicy -b`: prints slow-down ratio
scripts/summarize.py     merge JSONL, per-map stats, paired A/B comparison -> markdown + csv
scripts/detach.py        double-fork+setsid launcher used by run_bench.sh
```

## What the mod does

Driven entirely by environment variables; inert unless `PERFBENCH=1`.

1. On the main menu (`OuiMainMenu.ctor`) it waits 30 frames, unlocks the frame rate
   (`IsFixedTimeStep = false`, so the main loop runs as fast as it can instead of sleeping to
   60 Hz — this makes `frameMs` a real frame interval and keeps runs short), creates an empty
   `SaveData` if there is none, and enumerates maps:
   - default: every `AreaData` whose `LevelSet` equals `PERFBENCH_LEVELSET` or starts with
     `<levelSet>/` (Everest derives `LevelSet` from the SID prefix before the last `/`, so SJ maps
     fall under `StrawberryJam2021/0-Gyms`, `.../5-Grandmaster`, ... and a prefix match catches
     all 128 of them); sorted by SID; filtered by `PERFBENCH_MAPS` / `PERFBENCH_SKIP`
     (selector = full SID, the part after the level-set slash, or a trailing `/segment`).
   - slices `[PERFBENCH_START, PERFBENCH_END)` index into that list (for shards / crash resume).
2. For each map: `Engine.Scene = new LevelLoader(new Session(new AreaKey(areaId)))`, waits for
   `Engine.Scene is Level` (loadMs), waits until the intro transition/wipe finished or 4 s
   (settleMs), runs `PERFBENCH_WARMUP` frames (default 60), then measures `PERFBENCH_FRAMES`
   frames (default 180).
3. Per frame it records, using MonoMod `On.` hooks:
   - `updateMs`     — `Monocle.Engine.Update` (whole engine update, includes scene update)
   - `levelUpdateMs`— `Celeste.Level.Update` (entity/scene update work inside the above)
   - `renderMs`     — `Monocle.Engine.RenderCore` (before/clear/scene render/after)
   - `levelRenderMs`— `Celeste.Level.Render` (inside renderMs)
   - `frameMs`      — wall-clock interval between consecutive `Engine.Update` starts
   - allocation     — `GC.GetAllocatedBytesForCurrentThread()` delta per frame (main thread)
   plus, per map: `gc0/gc1/gc2` deltas, `heapMB` (`GC.GetTotalMemory(false)`), entity/component
   counts, `loadMs`, `settleMs`, `room`, and if an optimization mod exposes static counters
   (probed under the module type / namespace: `ModStats`, `Stats`, `Counters` types, or
   `GetStatsJson()` etc.; e.g. MobilePerf's `Stats` fields) a `modStats` object.
4. Output: JSONL appended to `PERFBENCH_OUT`:
   - one `{"type":"meta",...}` line: mods+versions, frames/warmup, fixedTimeStep/vsync, runtime,
     gcHeapHardLimit, throttle label, full map list;
   - one `{"type":"map",...}` line per map: `status` (`ok` | `error` | `load_error` |
     `load_timeout` | `left_level` | `partial`), `error`, `stats` (mean/median/p90), raw per-frame
     arrays (`updateMs`, `levelUpdateMs`, `renderMs`, `levelRenderMs`, `frameMs`; omit with
     `PERFBENCH_RAW=0`), `allocBytes`, `allocBytesPerFrame`, gc counts, entities/components,
     heapMB, loadMs, room;
   - one `{"type":"done",...}` line and then `Environment.Exit(0)`.
5. Fault tolerance: exceptions thrown by `Engine.Update` / `RenderCore` (broken map, broken mod
   hook), load timeouts, and Everest's load-failure redirect to the `LevelEnter` error screen are
   caught, recorded as an error row for that map, and the driver continues with the next map.
   Everest's static `patch_LevelEnter.ErrorMessage` is cleared before each map (otherwise one
   failed map poisons every later load). If the process itself dies, outer scripts see missing
   `done` and you can rerun the missing slice (or use `PERFBENCH_SKIP=`).

## Environment variables (mod)

| variable | default | meaning |
|---|---|---|
| `PERFBENCH=1` | off | enable the driver |
| `PERFBENCH_OUT` | `/tmp/perfbench.jsonl` | JSONL output (appended) |
| `PERFBENCH_TAG` | `""` | label copied into every record |
| `PERFBENCH_LEVELSET` | `StrawberryJam2021` | level-set prefix filter (empty string = all areas) |
| `PERFBENCH_MAPS` | – | comma list of selectors (full SID / `5-Grandmaster/xplosives` / `xplosives`) |
| `PERFBENCH_SKIP` | – | comma list of selectors to skip |
| `PERFBENCH_START` / `PERFBENCH_END` | `0` / end | slice of the filtered+sorted list `[start, end)` |
| `PERFBENCH_WARMUP` | `60` | warm-up frames per map |
| `PERFBENCH_FRAMES` | `180` | measured frames per map |
| `PERFBENCH_LOAD_TIMEOUT_MS` | `15000` | give up waiting for a Level after this long |
| `PERFBENCH_SETTLE_TIMEOUT_MS` | `4000` | max wait for the intro transition/wipe |
| `PERFBENCH_UNLOCK_FPS=0` | unlocked | keep `IsFixedTimeStep = true` (60 Hz cap) |
| `PERFBENCH_EXIT=0` | exit | don't exit after `done` |
| `PERFBENCH_RAW=0` | raw arrays on | omit per-frame arrays |
| `PERFBENCH_LIST=1` | off | only write meta (+ `done`), no maps (map-list probe, ~1 boot) |
| `PERFBENCH_STATS_TYPE` | `MobilePerf` | module-name hint for the optional mod-stat probe |

## Scripts

### One process

```bash
scripts/run_bench.sh <config-tag> <out.jsonl> [KEY=VALUE ...]

# examples
GAME_DIR=/var/cache/orange-tmp/task285/game-bench-sj \
  scripts/run_bench.sh vanilla /path/out/baseline.jsonl PERFBENCH_WARMUP=60 PERFBENCH_FRAMES=180

# A/B: perf side = same game copy, MobilePerf staged into Mods/ for this run only
GAME_DIR=... EXTRA_MODS=MobilePerf MOBILEPERF_STATS=1 \
  scripts/run_bench.sh perf /path/out/perf.jsonl PERFBENCH_WARMUP=60 PERFBENCH_FRAMES=180
```

- Creates a per-run `HOME` under `RUN_DIR` (default `/var/cache/orange-tmp/task285/bench-runs`)
  with `Saves/settings.celeste` = windowed, `WindowScale 2`, `VSync false` (and copies
  `MODSETTINGS_DIR/*.celeste` if given).
- Sets `HOME`, `DOTNET_ROOT`/`DOTNET_ROOT_X64` (task150 dotnet8), `DYLD_LIBRARY_PATH`,
  `PERFBENCH*`, runs `caffeinate -u -t 2`, launches `dotnet Celeste.dll` via
  `detach.py` (double fork + setsid, log to `<out>.log`), waits until the JSONL contains
  `"type":"done"`, the process exits, or `TIMEOUT` (default 1800 s) — on timeout it kills the
  process and appends `{"type":"timeout",...}`.
- `GAME_DIR` default: `$GAME_BASE/game-bench-sj` if present, else `game-bench`, else `game`
  (`GAME_BASE=/var/cache/orange-tmp/task285`).
- `EXTRA_MODS=Name1,Name2` copies those folders from `EXTRA_MODS_SRC`
  (default `$GAME_BASE/bench-extra-mods`) into `Mods/` and removes any other staged mod. That is
  how A/B is kept clean: the game copy is identical, only `Mods/MobilePerf` toggles.
- `THROTTLE=1` applies `taskpolicy -b -p <pid>` `THROTTLE_DELAY` s (default 2) after launch and
  records `throttle: "taskpolicy-b"` in meta; `MEM_LIMIT_MB=512` exports
  `DOTNET_GCHeapHardLimit=0x20000000` and records it in meta (`gcHeapHardLimit`, `memLimitMb`).

### Parallel shards

```bash
scripts/run_shards.sh <config-tag> <out.jsonl> <nshards> [KEY=VALUE ...]
# e.g. MAX_PARALLEL=6 scripts/run_shards.sh vanilla out/baseline.jsonl 6 PERFBENCH_FRAMES=180
```

- Probes the map list once (`PERFBENCH_LIST=1`, cached at `$GAME_BASE/bench-maplist.jsonl`,
  invalidated by filter/env hash, `REFRESH_MAPLIST=1` to force) to get N, then launches
  `nshards` processes with `PERFBENCH_START/END` slices (`MAX_PARALLEL` at a time, cap 8),
  each to `<out>.part<i>.jsonl`, then concatenates them into `<out>.jsonl`.
- Every shard has its own HOME, so saves/settings/modsettings never collide.

### Throttle ratio check

```bash
scripts/throttle_check.sh 5-Grandmaster/xplosives /path/out/throttle
```

Runs one map unthrottled and once with `taskpolicy -b`, prints `throttled/unthrottled` ratios for
update / Level.Update / render / Level.Render / total / frame / alloc.

### Summary

```bash
scripts/summarize.py <run.jsonl> [-o prefix]                  # single config
scripts/summarize.py <baseline.jsonl> <perf.jsonl> [-o prefix] # paired A/B
```

Merges shard files (rows keyed by SID, last ok row wins), prints an `OVERALL:` conclusion line
plus a markdown report, and with `-o prefix` writes `prefix.md` + `prefix.csv`. For A/B it
reports per metric (update, Level.Update, render, Level.Render, total=update+render, frame
interval, alloc/frame): baseline median, perf median, median Δ ms, median Δ%, sum-weighted Δ%,
top gains / regressions by Δ%, per-map table sorted by total Δ%, failures, and `modStats`
aggregates (e.g. MobilePerf culled/slept counters).

## Build & deploy

```bash
dotnet build src/PerfBench.csproj -c Release -p:CelesteRoot=<...>/Celeste.app/Contents/Resources
cp src/bin/Release/net8.0/PerfBench.dll bin/PerfBench.dll
mkdir -p <game>/Celeste.app/Contents/Resources/Mods/PerfBench/bin
cp everest.yaml <game>/Celeste.app/Contents/Resources/Mods/PerfBench/
cp bin/PerfBench.dll <game>/Celeste.app/Contents/Resources/Mods/PerfBench/bin/
```

(`everest.yaml` declares `DLL: bin/PerfBench.dll`; the mod has no settings.)

## Notes / gotchas

See `/Users/microblock/orange/workspace/task285/bench-notes.md` for measured results, the SJ
environment quirks (CollabUtils2 lazy loading, Everest `ErrorMessage` poisoning, per-map
`Sprites.xml` meta, lobbies/gyms) and throttle/memory findings.
