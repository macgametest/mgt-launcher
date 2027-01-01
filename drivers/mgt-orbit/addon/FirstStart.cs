using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection.Emit;
using Brutal.ImGuiApi;
using HarmonyLib;
using KSA;

namespace MgtOrbit;

// Says on the game's loading screen that this start takes longer, while the driver converts the game's shaders: the first
// start, and one whose shaders are made again (a cleared cache, a new converter). Seen by the files the driver adds to its
// cache folder (IDM_SHADER_CACHE, a Mac path; drivers/kiln/src/convcache.cpp), which are only counted.
[Change(Phase.Default)]
internal static class FirstStart
{
    private const string Text = "First start: preparing the graphics. This takes about a minute; later starts are faster.";
    private const string Again = "Preparing the graphics again. This takes about a minute; later starts are faster.";
    private const int Few = 20;   // a new place or setting converts a few shaders at any start

    private static string _folder = "";
    private static int _before;
    private static string? _line;
    private static Loading? _loading;   // the start's loading screen: a later one says nothing
    private static long _next;

    public static string Apply(Harmony harmony)
    {
        if (Environment.GetEnvironmentVariable("IDM_SHADER_CACHE") is not { Length: > 0 } folder)
            return "off, no shader cache";
        // Wine's way to a Mac path without a drive letter
        _folder = folder.StartsWith('/') ? @"\\?\unix" + folder.Replace('/', '\\') : folder;
        // The launcher made the folder above it: not seen means this way does not work, not that nothing is ready
        if (!Directory.Exists(_folder[.._folder.LastIndexOf('\\')]))
            return "off, the shader cache is not to be seen";
        _before = Count();
        _line = _before < Few ? Text : null;
        harmony.Patch(Find.Method(typeof(Loading), "DrawUi"), transpiler: new HarmonyMethod(typeof(FirstStart), nameof(Code)));
        return $"on, {_before} shaders ready";
    }

    // The folder is the driver's to make: none yet is none ready
    private static int Count() => Directory.Exists(_folder) ? Directory.EnumerateFiles(_folder, "*.kc").Count() : 0;

    // Before the screen's window ends
    private static IEnumerable<CodeInstruction> Code(IEnumerable<CodeInstruction> instructions)
    {
        var code = instructions.ToList();
        var end = Find.Method(typeof(ImGui), nameof(ImGui.End));
        int at = Find.Once(code, i => i.Calls(end), "the loading screen's end");
        code.InsertRange(at, [new CodeInstruction(OpCodes.Ldarg_0).MoveLabelsFrom(code[at]), new CodeInstruction(OpCodes.Call, AccessTools.Method(typeof(FirstStart), nameof(Draw)))]);
        return code;
    }

    private static void Draw(Loading loading)
    {
        try
        {
            if ((_loading ??= loading) != loading)
                return;
            if (_line == null && Stopwatch.GetTimestamp() is var now && now >= _next)
            {
                _next = now + Stopwatch.Frequency;
                if (Count() >= _before + Few)
                    _line = Again;
            }
            if (_line == null)
                return;
            ImGui.SetCursorPosY(ImGui.GetWindowHeight() * 0.8f);   // below the game's list of what it loads
            SetupTaskBase.Text(_line, TextAlignment.Center);
        }
        catch (Exception e)
        {
            _loading = null;
            _line = null;
            _next = long.MaxValue;
            Changes.Fail(nameof(FirstStart), e);
        }
    }
}
