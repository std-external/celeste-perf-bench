using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Celeste;
using Celeste.Mod;
using Microsoft.Xna.Framework;
using Monocle;

namespace Celeste.Mod.PerfBench;

internal static class Log {
    internal static void Write(string msg) => Console.WriteLine("[PerfBench] " + msg);
}

/// <summary>CPU-time clock (clock_gettime(CLOCK_PROCESS_CPUTIME_ID)), in ns.
/// Unlike wall-clock Stopwatch it ignores preemption, scheduler noise and time spent waiting on
/// other processes (other shards, other agents' builds), which is what makes it a stable metric
/// for per-frame cost. NOTE: CLOCK_THREAD_CPUTIME_ID is broken under Rosetta 2 (tested: 14ms
/// reported for 580ms of busy work), so the process-wide clock is used instead; it is summed over
/// all threads of this game process (main thread + GC/audio/etc).</summary>
internal static class CpuClock {
    private const int CLOCK_PROCESS_CPUTIME_ID = 12;

    [StructLayout(LayoutKind.Sequential)]
    private struct Timespec {
        public long tv_sec;
        public long tv_nsec;
    }

    [DllImport("libc", SetLastError = true)]
    private static extern int clock_gettime(int clkId, out Timespec tp);

    internal static bool Available = true;

    internal static long NowNs() {
        if (!Available) return 0;
        try {
            if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, out Timespec ts) == 0)
                return ts.tv_sec * 1_000_000_000L + ts.tv_nsec;
        } catch {
            Available = false;
        }
        return 0;
    }
}

public class PerfBenchModule : EverestModule {
    public static PerfBenchModule Instance { get; private set; }

    public override Type SettingsType => typeof(PerfBenchSettings);

    public PerfBenchModule() {
        Instance = this;
    }

    public override void Load() {
        Cfg.Load();
        On.Celeste.OuiMainMenu.ctor += HookOuiMainMenuCtor;
        On.Monocle.Engine.Update += HookEngineUpdate;
        On.Monocle.Engine.RenderCore += HookEngineRenderCore;
        On.Celeste.Level.Update += HookLevelUpdate;
        On.Celeste.Level.Render += HookLevelRender;
        Log.Write("module loaded enabled=" + Cfg.Enabled);
    }

    public override void Unload() {
        On.Celeste.OuiMainMenu.ctor -= HookOuiMainMenuCtor;
        On.Monocle.Engine.Update -= HookEngineUpdate;
        On.Monocle.Engine.RenderCore -= HookEngineRenderCore;
        On.Celeste.Level.Update -= HookLevelUpdate;
        On.Celeste.Level.Render -= HookLevelRender;
        Log.Write("module unloaded");
    }

    private static void HookOuiMainMenuCtor(On.Celeste.OuiMainMenu.orig_ctor orig, OuiMainMenu self) {
        orig(self);
        if (!Cfg.Enabled || Driver.Started) return;
        Driver.Started = true;
        self.Add(new StarterComponent());
    }

    // ---- timing hooks -------------------------------------------------------

    private static readonly Stopwatch swUpdate = new();
    private static readonly Stopwatch swRender = new();
    private static readonly Stopwatch swLevelUpdate = new();
    private static readonly Stopwatch swLevelRender = new();

    private static long frameStartTs;
    private static long prevAlloc;
    private static bool frameOpen;
    private static double curUpdate, curRender, curLevelUpdate, curLevelRender;
    private static double curUpdateCpu, curRenderCpu, curLevelUpdateCpu, curLevelRenderCpu;

    private static void HookEngineUpdate(On.Monocle.Engine.orig_Update orig, Engine self, GameTime gameTime) {
        if (!Cfg.Enabled) {
            orig(self, gameTime);
            return;
        }
        long now = Stopwatch.GetTimestamp();
        long allocNow = GC.GetAllocatedBytesForCurrentThread();
        try {
            if (frameOpen) {
                double interval = (now - frameStartTs) * 1000.0 / Stopwatch.Frequency;
                long alloc = allocNow - prevAlloc;
                Driver.FinishFrame(curUpdate, curRender, curLevelUpdate, curLevelRender, interval, alloc,
                                   curUpdateCpu, curRenderCpu, curLevelUpdateCpu, curLevelRenderCpu);
            }
            frameStartTs = now;
            prevAlloc = allocNow;
            frameOpen = true;
            curUpdate = curRender = curLevelUpdate = curLevelRender = 0;
            curUpdateCpu = curRenderCpu = curLevelUpdateCpu = curLevelRenderCpu = 0;
            try {
                Driver.PreUpdate();
            } catch (Exception e) {
                Driver.OnException("driver-pre", e);
            }
            long cpu0 = CpuClock.NowNs();
            swUpdate.Restart();
            try {
                orig(self, gameTime);
            } catch (Exception e) {
                Driver.OnException("update", e);
            }
            swUpdate.Stop();
            long cpu1 = CpuClock.NowNs();
            curUpdate = swUpdate.Elapsed.TotalMilliseconds;
            curUpdateCpu = Math.Max(0, cpu1 - cpu0) / 1e6;
        } catch (Exception e) {
            Driver.OnException("hook-update", e);
        }
        try {
            Driver.Tick();
        } catch (Exception e) {
            Driver.OnException("driver", e);
        }
    }

    private static void HookEngineRenderCore(On.Monocle.Engine.orig_RenderCore orig, Engine self) {
        if (!Cfg.Enabled) {
            orig(self);
            return;
        }
        long cpu0 = CpuClock.NowNs();
        swRender.Restart();
        try {
            orig(self);
        } catch (Exception e) {
            Driver.OnException("render", e);
        }
        swRender.Stop();
        long cpu1 = CpuClock.NowNs();
        curRender += swRender.Elapsed.TotalMilliseconds;
        curRenderCpu += Math.Max(0, cpu1 - cpu0) / 1e6;
    }

    private static void HookLevelUpdate(On.Celeste.Level.orig_Update orig, Level self) {
        if (!Cfg.Enabled) {
            orig(self);
            return;
        }
        long cpu0 = CpuClock.NowNs();
        swLevelUpdate.Restart();
        orig(self);
        swLevelUpdate.Stop();
        long cpu1 = CpuClock.NowNs();
        curLevelUpdate += swLevelUpdate.Elapsed.TotalMilliseconds;
        curLevelUpdateCpu += Math.Max(0, cpu1 - cpu0) / 1e6;
    }

    private static void HookLevelRender(On.Celeste.Level.orig_Render orig, Level self) {
        if (!Cfg.Enabled) {
            orig(self);
            return;
        }
        long cpu0 = CpuClock.NowNs();
        swLevelRender.Restart();
        orig(self);
        swLevelRender.Stop();
        long cpu1 = CpuClock.NowNs();
        curLevelRender += swLevelRender.Elapsed.TotalMilliseconds;
        curLevelRenderCpu += Math.Max(0, cpu1 - cpu0) / 1e6;
    }
}

public class PerfBenchSettings : EverestModuleSettings {
}

internal sealed class StarterComponent : Component {
    private int frames;

    public StarterComponent() : base(true, false) {
    }

    public override void Update() {
        base.Update();
        frames++;
        if (frames < 30) return;
        RemoveSelf();
        Driver.Begin();
    }
}

internal static class Cfg {
    internal static bool Enabled;
    internal static string OutPath = "/tmp/perfbench.jsonl";
    internal static string Tag = "";
    internal static string LevelSet = "StrawberryJam2021";
    internal static string[] Maps;
    internal static string[] Skip;
    internal static int Start = 0;
    internal static int End = -1; // exclusive; -1 = until end
    internal static int Warmup = 60;
    internal static int Frames = 180;
    internal static int SettleTimeoutMs = 4000;
    internal static int LoadTimeoutMs = 15000;
    internal static bool UnlockFps = true;
    internal static bool Exit = true;
    internal static bool ListOnly;
    internal static bool RawSamples = true;

    private static bool loaded;

    internal static void Load() {
        if (loaded) return;
        loaded = true;
        Enabled = Get("PERFBENCH") == "1";
        OutPath = Get("PERFBENCH_OUT") ?? OutPath;
        Tag = Get("PERFBENCH_TAG") ?? "";
        LevelSet = Get("PERFBENCH_LEVELSET") ?? LevelSet;
        Maps = SplitList(Get("PERFBENCH_MAPS"));
        Skip = SplitList(Get("PERFBENCH_SKIP"));
        Int("PERFBENCH_START", ref Start);
        End = -1;
        if (int.TryParse(Get("PERFBENCH_END"), out int e)) End = e;
        Int("PERFBENCH_WARMUP", ref Warmup);
        Int("PERFBENCH_FRAMES", ref Frames);
        Int("PERFBENCH_SETTLE_TIMEOUT_MS", ref SettleTimeoutMs);
        Int("PERFBENCH_LOAD_TIMEOUT_MS", ref LoadTimeoutMs);
        if (Get("PERFBENCH_UNLOCK_FPS") == "0") UnlockFps = false;
        if (Get("PERFBENCH_EXIT") == "0") Exit = false;
        if (Get("PERFBENCH_RAW") == "0") RawSamples = false;
        ListOnly = Get("PERFBENCH_LIST") == "1";
        if (Warmup < 0) Warmup = 0;
        if (Frames < 1) Frames = 1;
        Start = Math.Max(0, Start);
        Log.Write($"cfg enabled={Enabled} out={OutPath} tag={Tag} levelSet={LevelSet} warmup={Warmup} frames={Frames} start={Start} end={End} unlockFps={UnlockFps} list={ListOnly} maps={(Maps == null ? 0 : Maps.Length)} skip={(Skip == null ? 0 : Skip.Length)}");
    }

    private static string Get(string name) {
        string v = Environment.GetEnvironmentVariable(name);
        return string.IsNullOrEmpty(v) ? null : v;
    }

    private static string[] SplitList(string v) {
        if (v == null) return null;
        return v.Split(new[] { ',', ';' }, StringSplitOptions.RemoveEmptyEntries).Select(s => s.Trim()).Where(s => s.Length > 0).ToArray();
    }

    private static void Int(string name, ref int target) {
        if (int.TryParse(Get(name), out int v)) target = v;
    }
}

internal sealed class MapInfo {
    public int Index;      // position in the full (filtered, sorted) list
    public int AreaId;
    public string Sid;
    public string LevelSet;
    public string Name;
}

internal static class Driver {
    internal static bool Started;

    private enum State { Idle, NextMap, Loading, Settling, Warmup, Measure, Done }

    private static State state = State.Idle;
    private static readonly Stopwatch clock = Stopwatch.StartNew();
    private static List<MapInfo> allMaps;
    private static List<MapInfo> runMaps;
    private static int pos;
    private static MapInfo cur;
    private static StreamWriter writer;
    private static string outPath;
    private static bool fixedTimeStepSet;
    private static bool fixedTimeStepAfter;
    private static bool vsyncState;

    // map state
    private static Level curLevel;
    private static long stateTs;
    private static long tLoadStart;
    private static double loadMs, settleMs;
    private static int settleFrames;
    private static int warmupLeft;
    private static int globalFrameCount;
    private static bool mapInProgress;

    // measure state
    private static bool measuring;
    private static int slot;
    private static int framesWanted;
    private static double[] arrUpdate, arrRender, arrLevelUpdate, arrLevelRender, arrFrame, arrTotal;
    private static double[] arrUpdateCpu, arrRenderCpu, arrLevelUpdateCpu, arrLevelRenderCpu, arrTotalCpu;
    private static long allocTotal;
    private static int gc0Base, gc1Base, gc2Base;
    private static long measureStartTs;
    private static long measureStartAlloc;
    private static string leftReason = "";
    private static Dictionary<string, double> modStatsStart;
    private static bool stopRequested;
    private static string stopStatus = "";
    private static string stopError = "";
    private static int okCount, errCount;
    private static bool writingRow;

    internal static void Begin() {
        if (state != State.Idle) return;
        try {
            outPath = Cfg.OutPath;
            string dir = Path.GetDirectoryName(Path.GetFullPath(outPath));
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            writer = new StreamWriter(new FileStream(outPath, FileMode.Append, FileAccess.Write, FileShare.Read), new UTF8Encoding(false)) { AutoFlush = true };

            if (Cfg.UnlockFps) {
                var game = (Game) Engine.Instance;
                game.IsFixedTimeStep = false;
                fixedTimeStepSet = true;
                fixedTimeStepAfter = game.IsFixedTimeStep;
            } else {
                fixedTimeStepAfter = ((Game) Engine.Instance).IsFixedTimeStep;
            }
            try {
                vsyncState = Engine.Graphics.SynchronizeWithVerticalRetrace;
            } catch {
                vsyncState = false;
            }

            allMaps = BuildMapList();
            // slice
            int start = Math.Min(Cfg.Start, allMaps.Count);
            int end = Cfg.End < 0 ? allMaps.Count : Math.Min(Cfg.End, allMaps.Count);
            if (end < start) end = start;
            runMaps = allMaps.GetRange(start, end - start);
            pos = 0;
            framesWanted = Cfg.Frames;
            WriteMeta(start, end);
            Log.Write($"begin: {runMaps.Count} maps (of {allMaps.Count}), slice [{start},{end}) fixedTimeStep={fixedTimeStepAfter} vsync={vsyncState}");
            if (Cfg.ListOnly) {
                FinishAll(true);
                return;
            }
            state = State.NextMap;
            stateTs = Stopwatch.GetTimestamp();
        } catch (Exception e) {
            Log.Write("Begin failed: " + e);
            FatalOut("begin: " + e);
        }
    }

    private static List<MapInfo> BuildMapList() {
        var list = new List<MapInfo>();
        var areas = AreaData.Areas;
        if (areas == null) return list;
        // prewarm Everest's non-thread-safe AreaKey.LevelSet cache on the main thread
        for (int i = 0; i < areas.Count; i++) {
            var d = areas[i];
            if (d == null) continue;
            try {
                _ = d.LevelSet;
                _ = new AreaKey(d.ID).LevelSet;
            } catch {
            }
        }
        Log.Write($"areas={areas.Count} levelSetFilter='{Cfg.LevelSet}'");
        for (int i = 0; i < areas.Count; i++) {
            var d = areas[i];
            if (d == null || string.IsNullOrEmpty(d.SID)) continue;
            string ls = d.LevelSet ?? "";
            if (!string.IsNullOrEmpty(Cfg.LevelSet) && !LevelSetMatches(ls, Cfg.LevelSet)) continue;
            list.Add(new MapInfo { AreaId = d.ID, Sid = d.SID, LevelSet = ls, Name = d.Name });
        }
        list.Sort((a, b) => {
            int c = string.CompareOrdinal(a.Sid, b.Sid);
            return c != 0 ? c : a.AreaId.CompareTo(b.AreaId);
        });
        for (int i = 0; i < list.Count; i++) list[i].Index = i;

        Log.Write("candidates=" + list.Count + " mapsSel=[" + (Cfg.Maps == null ? "" : string.Join("|", Cfg.Maps)) + "] skipSel=[" + (Cfg.Skip == null ? "" : string.Join("|", Cfg.Skip)) + "]");
        if (Cfg.Maps != null && Cfg.Maps.Length > 0) {
            list = list.Where(m => Matches(m.Sid, Cfg.Maps)).ToList();
        }
        if (Cfg.Skip != null && Cfg.Skip.Length > 0) {
            list = list.Where(m => !Matches(m.Sid, Cfg.Skip)).ToList();
        }
        for (int i = 0; i < list.Count; i++) list[i].Index = i;
        return list;
    }

    // Everest derives AreaData.LevelSet from the SID prefix before the last slash, so a mod's maps
    // can span several "level sets" ("StrawberryJam2021/0-Gyms", "StrawberryJam2021/5-Grandmaster", ...).
    // Treat a configured level set as a prefix: exact match or "<levelSet>/...".
    private static bool LevelSetMatches(string areaLevelSet, string wanted) {
        if (string.Equals(areaLevelSet, wanted, StringComparison.Ordinal)) return true;
        return areaLevelSet.StartsWith(wanted + "/", StringComparison.Ordinal);
    }

    // A map selector matches if it equals the full SID ("StrawberryJam2021/1-ForestPath"), the part
    // after the level-set slash ("1-ForestPath"), or a trailing part of the SID ("ForestPath").
    private static bool Matches(string sid, string[] selectors) {
        foreach (string sel in selectors) {
            if (string.IsNullOrEmpty(sel)) continue;
            if (string.Equals(sid, sel, StringComparison.OrdinalIgnoreCase)) return true;
            if (sid.EndsWith("/" + sel, StringComparison.OrdinalIgnoreCase)) return true;
            // level-set folder prefix, e.g. "0-Gyms" or "4-Expert" excludes a whole difficulty group
            if (sid.IndexOf("/" + sel + "/", StringComparison.OrdinalIgnoreCase) >= 0) return true;
            int idx = sid.IndexOf('/');
            if (idx >= 0 && string.Equals(sid.Substring(idx + 1), sel, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    // ---- frame accounting (called from hooks) -------------------------------

    internal static void FinishFrame(double update, double render, double levelUpdate, double levelRender, double interval, long alloc,
                                     double updateCpu, double renderCpu, double levelUpdateCpu, double levelRenderCpu) {
        if (!measuring || writingRow) return;
        if (slot < 0 || slot >= framesWanted) return;
        arrUpdate[slot] = update;
        arrRender[slot] = render;
        arrLevelUpdate[slot] = levelUpdate;
        arrLevelRender[slot] = levelRender;
        arrFrame[slot] = interval;
        arrTotal[slot] = update + render;
        arrUpdateCpu[slot] = updateCpu;
        arrRenderCpu[slot] = renderCpu;
        arrLevelUpdateCpu[slot] = levelUpdateCpu;
        arrLevelRenderCpu[slot] = levelRenderCpu;
        arrTotalCpu[slot] = updateCpu + renderCpu;
        allocTotal += alloc;
        slot++;
    }

    private static void BeginMeasure() {
        framesWanted = Cfg.Frames;
        arrUpdate = new double[framesWanted];
        arrRender = new double[framesWanted];
        arrLevelUpdate = new double[framesWanted];
        arrLevelRender = new double[framesWanted];
        arrFrame = new double[framesWanted];
        arrTotal = new double[framesWanted];
        arrUpdateCpu = new double[framesWanted];
        arrRenderCpu = new double[framesWanted];
        arrLevelUpdateCpu = new double[framesWanted];
        arrLevelRenderCpu = new double[framesWanted];
        arrTotalCpu = new double[framesWanted];
        allocTotal = 0;
        slot = 0;
        gc0Base = GC.CollectionCount(0);
        gc1Base = GC.CollectionCount(1);
        gc2Base = GC.CollectionCount(2);
        measureStartTs = Stopwatch.GetTimestamp();
        measureStartAlloc = GC.GetTotalAllocatedBytes(false);
        modStatsStart = ModStats.Snapshot();
        measuring = true;
        Log.Write($"measure start sid={cur.Sid} room={(curLevel?.Session?.Level ?? "?")}");
    }

    // ---- state machine (called after Engine.Update) -------------------------

    // Runs BEFORE Engine.Update: the next map's LevelLoader is constructed here (its ctor rebuilds
    // GFX.SpriteBank/autotilers for the new map), so that the scene switch happens in this same
    // Engine.Update before Draw -- otherwise the old Level is drawn once against the new map's
    // global GFX state and throws (e.g. LightingRenderer.BeforeRender IndexOutOfRange).
    internal static void PreUpdate() {
        if (state != State.NextMap) return;
        if (pos >= runMaps.Count) {
            FinishAll(false);
            return;
        }
        cur = runMaps[pos];
        ResetMapState();
        if (SaveData.Instance == null) {
            SaveData.Start(new SaveData(), 0);
            Log.Write("created an empty save file");
        }
        ResetLevelEnterError();
        var key = new AreaKey(cur.AreaId);
        long now = Stopwatch.GetTimestamp();
        tLoadStart = now;
        stateTs = now;
        Engine.Scene = new LevelLoader(new Session(key), Vector2.One);
        state = State.Loading;
        mapInProgress = true;
        Log.Write($"load[{pos}/{runMaps.Count}] {cur.Sid} areaId={cur.AreaId}");
    }

    internal static void Tick() {
        if (state == State.Idle || state == State.Done) return;
        long now = Stopwatch.GetTimestamp();
        double elapsedMs = (now - stateTs) * 1000.0 / Stopwatch.Frequency;
        switch (state) {
            case State.NextMap:
                break;
            case State.Loading: {
                Scene sc = Engine.Scene;
                if (sc is Level lv && lv.Session != null && lv.Session.Area.ID == cur.AreaId) {
                    curLevel = lv;
                    loadMs = elapsedMs;
                    stateTs = now;
                    settleFrames = 0;
                    state = State.Settling;
                } else if (sc is LevelEnter || IsCrashScene(sc)) {
                    // Everest's load-failure path redirects to the LevelEnter error postcard / crash screen
                    StopRequested("load_error", "map failed to load (scene=" + SceneName() + " after " + (int) elapsedMs + "ms)");
                    CompleteMap();
                } else if (elapsedMs > Cfg.LoadTimeoutMs) {
                    StopRequested("load_timeout", "no Level after " + (int) elapsedMs + "ms (scene=" + SceneName() + ")");
                    CompleteMap();
                }
                break;
            }
            case State.Settling: {
                settleFrames++;
                bool stable = curLevel != null && !curLevel.Transitioning && curLevel.Wipe == null && settleFrames >= 2;
                if (stable || elapsedMs > Cfg.SettleTimeoutMs) {
                    settleMs = elapsedMs;
                    if (Cfg.Warmup <= 0) {
                        BeginMeasure();
                        state = State.Measure;
                    } else {
                        warmupLeft = Cfg.Warmup;
                        state = State.Warmup;
                    }
                }
                break;
            }
            case State.Warmup: {
                warmupLeft--;
                if (warmupLeft <= 0) {
                    BeginMeasure();
                    state = State.Measure;
                }
                break;
            }
            case State.Measure: {
                if (stopRequested) {
                    CompleteMap();
                    break;
                }
                if (curLevel == null || Engine.Scene != curLevel) {
                    StopRequested("left_level", "scene changed to " + SceneName() + " after " + slot + " frames");
                    CompleteMap();
                    break;
                }
                if (measuring && slot >= framesWanted) {
                    CompleteMap();
                }
                break;
            }
        }
    }

    internal static void OnException(string kind, Exception e) {
        if (!Started || state == State.Idle || state == State.Done) {
            Log.Write($"exception before driver active ({kind}): {e.GetType().Name}: {e.Message}");
            return;
        }
        string msg = kind + ": " + e.GetType().Name + ": " + e.Message;
        Log.Write("exception: " + msg + "\n" + e.StackTrace);
        if (writingRow) return;
        if (mapInProgress && cur != null) {
            if ((kind == "render" || kind == "update") && (state == State.Loading || state == State.NextMap) && (Engine.Scene is LevelEnter || IsCrashScene(Engine.Scene))) {
                // rendering the load-error postcard itself throws in this mod set; report the load failure instead
                StopRequested("load_error", "map failed to load; error screen threw " + e.GetType().Name + ": " + e.Message);
            } else {
                StopRequested("error", msg);
            }
            if (state != State.Measure) {
                try {
                    CompleteMap();
                } catch (Exception e2) {
                    Log.Write("CompleteMap failed: " + e2.Message);
                    ForceAdvance();
                }
            }
        }
    }

    private static void StopRequested(string status, string error) {
        if (!mapInProgress) return;
        stopRequested = true;
        stopStatus = status;
        stopError = error;
        measuring = false;
    }

    private static bool IsCrashScene(Scene s) {
        return s != null && s.GetType().Name.IndexOf("Crash", StringComparison.OrdinalIgnoreCase) >= 0;
    }

    // Everest keeps the last load error in a static field (Celeste.patch_LevelEnter.ErrorMessage);
    // once set, every later LevelLoader redirects to the error postcard, so clear it before each map.
    private static FieldInfo levelEnterErrorField;
    private static bool levelEnterErrorResolved;

    private static void ResetLevelEnterError() {
        if (!levelEnterErrorResolved) {
            levelEnterErrorResolved = true;
            try {
                foreach (Assembly asm in AppDomain.CurrentDomain.GetAssemblies()) {
                    Type t = asm.GetType("Celeste.patch_LevelEnter", false);
                    if (t == null) continue;
                    levelEnterErrorField = t.GetField("ErrorMessage", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);
                    if (levelEnterErrorField != null) {
                        Log.Write("hooked LevelEnter.ErrorMessage for reset");
                        break;
                    }
                }
            } catch (Exception e) {
                Log.Write("resolve LevelEnter.ErrorMessage failed: " + e.Message);
            }
        }
        try {
            levelEnterErrorField?.SetValue(null, null);
        } catch {
        }
    }

    private static void ResetMapState() {
        curLevel = null;
        loadMs = 0;
        settleMs = 0;
        settleFrames = 0;
        warmupLeft = 0;
        measuring = false;
        slot = 0;
        allocTotal = 0;
        leftReason = "";
        stopRequested = false;
        stopStatus = "";
        stopError = "";
        mapInProgress = true;
        measureStartTs = Stopwatch.GetTimestamp();
        measureStartAlloc = GC.GetTotalAllocatedBytes(false);
    }

    private static void ForceAdvance() {
        mapInProgress = false;
        measuring = false;
        stopRequested = false;
        pos++;
        state = State.NextMap;
        stateTs = Stopwatch.GetTimestamp();
    }

    private static void CompleteMap() {
        if (writingRow) return;
        writingRow = true;
        try {
            measuring = false;
            string status = stopRequested ? stopStatus : "ok";
            string error = stopRequested ? stopError : "";
            if (status == "ok" && slot < framesWanted) {
                status = "partial";
                error = "only " + slot + "/" + framesWanted + " frames collected";
            }
            int n = Math.Min(slot, framesWanted);
            double windowMs = (Stopwatch.GetTimestamp() - measureStartTs) * 1000.0 / Stopwatch.Frequency;
            long totalAlloc = GC.GetTotalAllocatedBytes(false) - measureStartAlloc;
            int gc0 = GC.CollectionCount(0) - gc0Base;
            int gc1 = GC.CollectionCount(1) - gc1Base;
            int gc2 = GC.CollectionCount(2) - gc2Base;
            long heapBytes = GC.GetTotalMemory(false);
            int entities = 0, components = 0;
            try {
                if (curLevel != null && curLevel.Entities != null) {
                    entities = curLevel.Entities.Count;
                    for (int i = 0; i < entities; i++) {
                        Entity ent = curLevel.Entities[i];
                        if (ent != null && ent.Components != null) components += ent.Components.Count;
                    }
                }
            } catch (Exception e) {
                Log.Write("entity count failed: " + e.Message);
            }
            string room = "";
            try {
                room = curLevel?.Session?.Level ?? "";
            } catch {
            }
            StringBuilder sb = new StringBuilder(4096);
            sb.Append('{');
            sb.Append("\"type\":\"map\"");
            AppendKV(sb, "tag", Cfg.Tag);
            sb.Append(",\"index\":").Append(cur.Index);
            sb.Append(",\"seq\":").Append(pos);
            sb.Append(",\"pid\":").Append(Environment.ProcessId);
            sb.Append(",\"areaId\":").Append(cur.AreaId);
            AppendKV(sb, "sid", cur.Sid);
            AppendKV(sb, "levelSet", cur.LevelSet);
            AppendKV(sb, "name", cur.Name);
            AppendKV(sb, "room", room);
            AppendKV(sb, "status", status);
            AppendKV(sb, "error", error);
            sb.Append(",\"loadMs\":").Append(Num(loadMs));
            sb.Append(",\"settleMs\":").Append(Num(settleMs));
            sb.Append(",\"frames\":").Append(n);
            sb.Append(",\"warmup\":").Append(Cfg.Warmup);
            sb.Append(",\"windowMs\":").Append(Num(windowMs));
            sb.Append(",\"entities\":").Append(entities);
            sb.Append(",\"components\":").Append(components);
            sb.Append(",\"heapMB\":").Append(Num(heapBytes / 1048576.0));
            sb.Append(",\"allocBytes\":").Append(totalAlloc);
            sb.Append(",\"allocBytesPerFrame\":").Append(Num(n > 0 ? (double) totalAlloc / n : 0));
            sb.Append(",\"gc0\":").Append(gc0);
            sb.Append(",\"gc1\":").Append(gc1);
            sb.Append(",\"gc2\":").Append(gc2);
            sb.Append(",\"fixedTimeStep\":").Append(fixedTimeStepAfter ? "true" : "false");

            if (n > 0) {
                double[] upd = Slice(arrUpdate, n);
                double[] ren = Slice(arrRender, n);
                double[] lupd = Slice(arrLevelUpdate, n);
                double[] lren = Slice(arrLevelRender, n);
                double[] frm = Slice(arrFrame, n);
                double[] tot = Slice(arrTotal, n);
                double[] updC = Slice(arrUpdateCpu, n);
                double[] renC = Slice(arrRenderCpu, n);
                double[] lupdC = Slice(arrLevelUpdateCpu, n);
                double[] lrenC = Slice(arrLevelRenderCpu, n);
                double[] totC = Slice(arrTotalCpu, n);
                sb.Append(",\"stats\":{");
                sb.Append("\"updateMean\":").Append(Num(Mean(upd)));
                sb.Append(",\"updateMedian\":").Append(Num(Median(upd)));
                sb.Append(",\"updateP90\":").Append(Num(Percentile(upd, 0.90)));
                sb.Append(",\"levelUpdateMean\":").Append(Num(Mean(lupd)));
                sb.Append(",\"levelUpdateMedian\":").Append(Num(Median(lupd)));
                sb.Append(",\"renderMean\":").Append(Num(Mean(ren)));
                sb.Append(",\"renderMedian\":").Append(Num(Median(ren)));
                sb.Append(",\"renderP90\":").Append(Num(Percentile(ren, 0.90)));
                sb.Append(",\"levelRenderMean\":").Append(Num(Mean(lren)));
                sb.Append(",\"levelRenderMedian\":").Append(Num(Median(lren)));
                sb.Append(",\"frameMean\":").Append(Num(Mean(frm)));
                sb.Append(",\"frameMedian\":").Append(Num(Median(frm)));
                sb.Append(",\"frameP90\":").Append(Num(Percentile(frm, 0.90)));
                sb.Append(",\"totalMean\":").Append(Num(Mean(tot)));
                sb.Append(",\"totalMedian\":").Append(Num(Median(tot)));
                sb.Append(",\"totalP90\":").Append(Num(Percentile(tot, 0.90)));
                // thread CPU time (nanoseconds measured with clock_gettime(CLOCK_THREAD_CPUTIME_ID));
                // the primary metric: unaffected by preemption by other processes/shards
                sb.Append(",\"updateCpuMean\":").Append(Num(Mean(updC)));
                sb.Append(",\"updateCpuMedian\":").Append(Num(Median(updC)));
                sb.Append(",\"updateCpuP90\":").Append(Num(Percentile(updC, 0.90)));
                sb.Append(",\"levelUpdateCpuMean\":").Append(Num(Mean(lupdC)));
                sb.Append(",\"levelUpdateCpuMedian\":").Append(Num(Median(lupdC)));
                sb.Append(",\"renderCpuMean\":").Append(Num(Mean(renC)));
                sb.Append(",\"renderCpuMedian\":").Append(Num(Median(renC)));
                sb.Append(",\"renderCpuP90\":").Append(Num(Percentile(renC, 0.90)));
                sb.Append(",\"levelRenderCpuMean\":").Append(Num(Mean(lrenC)));
                sb.Append(",\"levelRenderCpuMedian\":").Append(Num(Median(lrenC)));
                sb.Append(",\"totalCpuMean\":").Append(Num(Mean(totC)));
                sb.Append(",\"totalCpuMedian\":").Append(Num(Median(totC)));
                sb.Append(",\"totalCpuP90\":").Append(Num(Percentile(totC, 0.90)));
                sb.Append('}');
                if (Cfg.RawSamples) {
                    sb.Append(",\"updateMs\":").Append(Arr(upd));
                    sb.Append(",\"levelUpdateMs\":").Append(Arr(lupd));
                    sb.Append(",\"renderMs\":").Append(Arr(ren));
                    sb.Append(",\"levelRenderMs\":").Append(Arr(lren));
                    sb.Append(",\"frameMs\":").Append(Arr(frm));
                    sb.Append(",\"updateCpuMs\":").Append(Arr(updC));
                    sb.Append(",\"renderCpuMs\":").Append(Arr(renC));
                    sb.Append(",\"levelUpdateCpuMs\":").Append(Arr(lupdC));
                    sb.Append(",\"levelRenderCpuMs\":").Append(Arr(lrenC));
                }
            }
            string modStats = ModStats.DeltaJson(modStatsStart);
            if (modStats != null) sb.Append(",\"modStats\":").Append(modStats);
            sb.Append('}');
            string line = sb.ToString();
            writer.WriteLine(line);
            if (status == "ok") okCount++; else errCount++;
            Log.Write($"map {status} [{pos}] {cur.Sid} room={room} load={loadMs:F0}ms ent={entities}/{components} " +
                      $"upd={Median(Slice(arrUpdate, Math.Max(1, n))):F3}ms lvUpd={Median(Slice(arrLevelUpdate, Math.Max(1, n))):F3}ms ren={Median(Slice(arrRender, Math.Max(1, n))):F3}ms " +
                      $"frame={Median(Slice(arrFrame, Math.Max(1, n))):F3}ms cpuUpd={Median(Slice(arrUpdateCpu, Math.Max(1, n))):F3}ms cpuRen={Median(Slice(arrRenderCpu, Math.Max(1, n))):F3}ms alloc={((double) totalAlloc / Math.Max(1, n) / 1024.0):F1}KB/f gc={gc0}/{gc1}/{gc2} heap={heapBytes / 1048576.0:F0}MB" +
                      (status != "ok" ? " err=" + error : ""));
        } catch (Exception e) {
            Log.Write("CompleteMap failed: " + e);
            TryWriteRaw("{\"type\":\"map\",\"sid\":" + JsonStr(cur?.Sid ?? "?") + ",\"status\":\"error\",\"error\":" + JsonStr("driver: " + e.GetType().Name + ": " + e.Message) + "}");
            errCount++;
        } finally {
            writingRow = false;
        }
        ForceAdvance();
    }

    private static void FinishAll(bool listOnly) {
        try {
            int ok = okCount, err = errCount;
            long elapsed = clock.ElapsedMilliseconds;
            var sb = new StringBuilder();
            sb.Append("{\"type\":\"done\"");
            AppendKV(sb, "tag", Cfg.Tag);
            sb.Append(",\"ok\":").Append(ok);
            sb.Append(",\"errors\":").Append(err);
            sb.Append(",\"mapsPlanned\":").Append(runMaps?.Count ?? 0);
            sb.Append(",\"elapsedMs\":").Append(elapsed);
            sb.Append(",\"listOnly\":").Append(listOnly ? "true" : "false");
            sb.Append('}');
            if (writer != null) {
                writer.WriteLine(sb.ToString());
                writer.Flush();
                writer.Dispose();
                writer = null;
            }
            Log.Write("done ok=" + ok + " errors=" + err + " elapsedMs=" + elapsed);
        } catch (Exception e) {
            Log.Write("FinishAll write failed: " + e.Message);
        }
        state = State.Done;
        if (Cfg.Exit) {
            Log.Write("exiting");
            Environment.Exit(0);
        }
    }

    private static void FatalOut(string err) {
        try {
            if (writer != null) {
                writer.WriteLine("{\"type\":\"done\",\"ok\":0,\"errors\":1,\"fatal\":" + JsonStr(err) + "}");
                writer.Flush();
            }
        } catch {
        }
        state = State.Done;
        if (Cfg.Exit) Environment.Exit(1);
    }

    private static void TryWriteRaw(string line) {
        try {
            writer?.WriteLine(line);
        } catch {
        }
    }

    private static void WriteMeta(int start, int end) {
        var sb = new StringBuilder(4096);
        sb.Append("{\"type\":\"meta\"");
        AppendKV(sb, "time", DateTime.UtcNow.ToString("o"));
        AppendKV(sb, "tag", Cfg.Tag);
        sb.Append(",\"pid\":").Append(Environment.ProcessId);
        sb.Append(",\"frames\":").Append(Cfg.Frames);
        sb.Append(",\"warmup\":").Append(Cfg.Warmup);
        AppendKV(sb, "levelSet", Cfg.LevelSet);
        sb.Append(",\"sliceStart\":").Append(start);
        sb.Append(",\"sliceEnd\":").Append(end);
        sb.Append(",\"totalMapsInLevelSet\":").Append(allMaps.Count);
        sb.Append(",\"runMaps\":").Append(runMaps.Count);
        sb.Append(",\"mapsFilter\":").Append(Cfg.Maps == null ? "null" : JsonStr(string.Join(",", Cfg.Maps)));
        sb.Append(",\"skipFilter\":").Append(Cfg.Skip == null ? "null" : JsonStr(string.Join(",", Cfg.Skip)));
        sb.Append(",\"unlockFps\":").Append(Cfg.UnlockFps ? "true" : "false");
        sb.Append(",\"fixedTimeStep\":").Append(fixedTimeStepAfter ? "true" : "false");
        sb.Append(",\"vsync\":").Append(vsyncState ? "true" : "false");
        sb.Append(",\"rawSamples\":").Append(Cfg.RawSamples ? "true" : "false");
        AppendKV(sb, "runtime", RuntimeInformation.FrameworkDescription);
        AppendKV(sb, "os", RuntimeInformation.OSDescription);
        sb.Append(",\"cpus\":").Append(Environment.ProcessorCount);
        AppendKV(sb, "gcHeapHardLimit", Environment.GetEnvironmentVariable("DOTNET_GCHeapHardLimit"));
        AppendKV(sb, "throttle", Environment.GetEnvironmentVariable("PERFBENCH_THROTTLE"));
        AppendKV(sb, "memLimitMb", Environment.GetEnvironmentVariable("PERFBENCH_MEM_LIMIT_MB"));
        AppendKV(sb, "modenv", Environment.GetEnvironmentVariable("PERFBENCH_ENVNOTES"));
        sb.Append(",\"cpuClock\":").Append(CpuClock.Available ? "true" : "false");
        sb.Append(",\"modules\":[");
        bool first = true;
        try {
            foreach (EverestModule m in Everest.Modules) {
                if (!first) sb.Append(',');
                first = false;
                sb.Append("{\"name\":").Append(JsonStr(m.Metadata?.Name ?? "?"))
                  .Append(",\"version\":").Append(JsonStr(m.Metadata?.VersionString ?? "?"))
                  .Append(",\"type\":").Append(JsonStr(m.GetType().FullName ?? "?")).Append('}');
            }
        } catch (Exception e) {
            Log.Write("module dump failed: " + e.Message);
        }
        sb.Append("],\"maps\":[");
        for (int i = 0; i < allMaps.Count; i++) {
            if (i > 0) sb.Append(',');
            var m = allMaps[i];
            sb.Append('{');
            sb.Append("\"sid\":").Append(JsonStr(m.Sid));
            sb.Append(",\"areaId\":").Append(m.AreaId);
            sb.Append(",\"name\":").Append(JsonStr(m.Name ?? ""));
            sb.Append('}');
        }
        sb.Append("]}");
        writer.WriteLine(sb.ToString());
    }

    // ---- formatting helpers -------------------------------------------------

    private static string SceneName() {
        try {
            Scene s = Engine.Scene;
            return s == null ? "null" : s.GetType().Name;
        } catch {
            return "?";
        }
    }

    private static double[] Slice(double[] a, int n) {
        if (a == null) return Array.Empty<double>();
        n = Math.Min(n, a.Length);
        double[] r = new double[n];
        Array.Copy(a, r, n);
        return r;
    }

    internal static double Mean(double[] v) {
        if (v.Length == 0) return 0;
        double s = 0;
        for (int i = 0; i < v.Length; i++) s += v[i];
        return s / v.Length;
    }

    internal static double Median(double[] v) => Percentile(v, 0.5);

    internal static double Percentile(double[] v, double p) {
        if (v.Length == 0) return 0;
        double[] s = (double[]) v.Clone();
        Array.Sort(s);
        int idx = (int) Math.Ceiling(p * s.Length) - 1;
        return s[Math.Clamp(idx, 0, s.Length - 1)];
    }

    private static string Num(double d) {
        if (double.IsNaN(d) || double.IsInfinity(d)) return "null";
        return Math.Round(d, 4).ToString("0.####", CultureInfo.InvariantCulture);
    }

    private static string Num3(double d) {
        if (double.IsNaN(d) || double.IsInfinity(d)) return "null";
        return Math.Round(d, 3).ToString("0.###", CultureInfo.InvariantCulture);
    }

    private static string Arr(double[] a) {
        var sb = new StringBuilder(a.Length * 7 + 4);
        sb.Append('[');
        for (int i = 0; i < a.Length; i++) {
            if (i > 0) sb.Append(',');
            sb.Append(Num3(a[i]));
        }
        sb.Append(']');
        return sb.ToString();
    }

    private static void AppendKV(StringBuilder sb, string key, string val) {
        sb.Append(',').Append('"').Append(key).Append("\":");
        sb.Append(val == null ? "null" : JsonStr(val));
    }

    internal static string JsonStr(string s) {
        if (s == null) return "null";
        var sb = new StringBuilder(s.Length + 8);
        sb.Append('"');
        foreach (char c in s) {
            switch (c) {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                default:
                    if (c < 0x20 || c > 0x7e) sb.Append("\\u").Append(((int) c).ToString("x4", CultureInfo.InvariantCulture));
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
        return sb.ToString();
    }
}

/// <summary>
/// Optional probe for optimization-mod statistics (e.g. MobilePerf's skipped/culled counters).
/// Looks for a loaded module whose type name contains "MobilePerf" (or PERFBENCH_STATS_TYPE) and
/// exposes either a JSON string method/property or static numeric counters.
/// </summary>
internal static class ModStats {
    private static bool resolved;
    private static Type targetType;
    private static MethodInfo jsonMethod;
    private static PropertyInfo jsonProp;
    private static List<MemberInfo> numericMembers;

    private static void Resolve() {
        resolved = true;
        try {
            string hint = Environment.GetEnvironmentVariable("PERFBENCH_STATS_TYPE") ?? "MobilePerf";
            foreach (EverestModule m in Everest.Modules) {
                Type t = m.GetType();
                if (t.FullName == null || !t.FullName.Contains(hint, StringComparison.OrdinalIgnoreCase)) continue;
                foreach (Type cand in new[] { t.Assembly.GetType(t.Namespace + ".ModStats"), t.Assembly.GetType(t.Namespace + ".Stats"), t.Assembly.GetType(t.Namespace + ".Counters"), t.Assembly.GetType(t.Namespace + ".StatsCounters") }) {
                    if (cand == null) continue;
                    foreach (string name in new[] { "GetStatsJson", "StatsJson", "GetStats", "StatsReport", "Report" }) {
                        MethodInfo mi = cand.GetMethod(name, BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static, null, Type.EmptyTypes, null);
                        if (mi != null && (mi.ReturnType == typeof(string) || typeof(IDictionary<string, object>).IsAssignableFrom(mi.ReturnType))) {
                            targetType = cand;
                            jsonMethod = mi;
                            return;
                        }
                        PropertyInfo pi = cand.GetProperty(name, BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);
                        if (pi != null && (pi.PropertyType == typeof(string) || typeof(IDictionary<string, object>).IsAssignableFrom(pi.PropertyType))) {
                            targetType = cand;
                            jsonProp = pi;
                            return;
                        }
                    }
                    var list = new List<MemberInfo>();
                    foreach (FieldInfo f in cand.GetFields(BindingFlags.Public | BindingFlags.Static)) {
                        if (f.IsLiteral || f.Name.IndexOf('<') >= 0) continue;
                        if (f.FieldType == typeof(int) || f.FieldType == typeof(long) || f.FieldType == typeof(double) || f.FieldType == typeof(bool) || f.FieldType == typeof(string)) list.Add(f);
                    }
                    foreach (PropertyInfo p in cand.GetProperties(BindingFlags.Public | BindingFlags.Static)) {
                        if (p.GetIndexParameters().Length != 0 || p.Name.IndexOf('<') >= 0) continue;
                        if (p.PropertyType == typeof(int) || p.PropertyType == typeof(long) || p.PropertyType == typeof(double) || p.PropertyType == typeof(bool) || p.PropertyType == typeof(string)) list.Add(p);
                    }
                    if (list.Count > 0) {
                        targetType = cand;
                        numericMembers = list;
                        Log.Write("modStats source: " + cand.FullName + " (" + list.Count + " counters)");
                        return;
                    }
                }
            }
            // fall back: scan all types in loaded assemblies for a "MobilePerf" stats type
            foreach (Assembly asm in AppDomain.CurrentDomain.GetAssemblies()) {
                if (!asm.GetName().Name.Contains("MobilePerf", StringComparison.OrdinalIgnoreCase)) continue;
                Type[] types;
                try {
                    types = asm.GetTypes();
                } catch (ReflectionTypeLoadException re) {
                    types = re.Types.Where(x => x != null).ToArray();
                }
                foreach (Type t in types) {
                    if (t.FullName == null || !(t.Name.Contains("Stat") || t.Name.Contains("Counter"))) continue;
                    var list = new List<MemberInfo>();
                    foreach (PropertyInfo p in t.GetProperties(BindingFlags.Public | BindingFlags.Static)) {
                        if (p.GetIndexParameters().Length != 0 || p.Name.IndexOf('<') >= 0) continue;
                        if (p.PropertyType == typeof(int) || p.PropertyType == typeof(long) || p.PropertyType == typeof(double) || p.PropertyType == typeof(bool) || p.PropertyType == typeof(string)) list.Add(p);
                    }
                    foreach (FieldInfo f in t.GetFields(BindingFlags.Public | BindingFlags.Static)) {
                        if (f.IsLiteral || f.Name.IndexOf('<') >= 0) continue;
                        if (f.FieldType == typeof(int) || f.FieldType == typeof(long) || f.FieldType == typeof(double) || f.FieldType == typeof(bool) || f.FieldType == typeof(string)) list.Add(f);
                    }
                    if (list.Count > 0) {
                        targetType = t;
                        numericMembers = list;
                        Log.Write("modStats source: " + t.FullName + " (" + list.Count + " counters)");
                        return;
                    }
                }
            }
        } catch (Exception e) {
            Log.Write("ModStats resolve failed: " + e.Message);
        }
    }

    internal static Dictionary<string, double> Snapshot() {
        var d = new Dictionary<string, double>();
        try {
            string json = Probe();
            if (string.IsNullOrWhiteSpace(json)) return d;
            using JsonDocument doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind == JsonValueKind.Object) {
                foreach (JsonProperty p in doc.RootElement.EnumerateObject()) {
                    if (p.Value.ValueKind == JsonValueKind.Number) d[p.Name] = p.Value.GetDouble();
                }
            }
        } catch (Exception e) {
            Log.Write("ModStats snapshot failed: " + e.Message);
        }
        return d;
    }

    // Delta of the numeric mod counters between <paramref name="start"/> and now, as a JSON object.
    internal static string DeltaJson(Dictionary<string, double> start) {
        if (start == null) return null;
        try {
            string json = Probe();
            if (string.IsNullOrWhiteSpace(json)) return null;
            var parts = new List<string>();
            using JsonDocument doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Object) return null;
            foreach (JsonProperty p in doc.RootElement.EnumerateObject()) {
                if (p.Value.ValueKind != JsonValueKind.Number) continue;
                double now = p.Value.GetDouble();
                double delta = now - (start.TryGetValue(p.Name, out double s0) ? s0 : 0);
                parts.Add(Driver.JsonStr(p.Name) + ":" + Math.Round(delta, 4).ToString("0.####", CultureInfo.InvariantCulture));
            }
            return parts.Count == 0 ? null : "{" + string.Join(",", parts) + "}";
        } catch (Exception e) {
            Log.Write("ModStats delta failed: " + e.Message);
            return null;
        }
    }

    internal static string Probe() {
        if (!resolved) Resolve();
        if (targetType == null) return null;
        try {
            if (jsonMethod != null) {
                object r = jsonMethod.Invoke(null, null);
                if (r == null) return "null";
                if (r is string s) return string.IsNullOrWhiteSpace(s) ? "null" : (s.TrimStart().StartsWith("{") ? s : Driver.JsonStr(s));
                return DictToJson((System.Collections.IDictionary) r);
            }
            if (jsonProp != null) {
                object r = jsonProp.GetValue(null);
                if (r == null) return "null";
                if (r is string s) return string.IsNullOrWhiteSpace(s) ? "null" : (s.TrimStart().StartsWith("{") ? s : Driver.JsonStr(s));
                return DictToJson((System.Collections.IDictionary) r);
            }
            if (numericMembers != null) {
                var parts = new List<string>();
                foreach (MemberInfo mi in numericMembers) {
                    object val = mi is FieldInfo f ? f.GetValue(null) : ((PropertyInfo) mi).GetValue(null);
                    string sk = mi.Name;
                    string sv;
                    switch (val) {
                        case null: sv = "null"; break;
                        case bool b: sv = b ? "true" : "false"; break;
                        case string ss: sv = Driver.JsonStr(ss); break;
                        case IFormattable fm: sv = fm.ToString(null, CultureInfo.InvariantCulture); break;
                        default: sv = Driver.JsonStr(val.ToString()); break;
                    }
                    parts.Add(Driver.JsonStr(sk) + ":" + sv);
                }
                return "{" + string.Join(",", parts) + "}";
            }
        } catch (Exception e) {
            Log.Write("ModStats probe failed: " + (e.InnerException?.Message ?? e.Message));
        }
        return null;
    }

    private static string DictToJson(System.Collections.IDictionary d) {
        var parts = new List<string>();
        foreach (System.Collections.DictionaryEntry e in d) {
            string v;
            switch (e.Value) {
                case null: v = "null"; break;
                case bool b: v = b ? "true" : "false"; break;
                case string s: v = Driver.JsonStr(s); break;
                case IFormattable f: v = f.ToString(null, CultureInfo.InvariantCulture); break;
                default: v = Driver.JsonStr(e.Value.ToString()); break;
            }
            parts.Add(Driver.JsonStr(Convert.ToString(e.Key, CultureInfo.InvariantCulture)) + ":" + v);
        }
        return "{" + string.Join(",", parts) + "}";
    }
}
