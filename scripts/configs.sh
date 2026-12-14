#!/bin/bash
# Preset definitions for scripts/run_config.sh.
# Sourced by run_config.sh; each preset sets the environment that run_bench.sh/run_shards.sh use:
#   EXTRA_MODS          staged mods copied into Mods/ for this run (pending EXTRA_MODS_SRC=bench-extra-mods)
#   MOBILEPERF_*        MobilePerf runtime feature overrides (see celeste-mobile-perf README)
#   THROTTLE=1          `taskpolicy -b` (background QoS) applied after launch
#   MEM_LIMIT_MB=<n>    DOTNET_GCHeapHardLimit=<n MB> (hex bytes) for the process
#
# Modifier suffixes on a preset name are handled in run_config.sh:
#   <preset>-throttled  -> THROTTLE=1
#   <preset>-<N>m       -> MEM_LIMIT_MB=N   (e.g. baseline-256m, perf-512m)

apply_preset() {
  local name="$1"
  case "$name" in
    # ---- no optimization mod ----
    baseline|vanilla)
      EXTRA_MODS=""
      ;;
    # ---- MobilePerf defaults (OffscreenRenderCull=1, OffscreenVisualSleep=1, SkipEmptyParticleUpdate=1) ----
    perf)
      EXTRA_MODS="MobilePerf"
      ;;
    perf-no-cull)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_OFFSCREENRENDERCULL=0
      ;;
    perf-no-sleep)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_OFFSCREENVISUALSLEEP=0
      ;;
    perf-no-cull-no-sleep)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_OFFSCREENRENDERCULL=0
      MOBILEPERF_OFFSCREENVISUALSLEEP=0
      ;;
    perf-no-particleskip)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_SKIPEMPTYPARTICLEUPDATE=0
      ;;
    # ---- MobilePerf + visual downgrades (all visually-changing toggles ON) ----
    perf-visual)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_DISABLEBLOOM=1
      MOBILEPERF_DISABLEGLITCH=1
      MOBILEPERF_DISABLEDISTORT=1
      MOBILEPERF_DISABLEDISPLACEMENT=1
      MOBILEPERF_DISABLELIGHTING=1
      MOBILEPERF_DISABLEPARTICLERENDER=1
      MOBILEPERF_DISABLESNOWRENDER=1
      MOBILEPERF_SKIPVISUALUPDATES=1
      ;;
    # ---- MobilePerf + "fancy" visual switches that keep the scene readable ----
    # (skip full-screen passes & particles that are mostly glare/noise, keep lighting)
    perf-ms-fancy|perf-fancy)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_DISABLEBLOOM=1
      MOBILEPERF_DISABLEGLITCH=1
      MOBILEPERF_DISABLEDISTORT=1
      MOBILEPERF_DISABLEDISPLACEMENT=1
      MOBILEPERF_DISABLEPARTICLERENDER=1
      MOBILEPERF_DISABLESNOWRENDER=1
      ;;
    # ---- MobilePerf present but disabled (sanity: should match baseline) ----
    perf-off)
      EXTRA_MODS="MobilePerf"
      MOBILEPERF_ENABLED=0
      ;;
    *)
      echo "run_config: unknown preset '$name' (see scripts/configs.sh)" >&2
      return 1
      ;;
  esac
  return 0
}
