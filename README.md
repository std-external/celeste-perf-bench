# celeste-perf-bench — PerfBench

An Everest mod + scripts that measure **per-frame cost of Celeste (Everest)** map by map, for
comparing "vanilla" vs "vanilla + optimization mod" (e.g. MobilePerf) on the whole
Strawberry Jam (草莓酱) map pack, optionally with MotionSmoothing, CPU throttling
(`taskpolicy -b`) and/or a managed-heap cap (`DOTNET_GCHeapHardLimit`).

```
src/PerfBenchModule.cs   the mod (driver + timing hooks + JSONL writer)
bin/PerfBench.dll        built DLL (deploy as Mods/PerfBench/bin/PerfBench.dll + everest.yaml)
scripts/run_config.sh    fixed entry: <round> <name> [KEY=VALUE...] (preset from configs.sh)
scripts/configs.sh       preset table (baseline, perf, perf-phone, perf-visual, abl-*, ms-*, ...)
scripts/run_shards.sh    split maps over N parallel game processes (one APFS-cloned game dir each) and merge JSONL
scripts/run_bench.sh     launch ONE game process (isolated HOME, settings, optional throttle/mem limit/mod staging)
scripts/rerun_missing.sh re-run maps missing/failed in an existing output, inheriting the run's env
scripts/summarize.py     merge JSONL, per-map stats, paired A/B comparison -> markdown + csv
scripts/noisecheck.py    same config twice -> per-metric ratio distribution (noise floor)
scripts/throttle_check.sh  same map unthrottled vs `taskpolicy -b`: prints slow-down ratio
scripts/bench_procs.py   list/kill game processes by game dir (used by cleanup/run_bench/run_shards)
scripts/cleanup.sh       kill leftover benchmark game processes (only game-bench* dirs)
scripts/detach.py        double-fork+setsid launcher used by run_bench.sh
```

## Storage / paths

- `GAME_BASE` defaults to `/Users/microblock/orange/work285` (persistent; NOT
  `/var/cache/orange-tmp`, which the harness LRU-cleans at ~10 GB and once wiped the game copies):
  - `game-bench-sj` — template: SJ + 55 dependency mods + PerfBench (no MobilePerf)
  - `game-bench-sj-shard0..N` — APFS clones of the template, one per shard (several Everest
    processes cannot share a game dir: boot renames `Resources/log.txt`, writes `Mods/Cache`)
  - `game-bench-sj-ms` — template + MotionSmoothing 1.8.9 (for the `ms-*` presets)
  - `bench-extra-mods/MobilePerf` — staged into `Mods/MobilePerf` by `EXTRA_MODS=MobilePerf`
    (Mods/Cache/MobilePerf* is cleared on every staging; stale cache after a DLL swap crashes)
  - `bench-runs/` — per-process HOME (`Saves/settings.celeste` windowed + VSync off), logs
- Results: `/Users/microblock/orange/workspace/task285/bench-results/<round>/<name>.jsonl`
  (+ `<name>.env.txt` with the behaviour-relevant env, `.partN.jsonl`, `.log`).
- Reports: `/Users/microblock/orange/workspace/task285/report/`.

## Quick start

```bash
cd /Users/microblock/orange/workspace/celeste-perf-bench

# one config over the 116 formal SJ maps (2 shards, 240 frames, 60 warm-up), then auto-summary
scripts/run_config.sh r5 baseline
scripts/run_config.sh r5 perf                 # EXTRA_MODS=MobilePerf
scripts/run_config.sh r5 perf-phone           # + MOBILEPERF_PHONEPRESET=1
scripts/run_config.sh r5 perf-visual          # all visual downgrades on

# lobbies (6 maps) / gyms (6 maps): <group>-<preset> prefix, select with PERFBENCH_MAPS
LOB=StrawberryJam2021/0-Lobbies/0-Prologue,StrawberryJam2021/0-Lobbies/1-Beginner,...
scripts/run_config.sh r5 lobbies-baseline SHARDS=2 PERFBENCH_SKIP= "PERFBENCH_MAPS=$LOB"

# MotionSmoothing scenario (GAME_DIR = MS template), 22-map subset, 60 Hz cap
GAME_DIR=/Users/microblock/orange/work285/game-bench-sj-ms \
  scripts/run_config.sh r5 ms-fancy120-perf-tame SHARDS=2 PERFBENCH_UNLOCK_FPS=0 \
  PERFBENCH_FRAMES=120 PERFBENCH_WARMUP=60 PERFBENCH_SKIP= "PERFBENCH_MAPS=$SUBSET22" \
  MOBILEPERF_PHONEPRESET=0 MOBILEPERF_TAMEMOTIONSMOOTHINGFANCY=1 MOBILEPERF_TAMEMOTIONSMOOTHINGFRAMERATE=1

# A/B report (paired, per-map, top gains/regressions, modStats, failures)
scripts/summarize.py r5/baseline.jsonl r5/perf-phone.jsonl -o ../task285/report/r5-baseline-vs-perf-phone

# noise floor / throttle ratio
scripts/noisecheck.py r4/baseline.jsonl r4/noisecheck-baseline-b.jsonl
scripts/throttle_check.sh "0-Lobbies/4-Expert" /tmp/throttle-auto PERFBENCH_FRAMES=240 PERFBENCH_SKIP=
```

`run_config.sh` defaults: `SHARDS=3` (override; for formal A/B use the same shard count on both
sides, 2 used for r4/r5), `PERFBENCH_FRAMES=240`, `PERFBENCH_WARMUP=60`,
`PERFBENCH_LEVELSET=StrawberryJam2021`, skip `0-Gyms,0-Lobbies` (116 formal maps),
`TIMEOUT=400` (1800 for throttled). Every `KEY=VALUE` argument is exported to the game, so
`MOBILEPERF_*=1`, `PERFBENCH_*=...`, `EXTRA_MODS=`, `THROTTLE=1`, `MEM_LIMIT_MB=N` all work.
Name modifiers: `<name>-throttled` → `THROTTLE=1`; `<name>-<N>m` → `MEM_LIMIT_MB=N`
(e.g. `baseline-768m`). `PRESET_OVERRIDE=<preset>` runs `<preset>` under a different output name
(used for the two `noisecheck-baseline-a/b` runs).

## Presets (scripts/configs.sh)

| preset | EXTRA_MODS | env / meaning |
|---|---|---|
| `baseline` | – | vanilla + SJ mod set |
| `perf` | MobilePerf | MobilePerf defaults (cull, sleep, skip-empty passes, HUD fast path) |
| `perf-phone` | MobilePerf | `MOBILEPERF_PHONEPRESET=1` (bloom/glitch/distort/displacement off + tame MS) |
| `perf-visual` | MobilePerf | every visual downgrade on: bloom/glitch/distort/displacement/lighting/particles/snow/skipVisualUpdates |
| `perf-no-cull` / `perf-no-sleep` / `perf-no-cull-no-sleep` | MobilePerf | carve out the cull/sleep switches (hook overhead test) |
| `perf-fancy` / `perf-off` | MobilePerf | partial visual off / `MOBILEPERF_ENABLED=0` |
| `abl-bloom` / `abl-lighting` / `abl-particles` / `abl-glitchdistort` | MobilePerf | single-toggle ablations on top of perf |
| `ms-fancy120-baseline` | – | MS default Fancy@120 (needs `GAME_DIR=game-bench-sj-ms`) |
| `ms-fancy120-perf` / `ms-fancy120-perf-tame` | MobilePerf (+ tame env) | MS + MobilePerf / + tame switches |
| `ms-off-baseline` / `ms-fast60-baseline` / `ms-fast120-baseline` | – | MS disabled / Fast@60 / Fast@120 via `modsettings-MotionSmoothing.celeste` |

`<group>-<preset>` works for any prefix (`lobbies-perf`, `gyms-baseline`, `s1-lobbies-perf`); the
prefix only names the output file.

## What the mod measures

Env-driven; inert unless `PERFBENCH=1`.

1. On the main menu (`OuiMainMenu.ctor`) waits 30 frames, sets `IsFixedTimeStep = false`
   (unless `PERFBENCH_UNLOCK_FPS=0`; unlocked so frameMs is the real CPU frame time), creates an
   empty save if none, enumerates `AreaData.Areas` whose `LevelSet` equals/prefix-matches
   `PERFBENCH_LEVELSET` (Everest derives `LevelSet` from the SID prefix before the last `/`, so
   SJ maps are `StrawberryJam2021/0-Gyms`, `.../5-Grandmaster`, ... — prefix match finds all 128),
   sorted by SID, filtered by `PERFBENCH_MAPS` / `PERFBENCH_SKIP` (full SID, after-slash part, or
   a `/<segment>/` group like `0-Gyms`), sliced `[PERFBENCH_START, PERFBENCH_END)`.
2. Per map: constructs `LevelLoader(new Session(new AreaKey(areaId)))` **before** `Engine.Update`
   (switching scene after Update draws the old Level against the new map's global GFX and throws),
   waits for `Engine.Scene is Level` (loadMs), waits intro transition/wipe end or 4 s (settleMs),
   `PERFBENCH_WARMUP` frames, then measures `PERFBENCH_FRAMES` frames.
3. Per frame (MonoMod `On.` hooks):
   - wall: `updateMs` = `Engine.Update`, `levelUpdateMs` = `Level.Update`, `renderMs` =
     `Engine.RenderCore`, `levelRenderMs` = `Level.Render`, `frameMs` = interval between
     consecutive `Engine.Update` starts (real fps = 1000/mean(frameMs));
   - CPU: same four regions timed with `clock_gettime(CLOCK_PROCESS_CPUTIME_ID)` (ns → ms).
     **Primary metrics** because they are unaffected by preemption by other processes/shards.
     (`CLOCK_THREAD_CPUTIME_ID` is broken under Rosetta 2 — measured 14 ms for 580 ms of busy
     work — hence the process clock, which sums all threads of the game process.)
   - allocation: `GC.GetAllocatedBytesForCurrentThread()` delta on the main thread;
   - per map: gc0/1/2 deltas, `heapMB`, entity/component counts, room, loadMs/settleMs, and when a
     loaded module exposes static counters (probed: `<namespace>.Stats|ModStats|Counters` public
     static fields/properties or `GetStatsJson()`), the **window delta** of those counters as
     `modStats` (e.g. MobilePerf `TotalDrawsCulled/TotalDrawsKept/TotalEntitiesSlept/...`).
4. JSONL rows: `{"type":"meta"}` (mods+versions, frames/warmup, fixedTimeStep/vsync, runtime,
   `cpuClock`, `gcHeapHardLimit`, `throttle`, `modenv`, full map list), `{"type":"map"}` (status,
   error, `stats` median/mean/p90 for wall+CPU, raw per-frame arrays, alloc, gc, heap, entities,
   loadMs, modStats), `{"type":"done"}`, then `Environment.Exit(0)`.
5. Fault tolerance: exceptions in `Engine.Update`/`RenderCore`/driver, load timeouts, and
   Everest's load-failure redirect to `LevelEnter` are caught → map row `status:"error" |
   "load_error" | "load_timeout" | "left_level"` and continue. Everest's static
   `patch_LevelEnter.ErrorMessage` is cleared before each map (it otherwise poisons all later
   loads). A hung game is killed after `TIMEOUT` (run_bench records a `timeout` row).

### Environment variables (mod)

| variable | default | meaning |
|---|---|---|
| `PERFBENCH=1` | off | enable the driver |
| `PERFBENCH_OUT` | `/tmp/perfbench.jsonl` | JSONL output (append) |
| `PERFBENCH_TAG` | `""` | label copied into records |
| `PERFBENCH_LEVELSET` | `StrawberryJam2021` | level-set prefix filter (`""` = all areas) |
| `PERFBENCH_MAPS` / `PERFBENCH_SKIP` | – | comma selectors (`StrawberryJam2021/5-Grandmaster/xplosives`, `5-Grandmaster/xplosives`, `0-Lobbies`, `xplosives`) |
| `PERFBENCH_START` / `PERFBENCH_END` | `0` / end | slice of the filtered+sorted list |
| `PERFBENCH_WARMUP` / `PERFBENCH_FRAMES` | `60` / `180` | warm-up / measured frames (r4/r5 used 60/240) |
| `PERFBENCH_LOAD_TIMEOUT_MS` / `PERFBENCH_SETTLE_TIMEOUT_MS` | `15000` / `4000` | per-map timeouts |
| `PERFBENCH_UNLOCK_FPS=0` | unlocked | keep 60 Hz `IsFixedTimeStep` (used for MS runs) |
| `PERFBENCH_RAW=0` | raw on | omit per-frame arrays |
| `PERFBENCH_LIST=1` | off | write only meta + done (map-list probe) |
| `PERFBENCH_ENVNOTES` | set by scripts | string stored in meta `modenv` |
| `PERFBENCH_STATS_TYPE` | `MobilePerf` | module-name hint for the modStat probe |

### Script environment knobs

`run_config.sh`: `SHARDS`, `BENCH_RESULTS`, `GAME_BASE`/`WORK_ROOT`, `GAME_DIR`, `SKIP_SELECTORS`
(default `0-Gyms,0-Lobbies`), `PERFBENCH_MAPS`, `ALLOW_CONCURRENT=1`, `PRESET_OVERRIDE`.
`run_bench.sh`: `GAME_DIR`, `RUN_DIR`, `TIMEOUT`, `THROTTLE=1` (+`THROTTLE_DELAY`), `MEM_LIMIT_MB`,
`EXTRA_MODS`, `EXTRA_MODS_SRC`, `MODSETTINGS_DIR`, `EXIT_GRACE`, `BENCH_DRY=1`.
`run_shards.sh`: `MAX_PARALLEL` (cap 8), `NMAPS`, `MAPLIST_JSON`, `REFRESH_MAPLIST=1`,
`CLONE_SHARDS=0`, `REFRESH_SHARDS=1`, `CLEANUP=0`, `BENCH_PROC_PATTERN`.

## Measurement methodology / caveats

- **Use CPU-time metrics** (`updateCpuMedian/Mean`, `renderCpuMedian/Mean`, `totalCpuMedian/Mean`,
  `cpuMsPerSec`) for A/B; wall metrics behave the same on aggregate but are noisier per map.
- **Shard count matters**: 1-shard baseline single-frame CPU is ~27% lower than 2-shard (2 games
  share GPU/WindowServer), 5-shard ~1.7x. Always compare A/B at the same shard count; use 1-shard
  numbers for "absolute" values. r4/r5 formal A/B = 2 shards.
- **Noise floor** (r4 `noisecheck.py`, same baseline twice, 2 shards): per-map |Δ%| median ≈3%
  for renderCPU/totalCPU, ≈5% for updateCPU; aggregate (sum/median over 116 maps) ≈ ±0.5%.
  So ≥1% aggregate differences are meaningful; per-map ranking is only directional for the top
  images. (r3's 5-shard runs had ~10–15% wander and were discarded as A/B evidence.)
- **Time-normalised metrics** (injected by summarize.py): `fps = 1000·frames/ΣframeMs`,
  `cpuMsPerSec = (ΣupdateCpuMs + ΣrenderCpuMs) / (ΣframeMs/1000)` — compare those across configs
  that change the frame rate (e.g. MotionSmoothing).
- **Throttling**: `THROTTLE=1` applies `taskpolicy -b` to every process of the run's game dir
  (and re-checks while booting, because the dotnet host re-execs the applet). Effect on this
  machine is modest (≈1.1–1.16x slower for the game in the single-process check; background QoS
  moves it to E-cores, and with 2 throttled shards one loaded map once stalled for minutes —
  throttled runs use 1 shard).
- **Memory cap**: `DOTNET_GCHeapHardLimit` = 256 MB / 512 MB: game crashes at boot with
  `OutOfMemoryException` (VirtualTexture static ctor); 768 MB boots and lists maps but most maps
  fail to load (heap baseline ≈ 900 MB); 1024 MB+ works. Conclusion: a hard heap cap below
  ~1 GB is not viable for this mod set.
- `taskpolicy -b`, `running 2 shards vs 1`, `env notes` are all recorded in every JSONL meta row
  (`throttle`, `memLimitMb`, `modenv`, `cpuClock`).
- **SJ mod-set quirks**: CollabUtils2 lazy-loading writes `Mods/Cache/CollabUtils2/*.texturecache.txt`
  (first visit to a map slower); per-map `Sprites.xml` meta; lobbies/gyms run fine via direct
  `LevelLoader` (all 128 maps load, including ZZ-HeartSide); a map that fails loading redirects to
  the `LevelEnter` error card which must be cleared per map.

## Where the data is

`/Users/microblock/orange/workspace/task285/bench-results/{r2,r3,r4,r5}/...jsonl` and
`/Users/microblock/orange/workspace/task285/report/`:

- `r2-ab.md` — first MobilePerf round-2 A/B (116 maps): allocation regression +470% etc.
- `r3-*.md` — round-4 DLL (zero-alloc) on 116 maps + variants (5-shard era; noisy per-map).
- `r4-*.md` — CPU-time era, 2 shards, 240/60: baseline vs perf / perf-no-cull-no-sleep /
  perf-visual / perf-no-cull / perf-no-sleep, lobbies, gyms, ms-*, abl-*, noisecheck,
  throttle-check.
- `r4-s1-*.md` — 1-shard clean A/B (baseline vs perf, perf-visual, lobbies).
- `r5-*.md` — final MobilePerf round 9: baseline vs perf / perf-phone / perf-visual, lobbies,
  MS tame.
- `FINAL-SUMMARY.md` — one-page number sheet over all rounds.

## Build & deploy

```bash
dotnet build src/PerfBench.csproj -c Release -p:CelesteRoot=/Users/microblock/orange/work285/game-bench-sj/Celeste.app/Contents/Resources
cp src/bin/Release/net8.0/PerfBench.dll bin/PerfBench.dll
for d in game-bench-sj game-bench-sj-shard0 game-bench-sj-shard1 game-bench-sj-ms; do
  r=/Users/microblock/orange/work285/$d/Celeste.app/Contents/Resources
  cp bin/PerfBench.dll $r/Mods/PerfBench/bin/PerfBench.dll; rm -f $r/Mods/Cache/PerfBench.*
done
```
