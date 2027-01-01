using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using Brutal.ImGuiApi;
using Brutal.Numerics;
using HarmonyLib;
using KSA;

namespace MgtOrbit;

// The MGT Orbit tab in the game's settings (Esc), first in the list, drawn with the game's own widgets (Rows: Levels.cs). It
// takes part in the game's pending changes: the marks, Apply, Discard, Reset, Close and "restart required". The game edits a
// copy of its settings (GameSettings._temporary), made anew when the window opens and by Apply, Discard and Reset; our
// pending choice goes with that copy, and the copy's Save writes ours too. The way into the window and the row's control
// follow the native Mac port's tab (src/game/hooks/tab/, MIT).
[Change(Phase.Last)]
internal static class Tab
{
    private const int Number = 100;   // our tab in the game's enum of tabs, past its own
    private const string Label = "MGT ORBIT";

    private static Type _tabs = null!;
    private static FieldInfo _openTab = null!, _temporary = null!, _order = null!, _labels = null!, _marks = null!;
    private static Array _ourOrder = null!;
    public static string[] OurLabels = [];
    public static bool[] OurMarks = [];

    private static Row[] _rows = [];
    private static object? _copy;   // the game's copy _pending belongs to
    private static Choice _pending = Settings.Defaults;
    private static bool _reset;
    private static Dictionary<string, string> _started = [];   // the game's settings that hold from its start, as they were then

    public static string Apply(Harmony harmony)
    {
        var window = typeof(GameSettings);
        _tabs = AccessTools.Inner(window, "SettingsTab") ?? throw new Skip("GameSettings.SettingsTab not found");
        _openTab = Find.Field(window, "_openTab");
        _temporary = Find.Field(window, "_temporary");
        _order = Find.Field(window, "_navRailOrder");
        _labels = Find.Field(window, "_navRailLabels");
        _marks = Find.Field(window, "_navRailPendingFlags");
        _rows = Levels.Rows();
        // The list of tabs with ours first, so that the window opens on it: the game's arrays are read-only, so what
        // reads them reads these
        var order = (Array)_order.GetValue(null)!;
        _ourOrder = Array.CreateInstance(_tabs, order.Length + 1);
        _ourOrder.SetValue(Enum.ToObject(_tabs, Number), 0);
        Array.Copy(order, 0, _ourOrder, 1, order.Length);
        OurLabels = [Label, .. (string[])_labels.GetValue(null)!];
        OurMarks = new bool[order.Length + 1];
        HarmonyMethod Of(string name) => new(typeof(Tab), name);
        foreach (var name in new[] { "RefreshNavRailPendingFlags", "HasAnyTabChanged", "DrawFooter" })
            harmony.Patch(Find.Method(window, name), transpiler: Of(nameof(ListCode)));
        harmony.Patch(Find.Method(window, nameof(GameSettings.OnDrawUi)), transpiler: Of(nameof(WindowCode)));
        harmony.Patch(Find.Method(window, "DrawFooter"), transpiler: Of(nameof(ResetCode)));
        harmony.Patch(Find.Method(window, "IsTabChanged"), postfix: Of(nameof(AfterIsTabChanged)));
        harmony.Patch(Find.Method(window, "RequiresRestartOnApply"), postfix: Of(nameof(AfterRequiresRestart)));
        harmony.Patch(Find.Method(window, nameof(GameSettings.Save)), postfix: Of(nameof(AfterSave)));
        return "on";
    }

    // ---- the way into the window
    private static object Order() => _ourOrder;

    private static IEnumerable<CodeInstruction> ListCode(IEnumerable<CodeInstruction> instructions, MethodBase original)
    {
        bool found = false;
        foreach (var i in instructions)
        {
            if (i.LoadsField(_order))
            {
                yield return new CodeInstruction(OpCodes.Call, AccessTools.Method(typeof(Tab), nameof(Order))).MoveLabelsFrom(i);
                yield return new CodeInstruction(OpCodes.Castclass, _tabs.MakeArrayType());
            }
            else if (i.LoadsField(_labels) || i.LoadsField(_marks))
                yield return new CodeInstruction(OpCodes.Ldsfld, AccessTools.Field(typeof(Tab), i.LoadsField(_labels) ? nameof(OurLabels) : nameof(OurMarks))).MoveLabelsFrom(i);
            else
            {
                yield return i;
                continue;
            }
            found = true;
        }
        if (!found)
            throw new Skip($"{original.Name} no longer reads the list of tabs");
    }

    // Our rows once the window's content has begun: the game's own tabs draw nothing while ours is open
    private static IEnumerable<CodeInstruction> WindowCode(IEnumerable<CodeInstruction> instructions, MethodBase original)
    {
        var code = ListCode(instructions, original).ToList();
        int name = Find.Once(code, i => i.Is(OpCodes.Ldstr, "SettingsContent"), "the settings window's content");
        var begin = AccessTools.GetDeclaredMethods(typeof(ConsoleStyle)).Where(m => m.Name == nameof(ConsoleStyle.BeginBody)).ToList();
        int call = Find.Next(code, i => begin.Any(i.Calls), "the content's BeginBody", name);
        code.Insert(call + 1, new CodeInstruction(OpCodes.Call, AccessTools.Method(typeof(Tab), nameof(Draw))));
        return code;
    }

    private static IEnumerable<CodeInstruction> ResetCode(IEnumerable<CodeInstruction> instructions)
    {
        var code = instructions.ToList();
        var defaults = Find.Getter(typeof(GameSettings), "Default");
        code.Insert(Find.Once(code, i => i.Calls(defaults), "Reset's defaults") + 1, new CodeInstruction(OpCodes.Call, AccessTools.Method(typeof(Tab), nameof(Reset))));
        return code;
    }

    private static void Reset() => _reset = true;

    // ---- the game's pending changes
    private static GameSettings? Sync()
    {
        var copy = _temporary.GetValue(null);
        if (!ReferenceEquals(copy, _copy))
        {
            if (_started.Count == 0)
                _started = Levels.ReadAtStart(GameSettings.Current);
            _copy = copy;
            _pending = _reset ? Settings.Defaults : Settings.Saved;
            _reset = false;
        }
        return copy as GameSettings;
    }

    private static bool Open(object? tab) => Convert.ToInt32(tab, CultureInfo.InvariantCulture) == Number;

    // The shadow cascade count is the one game setting of our levels that no tab of the game's shows: a change of it counts here
    private static void AfterIsTabChanged(object[] __args, ref bool __result)
    {
        if (Open(__args[0]))
            __result = Sync() is { } game && (_pending != Settings.Saved || game.Graphics.ShadowMapCascadeCount != GameSettings.Current.Graphics.ShadowMapCascadeCount);
    }

    private static void AfterRequiresRestart(object __instance, ref bool __result)
    {
        if (ReferenceEquals(__instance, Sync()) && _pending.SpeedUps != Settings.Saved.SpeedUps && _pending.SpeedUps != Settings.Started.SpeedUps)
            __result = true;   // (some of the speed-ups; all else of ours holds at once)
    }

    // The window's Apply. When something needs a restart, the game saves everything and rebuilds nothing: ours is asked for here
    private static void AfterSave(object __instance)
    {
        if (!ReferenceEquals(__instance, _copy) || _pending == Settings.Saved && _pending == Settings.Running)
            return;
        try
        {
            Settings.Save(_pending);
            Changes.Log($"saved: {_pending}");
            Settings.Use();
            Program.ScheduleRendererRebuild();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Changes.Log($"not saved: {e.Message}");
            TimedAlert.CreateWarning("MGT Orbit's settings could not be saved");
        }
    }

    // ---- test runs: clicks from a script, "graphics:low", or "save" for Apply; taken when the rows are drawn next
    private static readonly List<string> Picks = [];

    public static bool Pick(string id)
    {
        if (!GameSettings.Show)
            return false;
        Picks.Add(id);
        return true;
    }

    private static void TakePicks(GameSettings game)
    {
        foreach (var id in Picks)
        {
            if (id == "save")
            {
                ApplyLikeTheWindow(game);
                continue;
            }
            if (id == "benchmark:run")
            {
                Benchmark.Start();
                continue;
            }
            if (id == "benchmark:results")
            {
                Changes.Log($"tab: results shown: {Benchmark.ShowResults()}");
                continue;
            }
            var p = id.Split(':');
            var row = _rows.FirstOrDefault(r => r.Key == p[0] && r.Levels.Any(l => l.Id == p[1]));
            var why = row == null ? "is not there" : row.Blocked(_pending);
            if (why == null)
                _pending = row!.Pick(p[1], game, _pending);
            Changes.Log($"tab: {id} {why ?? "picked"}; now {string.Join(", ", _rows.Select(r => $"{r.Label} {r.Now(game, _pending) ?? "custom"}"))}");
        }
        Picks.Clear();
    }

    // What the window's Apply does (DrawFooter), with "later" as the answer when it asks for a restart
    private static void ApplyLikeTheWindow(GameSettings game)
    {
        if ((bool)AccessTools.Method(typeof(GameSettings), "RequiresRestartOnApply").Invoke(game, null)!)
        {
            Changes.Log("tab: the game asks for a restart");
            AccessTools.Method(typeof(GameSettings), "SaveChanges").Invoke(null, null);
            return;
        }
        AccessTools.PropertySetter(typeof(GameSettings), "Current").Invoke(null, [game]);
        AccessTools.Method(typeof(GameSettings), "Apply", Type.EmptyTypes).Invoke(game, null);
        game.Save();
        Program.ScheduleRendererRebuild();
    }

    // A test without the window: these rows' levels picked ("metalfx:off+type:spatial"), then applied
    public static void Switch(string picks)
    {
        // (the constructor the window uses for its copy: from the settings in use and the mods)
        var make = AccessTools.GetDeclaredConstructors(typeof(GameSettings)).Single(c => !c.IsStatic && c.GetParameters().Length == 2);
        object Copy() => make.Invoke([GameSettings.Current, ModLibrary.Manifest]);
        var copy = Copy();
        _temporary.SetValue(null, copy);
        Sync();
        Picks.AddRange(picks.Split('+'));
        Picks.Add("save");
        TakePicks((GameSettings)copy);
        _temporary.SetValue(null, Copy());
    }

    // ---- drawing
    private static void Draw()
    {
        if (!Open(_openTab.GetValue(null)) || Sync() is not { } game)
            return;
        Title();
        foreach (var row in _rows)
            Draw(row, game);
        TakePicks(game);
        if (_pending.MetalFx != "off" && RenderScale.Output is { X: > 0, Y: > 0 } shown)
        {
            float s = (float)_pending.Scale;
            Gap(6f);
            Small($"3D view {Math.Min((int)MathF.Round(RenderScale.Window.X * s), shown.X)} x {Math.Min((int)MathF.Round(RenderScale.Window.Y * s), shown.Y)}, shown at {shown.X} x {shown.Y}.");
        }
        DrawBenchmark();
    }

    // The Graphics and Ray Tracing levels and ours, as the game runs them now, for the benchmark's results
    public static string Describe() => string.Join(", ", _rows.Select(r =>
        $"{r.Label} {r.Now(GameSettings.Current, Settings.Running) ?? "custom"}{(Waits(r) ? " (part of it after a restart)" : "")}"));

    private static bool Waits(Row row) => _started.Count > 0 && Levels.Waits(row, GameSettings.Current, Settings.Running, _started);

    private const string RunHelp = "Six fixed scenes in a world of their own, about two minutes. Your flight comes back afterwards; Esc stops it. VSync is off while it runs.";
    private static readonly Row RunRow = new("benchmark", "Benchmark", RunHelp, [new("run", "Run Benchmark", RunHelp)], (_, _) => null, (_, _, c) => c, _ => null);
    private static readonly Row RunRowWithResults = RunRow with { Levels = [.. RunRow.Levels, new("results", "Show Results", "The last run, scene by scene.")] };

    private static void DrawBenchmark()
    {
        if (!Changes.Works(nameof(Benchmark)))
            return;
        Gap(16f);
        var row = Benchmark.Shown.Count > 0 && Changes.IsOn(nameof(ResultsScreen)) ? RunRowWithResults : RunRow;
        ConsoleWidgets.BeginRow(row.Label);
        var column = ImGui.GetCursorScreenPos();
        float each = row.Levels.Max(l => Width(l.Label)) + 20f * ConsoleStyle.EffectiveInterfaceScale;
        var (over, clicked) = Segments(row, new float2(column.X + ConsoleWidgets.RowControlWidth - each * row.Levels.Length, column.Y), each, null, false, !Benchmark.Running);
        bool hovered = ConsoleWidgets.RowHovered;
        ConsoleWidgets.EndRow();
        if (hovered)
            ConsoleWidgets.Tooltip(Wrap(over ?? row.Help));
        foreach (var line in Benchmark.Shown)
            Small(line);
        if (clicked == "run")
            Benchmark.Start();
        else if (clicked == "results")
            Benchmark.ShowResults();
    }

    private static readonly string[] Wordmark =
    [
        @" __  __    ___   _____      ___    ___   ___   ___   _____ ",
        @"|  \/  |  / __| |_   _|    / _ \  | _ \ | _ ) |_ _| |_   _|",
        @"| |\/| | | (_ |   | |     | (_) | |   / | _ \  | |    | |  ",
        @"|_|  |_|  \___|   |_|      \___/  |_|_\ |___/ |___|   |_|  ",
    ];

    private static string? _version;

    public static string Version()
    {
        try
        {
            return _version ??= File.ReadLines(Path.Combine(Changes.Folder, "VERSION")).FirstOrDefault(l => l.StartsWith("version=", StringComparison.Ordinal))?[8..] ?? "MGT Orbit";
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return _version = "MGT Orbit";
        }
    }

    private static void Title()
    {
        float s = ConsoleStyle.EffectiveInterfaceScale;
        var at = ImGui.GetCursorScreenPos() + new float2(ConsoleWidgets.RowLabelInsetPx, 6f * s);
        ConsoleStyle.PushLabelFont(13f / 15f);
        float line = MathF.Round(ImGui.GetFontSize() * 0.87f);
        // The letters need a font of one width; with another (the player can choose), the words alone
        string[] title = ImGui.CalcTextSize("i").X == ImGui.CalcTextSize("M").X ? Wordmark : [Label];
        for (int i = 0; i < title.Length; i++)
            ImGui.GetWindowDrawList().AddText(at + new float2(0f, line * i), ConsoleStyle.ApplyAlpha(ConsoleStyle.TextPrimaryU32), title[i]);
        ConsoleStyle.PopFont();
        ImGui.Dummy(new float2(0f, 6f * s + line * title.Length));
        Small($"{Version()} · {Changes.Summary}");
        Small("Apply uses the changes at once. Ray Tracing and parts of Graphics need a restart: the game asks for it then.");
        Gap(16f);
    }

    private static void Gap(float height) =>
        ImGui.Dummy(new float2(0f, Math.Max(0f, height * ConsoleStyle.EffectiveInterfaceScale - ImGui.GetStyle().ItemSpacing.Y)));

    // A muted line in the small font (ImGui takes a printf format: a % is doubled)
    internal static void Small(string text)
    {
        ImGui.SetCursorScreenPos(ImGui.GetCursorScreenPos() + new float2(ConsoleWidgets.RowLabelInsetPx, 0f));
        ConsoleStyle.PushSignatureFont();
        ImGui.PushStyleColor(ImGuiCol.Text, in ConsoleStyle.TextMuted);
        ImGui.TextWrapped(text.Replace("%", "%%"));
        ImGui.PopStyleColor();
        ConsoleStyle.PopFont();
    }

    private static float Width(string text)
    {
        ConsoleStyle.PushLabelFont();
        float width = ImGui.CalcTextSize(text).X;
        ConsoleStyle.PopFont();
        return width;
    }

    private static void Draw(Row row, GameSettings game)
    {
        string? now = row.Now(game, _pending), saved = row.Now(GameSettings.Current, Settings.Saved), blocked = row.Blocked(_pending);
        bool changed = now != saved;
        ConsoleStyle.PushDisabled(blocked != null);
        if (changed)
            ConsoleWidgets.BeginPendingRow(row.Label, "");
        else
            ConsoleWidgets.BeginRow(row.Label);
        // The control is as wide as its labels need, at the row's right end
        var column = ImGui.GetCursorScreenPos();
        float each = row.Levels.Max(l => Width(l.Label)) + 20f * ConsoleStyle.EffectiveInterfaceScale, gap = ConsoleWidgets.GhostControlGapPx;
        float labelEnd = ConsoleWidgets.RowMin.X + ConsoleWidgets.RowLabelInsetPx + Width(row.Label) + gap;
        var at = new float2(MathF.Max(column.X + ConsoleWidgets.RowControlWidth - each * row.Levels.Length, labelEnd), column.Y);
        string note = now == null ? "custom" : !changed && blocked == null && Waits(row) ? row.Key == "graphics" ? "partly after a restart" : "after a restart" : "";
        if (note.Length > 0)
        {
            ConsoleStyle.PushValueFont();
            var size = ImGui.CalcTextSize(note);
            var pos = new float2(at.X - gap - size.X, at.Y + (ConsoleStyle.FrameHeightPx - size.Y) * 0.5f);
            if (pos.X > labelEnd)
                ImGui.GetWindowDrawList().AddText(in pos, ConsoleStyle.ApplyAlpha(ConsoleStyle.TextMutedU32), note);
            ConsoleStyle.PopFont();
        }
        var (over, clicked) = Segments(row, at, each, now, changed, blocked == null);
        if (clicked != null)
        {
            _pending = row.Pick(clicked, game, _pending);
            Changes.Log($"tab: {row.Label} {clicked} pending");
        }
        bool hovered = ConsoleWidgets.RowHovered;
        ConsoleWidgets.EndRow();
        ConsoleStyle.PopDisabled();
        if (hovered)
            ConsoleWidgets.Tooltip(Wrap((over ?? row.Help) + (blocked != null ? "\n\n" + blocked : "")).Replace("%", "%%"));
    }

    // The levels side by side: the help of the one under the mouse, and the one clicked
    private static (string? Over, string? Clicked) Segments(Row row, float2 at, float each, string? now, bool changed, bool enabled)
    {
        var draw = ImGui.GetWindowDrawList();
        var size = new float2(each, ConsoleStyle.FrameHeightPx);
        var end = at + new float2(each * row.Levels.Length, size.Y);
        uint Shade(uint colour) => ConsoleStyle.ApplyAlpha(colour);
        string? help = null, clicked = null;
        draw.AddRectFilled(in at, in end, Shade(ConsoleStyle.InsetU32), ConsoleStyle.FrameRoundingPx);
        for (int i = 0; i < row.Levels.Length; i++)
        {
            var level = row.Levels[i];
            var pos = at + new float2(each * i, 0f);
            ImGui.SetCursorScreenPos(in pos);
            if (!enabled)
                ImGui.Dummy(in size);
            else if (ImGui.InvisibleButton($"##Kiln_{row.Key}{i}", in size))
                clicked = level.Id;
            bool over = enabled && ImGui.IsItemHovered(), active = level.Id == now;
            if (over)
                help = level.Help;
            var corners = i == 0 ? ImDrawFlags.RoundCornersLeft : i == row.Levels.Length - 1 ? ImDrawFlags.RoundCornersRight : ImDrawFlags.RoundCornersNone;
            if (active || over)
                draw.AddRectFilled(in pos, pos + size, Shade(!active ? ConsoleStyle.RowHoverWashU32 : changed ? ConsoleStyle.PendingU32 : ConsoleStyle.ActiveToolU32), ConsoleStyle.FrameRoundingPx, corners);
            if (i > 0)
                draw.AddLine(pos, pos + new float2(0f, size.Y), Shade(ConsoleStyle.FrameU32), ConsoleStyle.WindowBorderThicknessPx);
            ConsoleStyle.PushLabelFont();
            draw.AddText(pos + (size - ImGui.CalcTextSize(level.Label)) * 0.5f, Shade(active ? ConsoleStyle.PanelU32 : over ? ConsoleStyle.TextPrimaryU32 : ConsoleStyle.TextLabelU32), level.Label);
            ConsoleStyle.PopFont();
        }
        draw.AddRect(in at, in end, Shade(changed ? ConsoleStyle.PendingU32 : ConsoleStyle.FrameU32), ConsoleStyle.FrameRoundingPx, ImDrawFlags.None, ConsoleStyle.WindowBorderThicknessPx);
        return (help, clicked);
    }

    // A tooltip is as wide as its longest line
    private static string Wrap(string text)
    {
        var lines = new List<string>();
        foreach (var part in text.Split('\n'))
        {
            var line = "";
            foreach (var word in part.Split(' '))
            {
                if (line.Length > 0 && line.Length + word.Length > 71)
                {
                    lines.Add(line);
                    line = "";
                }
                line += line.Length == 0 ? word : " " + word;
            }
            lines.Add(line);
        }
        return string.Join('\n', lines);
    }
}
