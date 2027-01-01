using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using Brutal.GlfwApi;
using Brutal.ImGuiApi;
using Brutal.Numerics;
using HarmonyLib;
using KSA;
using RenderCore.Input;

namespace MgtOrbit;

// The benchmark's results (Benchmark.cs) in a window of the game's own kind. A change of its own: where a KSA update no longer
// lets it work, the benchmark runs as before and the tab shows the results as lines.
[Change(Phase.Last)]
internal static class ResultsScreen
{
    private static ResultsPopup? _popup;

    // The window's code is compiled here, at the start: what it needs of the game and does not find shows now, not after a run
    public static string Apply(Harmony harmony)
    {
        foreach (var method in typeof(ResultsPopup).GetMethods(BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly))
            if (!method.IsAbstract)
                RuntimeHelpers.PrepareMethod(method.MethodHandle);
        return "on";
    }

    public static bool Open => _popup is { Active: true };

    public static void Show(List<SceneResult> run, List<SceneResult> before, Func<string, string> name)
    {
        if (!Open)
            _popup = new ResultsPopup(run, before, name);
    }

    // Test runs: Run Again, or Esc the way the game passes it on
    public static void Press(bool again)
    {
        if (again)
            _popup?.Done(true);
        else
            Changes.Log($"benchmark: Esc taken: {Popup.OnKeyAll(new GlfwKeyEvent(Program.GetWindow(), GlfwKeyAction.Press, GlfwKey.Escape, default))}, results shown: {Open}");
    }

    // Test runs: the game shows one such window at a time, and its Welcome waits for a click that never comes
    public static void CloseOthers()
    {
        foreach (var popup in (List<Popup>)Find.Field(typeof(Popup), "Popups").GetValue(null)!)
            if (popup != _popup)
                AccessTools.Field(typeof(Popup), "Active").SetValue(popup, false);
    }
}

internal sealed class ResultsPopup : Popup, IKeyListener
{
    private sealed record Line(string Name, float Share, string[] Cells);

    // Right edges of the number columns, as shares of the width; the bar is between the names and the first
    private static readonly (string Head, float Right)[] Columns = [("fps", 0.47f), ("Slowest 1 %", 0.62f), ("Graphics", 0.75f), ("Processor", 0.88f), ("Change", 1f)];
    private const float BarLeft = 0.13f, BarRight = 0.38f;

    private readonly string _average, _limit, _day, _setup, _foot, _versions;
    private readonly List<Line> _lines;
    private readonly int _shown;

    public ResultsPopup(List<SceneResult> run, List<SceneResult> before, Func<string, string> name)
    {
        double most = run.Max(r => r.Fps);
        _lines = run.Select(r => new Line(name(r.Scene), (float)(r.Fps / most),
            [N(r.Fps), N(r.Low), $"{N(r.Gpu)} ms", $"{N(r.Cpu)} ms", before.FirstOrDefault(b => b.Scene == r.Scene) is { Fps: > 0 } b ? Percent(r.Fps / b.Fps) : "-"])).ToList();
        _shown = before.Count > 0 ? Columns.Length : Columns.Length - 1;   // nothing to compare with: no Change
        _average = $"{N(run.Average(r => r.Fps))} fps";
        _day = Benchmark.Day(run[0].Run);
        // What a frame waited for: the part that worked for nearly all of its time
        int graphics = run.Count(r => r.Gpu >= r.Cpu && r.Gpu * r.Fps >= 850), processor = run.Count(r => r.Cpu > r.Gpu && r.Cpu * r.Fps >= 850);
        string Of(int n) => n == run.Count ? "" : $" in {n} of {run.Count} scenes";
        _limit = $"average of {run.Count} scene{(run.Count == 1 ? "" : "s")}" +
                 (graphics > 0 && graphics >= processor ? $", limited by the graphics chip{Of(graphics)}" : processor > 0 ? $", limited by the processor{Of(processor)}" : "");
        // "Graphics high" as "Graphics High"
        _setup = string.Join(" · ", run[0].Setup.Split(", ").Select(s => new Regex("(?<= )[a-z]").Replace(s, m => m.Value.ToUpperInvariant(), 1)));
        bool same = before.Count > 0 && before.Select(r => r.Scene).Order().SequenceEqual(run.Select(r => r.Scene).Order());
        _versions = before.Count == 0 || before[0].About == run[0].About ? run[0].About : $"{run[0].About}. Then: {before[0].About}";
        _foot = before.Count == 0 ? "First run with these settings."
            : $"Change: against {Benchmark.Day(before[0].Run)}, same settings{(same ? $", {Percent(run.Average(r => r.Fps) / before.Average(r => r.Fps))} on average" : "")}.";
    }

    private static string N(double d) => d.ToString("0.0", CultureInfo.InvariantCulture);
    private static string Percent(double ratio) => ((ratio - 1) * 100).ToString("+0;-0;0", CultureInfo.InvariantCulture) + " %";

    public void Done(bool again)
    {
        if (!Active)
            return;
        Active = false;
        Benchmark.Closed(again);
    }

    public bool OnKey(GlfwKeyEvent e)
    {
        if (e.Key != GlfwKey.Escape || e.Action != GlfwKeyAction.Press)
            return false;
        Done(false);
        return true;
    }

    protected override void OnDrawUi()
    {
        bool open = false;
        try
        {
            float s = ConsoleStyle.EffectiveInterfaceScale;
            open = BeginConsoleModalSized(WindowId, "BENCHMARK RESULTS", new float2(760f * s, 200f * s), true, ModalHeight.FitContent);
            if (!open)
                return;
            ConsoleStyle.BeginBody();
            ConsoleStyle.PushWidgetStyle();
            Body(s);
            EndConsoleBody();
            Buttons();
        }
        catch (Exception e)
        {
            Changes.Fail(nameof(ResultsScreen), e);
            Done(false);
        }
        finally
        {
            if (open)
                EndConsoleModal();
        }
    }

    private void Buttons()
    {
        ConsoleStyle.BeginFooter();
        ConsoleStyle.FooterRightAlign(ConsoleWidgets.ButtonWidth("Run Again") + ConsoleWidgets.ButtonWidth("Close") + ImGui.GetStyle().ItemSpacing.X);
        bool again = ConsoleWidgets.Button("Run Again");
        ImGui.SameLine();
        bool close = ConsoleWidgets.PrimaryButton("Close");
        ConsoleStyle.EndFooter();
        if (again || close)
            Done(again);
    }

    private void Body(float s)
    {
        var draw = ImGui.GetWindowDrawList();
        float left = ImGui.GetCursorScreenPos().X + ConsoleWidgets.RowLabelInsetPx, width = ConsoleStyle.ContentAvailWidth() - 2f * ConsoleWidgets.RowLabelInsetPx;
        uint strong = ConsoleStyle.ApplyAlpha(ConsoleStyle.TextPrimaryU32), label = ConsoleStyle.ApplyAlpha(ConsoleStyle.TextLabelU32), muted = ConsoleStyle.ApplyAlpha(ConsoleStyle.TextMutedU32);
        uint line = ConsoleStyle.ApplyAlpha(ConsoleStyle.HairlineU32), well = ConsoleStyle.ApplyAlpha(ConsoleStyle.InsetU32), bar = ConsoleStyle.ApplyAlpha(ConsoleStyle.ActiveToolU32);

        // The average, what limits it, the day at the right
        var at = ImGui.GetCursorScreenPos();
        ConsoleStyle.PushLabelFont(1.9f);
        var big = ImGui.CalcTextSize(_average);
        draw.AddText(new float2(left, at.Y), strong, _average);
        ConsoleStyle.PopFont();
        ConsoleStyle.PushSignatureFont();
        float small = ImGui.GetFontSize(), baseline = at.Y + big.Y - small * 1.35f;
        draw.AddText(new float2(left + big.X + 12f * s, baseline), muted, _limit);
        draw.AddText(new float2(left + width - ImGui.CalcTextSize(_day).X, baseline), muted, _day);
        ConsoleStyle.PopFont();
        ImGui.Dummy(new float2(0f, big.Y + 2f * s));
        Tab.Small(_setup);
        ImGui.Dummy(new float2(0f, 8f * s));

        // The scenes
        void Right(float y, uint colour, string text, float right) => draw.AddText(new float2(left + width * right - ImGui.CalcTextSize(text).X, y), colour, text);
        at = ImGui.GetCursorScreenPos();
        ConsoleStyle.PushSignatureFont();
        draw.AddText(new float2(left, at.Y), muted, "Scene");
        foreach (var (head, right) in Columns.Take(_shown))
            Right(at.Y, muted, head, right);
        ConsoleStyle.PopFont();
        float y = MathF.Round(at.Y + small * 1.6f), row = MathF.Round(ConsoleStyle.FrameHeightPx * 1.15f);
        foreach (var l in _lines)
        {
            draw.AddLine(new float2(left, y), new float2(left + width, y), line, ConsoleStyle.WindowBorderThicknessPx);
            ConsoleStyle.PushLabelFont();
            float text = y + (row - ImGui.GetFontSize()) * 0.5f;
            draw.AddText(new float2(left, text), label, l.Name);
            ConsoleStyle.PopFont();
            var from = new float2(left + width * BarLeft, y + row * 0.36f);
            var to = new float2(left + width * BarRight, y + row * 0.64f);
            draw.AddRectFilled(from, to, well);
            draw.AddRectFilled(from, new float2(from.X + (to.X - from.X) * l.Share, to.Y), bar);
            ConsoleStyle.PushValueFont();
            text = y + (row - ImGui.GetFontSize()) * 0.5f;
            for (int i = 0; i < _shown; i++)
                Right(text, i == 0 ? strong : label, l.Cells[i], Columns[i].Right);
            ConsoleStyle.PopFont();
            y += row;
        }
        ImGui.Dummy(new float2(0f, y - at.Y + 8f * s));
        Tab.Small(_foot);
        Tab.Small(_versions);
    }
}
