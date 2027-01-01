using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using HarmonyLib;
using KSA;

namespace MgtOrbit;

// One scene's result. Low: the frame rate of the slowest frame in a hundred. Gpu, Cpu: milliseconds a frame that the graphics chip
// and the game's main thread worked.
internal sealed record SceneResult(string Run, string Scene, double Fps, double Low, double Worst, double Gpu, double Cpu, long MemoryMb, int Frames, int Heat, string About, string Setup);

// MGT Orbit's own benchmark, started in the MGT ORBIT tab: six fixed scenes, each in a new world so that every run sees the same,
// 10 seconds each, VSync and the frame limit off meanwhile. The player's game is kept (PlayerGame) and comes back at the end, also
// after Esc or a failure; after a whole run the results are shown over it (Results.cs) and it waits, paused. Results: benchmarks\orbit-benchmark.csv in the game's documents folder, a line a scene; a picture of each
// scene is in the app's Logs folder (kiln). For test runs, MGT_ORBIT_BENCHMARK=all, or scenes with commas, starts it by itself and quits;
// "flight" among them puts a rocket on a pad first, and the log says what was there before and after;
// "display" leaves VSync on and measures nothing in the driver (what frame generation and the steady frame rate do on the screen);
// "results" shows the results at the end, with a picture of them, and closes them, then once more from the settings; "again" presses Run Again first, once;
// "rebuild" rebuilds the renderer 20 times over the sea, with a picture after each (what a changed setting does to the picture).
[Change(Phase.Last)]
internal static class Benchmark
{
    private const double Settle = 6, Measure = 10;   // seconds
    private const string SafetySave = "Before the MGT Orbit benchmark";

    // Place: once, in the new world. Move: before every frame, with the seconds since the scene was placed; the camera flies on while
    // it is measured, so that the ground and the clouds are really worked out anew.
    private sealed record Scene(string Id, string Name, Action? Place, Action<double> Move, Action? Start = null);

    private const string Pad = "CCSFS LC-39A";
    private static Vehicle _rocket = null!;

    private static readonly Scene[] All =
    [
        new("liftoff", "Liftoff", () => _rocket = BenchmarkWorld.Launch("Rocket", Pad), _ => BenchmarkWorld.Beside(_rocket, 240, 5, 70), () => BenchmarkWorld.Ignite(_rocket)),
        new("cockpit", "Cockpit", () => BenchmarkWorld.Cockpit(_rocket = BenchmarkWorld.Launch("Gemini7", Pad)), _ => { }),
        new("sea", "Sea", null, t => BenchmarkWorld.Over(0.600314, -35.167166, 9, 266.4, -6.8, 20 * t)),
        new("clouds", "Clouds", null, t => BenchmarkWorld.Over(0.712986, -34.339823, 6272, 268.1, -4, 200 * t)),
        new("forest", "Forest", null, t => BenchmarkWorld.Over(-10.619303, -72.830249, 500, 249.4, -8, 60 * t)),
        new("orbit", "Orbit", null, t => BenchmarkWorld.Over(0.883441, -33.180022, 250000, 266, -25, 7700 * t)),
    ];

    private enum Step { Off, Asked, Place, Settling, Measuring, Picture, Leaving }

    private static Step _step;
    private static Scene[] _scenes = All;
    private static int _at, _frames;
    private static bool _quits, _flight, _display, _shows, _again;
    private static double? _speed;   // the flight's, while it is paused for the results
    private static int _rebuilds;
    private static string[] _switches = [];   // a test's: settings changed while the game runs, one after the other
    private static string _run = "", _setup = "", _about = "";
    private static long _placed, _began, _last;
    private static readonly List<double> _times = [];
    private static readonly List<SceneResult> _results = [];
    private static Stats _before;
    private static PlayerGame? _player;
    private static bool _vsync;
    private static int _limit;

    public static bool Running => _step != Step.Off;
    public static string Note { get; private set; } = "";

    public static string Apply(Harmony harmony)
    {
        harmony.Patch(Find.Method(typeof(Program), "OnFrame", typeof(double), typeof(double)), postfix: new HarmonyMethod(typeof(Benchmark), nameof(AfterFrame)));
        if (Environment.GetEnvironmentVariable("MGT_ORBIT_BENCHMARK") is { Length: > 0 } wanted)
        {
            var ids = wanted.Split(',');
            _scenes = ids.Contains("all") ? All : All.Where(s => ids.Contains(s.Id)).ToArray();
            _flight = ids.Contains("flight");
            _display = ids.Contains("display");
            (_shows, _again) = (ids.Contains("results"), ids.Contains("again"));
            if (ids.Contains("rebuild"))
                (_scenes, _rebuilds) = (All.Where(s => s.Id == "sea").ToArray(), 20);
            // "metalfx:off,metalfx:performance+type:spatial": after each, 60 frames on, a picture; the first is as started
            if (Environment.GetEnvironmentVariable("MGT_ORBIT_SWITCH") is { Length: > 0 } switches)
                _switches = switches.Split(',');
            _quits = true;
            _step = Step.Asked;
        }
        return "on";
    }

    // The tab's button
    public static void Start()
    {
        if (Running || Universe.CurrentSystem == null)
            return;
        _scenes = All;
        _step = Step.Asked;
        GameSettings.Close();
    }

    // The results' two buttons
    public static void Closed(bool again)
    {
        if (again && !Running && Universe.CurrentSystem != null)
        {
            _step = Step.Asked;
            GameSettings.Close();
        }
        else if (_speed is { } speed)
        {
            _speed = null;
            PlayerGame.Resume(speed);
        }
    }

    private static void AfterFrame()
    {
        if (_step == Step.Off)
            return;
        try
        {
            Next();
        }
        catch (Exception e)
        {
            Console.WriteLine(e);
            End($"The benchmark failed: {Changes.Describe(e)}");
        }
    }

    private static double Since(long then) => Stopwatch.GetElapsedTime(then).TotalSeconds;

    private static void Next()
    {
        long now = Stopwatch.GetTimestamp();
        if (_step == Step.Asked)
        {
            // By itself: once the game has been drawn for a while
            if (Universe.CurrentSystem == null)
                return;
            if (_flight && _frames == 60)
                BenchmarkWorld.Launch("Polaris", Pad);
            if (!_quits || ++_frames > 180)
                Begin();
            return;
        }
        if (_step == Step.Leaving)
        {
            ++_frames;
            if (_shows && _frames == 1)
                ResultsScreen.CloseOthers();
            if (_shows && _frames == 60)
            {
                Changes.Log($"benchmark: results shown: {ResultsScreen.Open}; {Now()}");
                ksaMtlScreenshot($"benchmark {_run.Replace(':', '.')} results");
            }
            if (_shows && _frames == 90)
            {
                (bool again, _again) = (_again, false);
                _step = again ? Step.Off : _step;
                ResultsScreen.Press(again);
                if (again)
                    return;
            }
            // Then the same from the settings' tab
            if (_shows && _frames == 100)
                GameSettings.Show = true;
            if (_shows && _frames == 110)
                Tab.Pick("benchmark:results");
            if (_shows && _frames is 140 or 170)
            {
                Changes.Log($"benchmark: settings {GameSettings.Show}, results shown: {ResultsScreen.Open}");
                ksaMtlScreenshot($"benchmark {_run.Replace(':', '.')} {(_frames == 140 ? "results over the settings" : "the settings again")}");
            }
            if (_shows && _frames == 150)
                ResultsScreen.Press(false);
            if (_frames < (_shows ? 180 : 120))
                return;
            GameSettings.Close();
            _step = Step.Off;
            Changes.Log($"benchmark: after: {Now()}");
            Program.Instance.RequestExit(0);
            return;
        }
        if (GameSettings.Show && !_quits)   // Esc
        {
            End("The benchmark was stopped");
            return;
        }
        var scene = _scenes[_at];
        double t = _step == Step.Place ? 0 : Since(_placed);
        switch (_step)
        {
            case Step.Place:
                BenchmarkWorld.New();
                scene.Place?.Invoke();
                Program.DrawUI = false;
                _placed = Stopwatch.GetTimestamp();
                _step = Step.Settling;
                break;
            case Step.Settling:
                BenchmarkWorld.SettleSea();
                Count();   // the driver counts while it is asked
                if (_rebuilds > 0)
                    switch (++_frames % 80)
                    {
                        case 40: ksaMtlScreenshot($"rebuild {_rebuilds--}"); break;
                        case 0: Program.ScheduleRendererRebuild(); break;
                    }
                if (_rebuilds > 0)
                    break;
                if (t < Settle)
                    break;
                if (_switches.Length > 0)
                {
                    Switched(now);
                    break;
                }
                scene.Start?.Invoke();
                _times.Clear();
                _before = Count();
                _began = _last = Stopwatch.GetTimestamp();
                ksaMtlMarker("kiln-" + scene.Id, true);
                _step = Step.Measuring;
                break;
            case Step.Measuring:
                _times.Add((now - _last) * 1000.0 / Stopwatch.Frequency);
                _last = now;
                var stats = Count();
                if (Since(_began) < Measure)
                    break;
                ksaMtlMarker("kiln-" + scene.Id, false);
                Keep(scene, stats);
                ksaMtlScreenshot($"benchmark {_run.Replace(':', '.')} {scene.Id}");
                _frames = 0;
                _step = Step.Picture;
                break;
            case Step.Picture:
                if (++_frames < 5)   // the picture is of the next frame shown
                    break;
                if (++_at < _scenes.Length)
                    _step = Step.Place;
                else
                {
                    Save();
                    End("The benchmark is done: see Settings > MGT ORBIT", true);
                    return;
                }
                break;
        }
        scene.Move(t);
    }

    // Every 3 s: a picture and the frames of 1.5 s, then the next change
    // (a change can hold the game while it makes new shaders: at least 90 frames, too). With MGT_ORBIT_SWITCH_EARLY, pictures of
    // the first frames after a change as well
    private static readonly bool Early = Environment.GetEnvironmentVariable("MGT_ORBIT_SWITCH_EARLY") is { Length: > 0 };
    private static readonly double Longer = double.TryParse(Environment.GetEnvironmentVariable("MGT_ORBIT_SWITCH_LONGER"), CultureInfo.InvariantCulture, out var s) ? s : 0;
    private static int _switched = -1, _drawn, _since;
    private static double _longest;
    private static long _frame;
    private static bool _shot;

    private static void Switched(long now)
    {
        if (_switched < 0)
            (_switched, _last, _shot, _drawn) = (0, now, false, 0);
        double t = Since(_last);
        if (_since > 0)
            _longest = Math.Max(_longest, (now - _frame) * 1000.0 / Stopwatch.Frequency);
        (_frame, _since) = (now, _since + 1);
        if (Early && _since is 3 or 15 or 40 or 100 or 200)
            ksaMtlScreenshot($"switch {_switched:00} {_scenes[_at].Id} frame {_since:000}");
        _drawn += t > 1 && t <= 2.5 ? 1 : 0;
        if (t > 2.5 + Longer && _since > 90 && !_shot)
        {
            _shot = true;
            string name = _switched == 0 ? "as started" : _switches[_switched - 1];
            Changes.Log($"switch {_switched}: {name}: {N(_drawn / 1.5)} fps, longest frame {N(_longest)} ms; {Tab.Describe()}");
            ksaMtlScreenshot($"switch {_switched:00} {_scenes[_at].Id} {name.Replace(':', '-')}");
        }
        if (t < 3 + Longer || !_shot || _since < 100)
            return;
        if (_switched == _switches.Length)
        {
            _switches = [];
            End("The changes are done");
            return;
        }
        Tab.Switch(_switches[_switched++]);
        (_last, _shot, _drawn, _since, _longest, _frame) = (now, false, 0, 1, 0, now);
    }

    private static Stats Count() => _display ? default : Read();

    private static string Now() =>
        $"vehicles {string.Join(" ", Universe.CurrentSystem!.All.AsSpan().ToArray().OfType<Vehicle>().Select(v => v.Id))}; controlled {Program.ControlledVehicle?.Id ?? "none"}; time {N(Universe.GetElapsedSeconds())} s; " +
        $"speed {N(Universe.GetSimulationSpeed())}; VSync {GameSettings.Current.Vsync}; frame limit {Core.Time.FrameLimit}; interface {Program.DrawUI}";

    private static void Begin()
    {
        Changes.Log($"benchmark: before: {Now()}");
        _player = new PlayerGame(SafetySave, _speed);
        _speed = null;
        var game = GameSettings.Current;
        (_vsync, _limit) = (game.Vsync, Core.Time.FrameLimit);
        game.Vsync = _display;
        Core.Time.FrameLimit = 0;
        Program.ScheduleRendererRebuild();
        _run = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
        _results.Clear();
        _at = 0;
        var c = Settings.Running;
        var size = RenderScale.Window;
        _setup = $"{size.X}x{size.Y}, {Tab.Describe()}";
        _about = $"KSA {VersionInfo.Current.VersionString}, {Tab.Version()}, .NET {Environment.Version}";
        Changes.Log($"benchmark: {_scenes.Length} scenes; {_about}; {_setup}; speed-ups {c.SpeedUps}");
        _step = Step.Place;
    }

    // Back to the player's game; what is measured stays. whole: with the results over it
    private static void End(string note, bool whole = false)
    {
        whole = whole && (!_quits || _shows) && Changes.IsOn(nameof(ResultsScreen));
        _step = Step.Off;
        Note = note;
        Changes.Log($"benchmark: {note}");
        try
        {
            GameSettings.Current.Vsync = _vsync;
            Core.Time.FrameLimit = _limit;
            Program.ScheduleRendererRebuild();
            double? speed = _player?.Restore(whole);
            if (whole)
                _speed = speed;
            if (!whole || !ShowResults())
                TimedAlert.Create(note, new Brutal.Numerics.byte4(255, 255, 255, 255), 6);
        }
        catch (Exception e)
        {
            Console.WriteLine(e);
            Note = $"Your game could not be put back. It is in the save \"{SafetySave}\"";
            TimedAlert.CreateWarning(Note);
        }
        _player = null;
        if (_quits)
            (_step, _frames) = (Step.Leaving, 0);
    }

    // The last run, against the one before it with the same window and settings. False: it could not be shown, and the flight goes on
    public static bool ShowResults()
    {
        try
        {
            if (Last() is not { } last)
                return false;
            ResultsScreen.Show(last.Run, last.Before, id => All.FirstOrDefault(s => s.Id == id)?.Name ?? id);
            return true;
        }
        catch (Exception e)
        {
            Changes.Fail(nameof(ResultsScreen), e);
            Closed(false);
            return false;
        }
    }

    private static void Keep(Scene scene, Stats after)
    {
        // The first frame after the start carries the start's own work
        var sorted = _times.Skip(1).OrderBy(x => x).ToList();
        if (sorted.Count < 10)
            throw new InvalidOperationException($"{scene.Name}: only {sorted.Count} frames in {Measure} s");
        double low = sorted[(int)Math.Ceiling(sorted.Count * 0.99) - 1];
        var r = new SceneResult(_run, scene.Id, 1000 / sorted.Average(), 1000 / low, sorted[^1], (after.GpuTotalMs - _before.GpuTotalMs) / _times.Count,
            (after.ThreadTotalMs - _before.ThreadTotalMs) / _times.Count, after.FootprintMb, sorted.Count, after.ThermalState, _about, _setup);
        _results.Add(r);
        Changes.Log($"benchmark: {Text(r)}, worst {N(r.Worst)} ms, processor {N(r.Cpu)} ms, memory {r.MemoryMb} MB, {r.Frames} frames, heat {r.Heat}");
    }

    // ---- the results on disk
    private static string N(double d) => d.ToString("0.0", CultureInfo.InvariantCulture);
    private const string Head = "run;scene;fps;slowest_1_percent_fps;worst_ms;gpu_ms;cpu_ms;memory_mb;frames;heat;versions;setup";
    private static string TheFile
    {
        get
        {
            string folder = Path.Combine(Constants.DocumentsFolderPath, "benchmarks"), file = Path.Combine(folder, "orbit-benchmark.csv");
            string before = Path.Combine(folder, "kiln-benchmark.csv");   // its name until debug 914
            if (!File.Exists(file) && File.Exists(before))
                File.Copy(before, file);
            return file;
        }
    }

    private static void Save()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(TheFile)!);
        if (!File.Exists(TheFile))
            File.WriteAllText(TheFile, Head + "\n");
        File.AppendAllLines(TheFile, _results.Select(r => string.Join(';', r.Run, r.Scene, N(r.Fps), N(r.Low), N(r.Worst), N(r.Gpu), N(r.Cpu), r.MemoryMb, r.Frames, r.Heat, r.About, r.Setup)));
        (_shown, _lastRead) = (null, false);
    }

    private static List<SceneResult> Load()
    {
        var results = new List<SceneResult>();
        if (File.Exists(TheFile))
            foreach (var c in File.ReadLines(TheFile).Skip(1).Select(l => l.Split(';')).Where(c => c.Length == 12))
            {
                double D(int i) => double.TryParse(c[i], NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? d : 0;
                results.Add(new SceneResult(c[0], c[1], D(2), D(3), D(4), D(5), D(6), (long)D(7), (int)D(8), (int)D(9), c[10], c[11]));
            }
        return results;
    }

    private static string Text(SceneResult r, SceneResult? old = null) =>
        $"{All.FirstOrDefault(s => s.Id == r.Scene)?.Name ?? r.Scene}: {N(r.Fps)} fps{(old == null ? "" : $" ({(r.Fps / old.Fps - 1) * 100:+0;-0;0} %)")}, slowest {N(r.Low)} fps, graphics {N(r.Gpu)} ms";

    private static bool _lastRead;
    private static (List<SceneResult> Run, List<SceneResult> Before)? _lastRun;

    private static (List<SceneResult> Run, List<SceneResult> Before)? Last()
    {
        if (_lastRead)
            return _lastRun;
        _lastRun = null;
        var all = Load();
        if (all.Count > 0)
        {
            var last = all.Where(r => r.Run == all[^1].Run).ToList();
            var before = all.Where(r => r.Run != last[0].Run && r.Setup == last[0].Setup).ToList();
            _lastRun = (last, before.Where(r => r.Run == before[^1].Run).ToList());
        }
        _lastRead = true;
        return _lastRun;
    }

    // "2026-12-26 13:53:16" as "26 Dec 2026, 13:53"
    public static string Day(string run) =>
        DateTime.TryParseExact(run, "yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out var t) ? t.ToString("d MMM yyyy, HH:mm", CultureInfo.InvariantCulture) : run;

    // The tab's lines; all of them only when the results' own screen does not work
    private static IReadOnlyList<string>? _shown;

    public static IReadOnlyList<string> Shown
    {
        get
        {
            if (_shown != null)
                return _shown;
            try
            {
                if (Last() is not var (last, before))
                    return _shown = [];
                if (Changes.IsOn(nameof(ResultsScreen)))   // one line: the button beside it shows the rest
                    return _shown = [$"Last run {Day(last[0].Run)}: {N(last.Average(r => r.Fps))} fps on average."];
                var lines = new List<string> { $"{last[0].Run}: {last[0].Setup}" };
                lines.AddRange(last.Select(r => Text(r, before.FirstOrDefault(b => b.Scene == r.Scene))));
                if (before.Count > 0)
                    lines.Add($"Percent: against {before[0].Run} ({before[0].About}).");
                return _shown = lines;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                return _shown = [$"The results could not be read: {e.Message}"];
            }
        }
    }

    // ---- the driver's numbers (KsaFrameStats, ../src/ksa.m; the last two are ours: totals that count while they are asked for)
    [StructLayout(LayoutKind.Sequential)]
    private struct Stats
    {
        public ulong Present;
        public double FrameMs, GpuMs;
        public uint Draws, Dispatches, Passes, Submits;
        public long AllocatedMb;
        public int ThermalState;
        public uint ShadersCompiled, PipelinesCreated, Width, Height, Reserved;
        public long FootprintMb;
        public double DisplayMs, GpuTotalMs, ThreadTotalMs;
    }

    [DllImport(Driver.Library)]
    private static extern uint ksaMtlFrameStats(ref Stats stats, uint size);
    [DllImport(Driver.Library)]
    private static extern void ksaMtlScreenshot([MarshalAs(UnmanagedType.LPUTF8Str)] string name);
    [DllImport(Driver.Library)]
    private static extern void ksaMtlMarker([MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.U1)] bool begin);

    private static Stats Read()
    {
        var stats = new Stats();
        ksaMtlFrameStats(ref stats, (uint)Marshal.SizeOf<Stats>());
        return stats;
    }
}
