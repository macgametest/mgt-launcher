using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using HarmonyLib;

namespace MgtOrbit;

// The order the changes are made in: phase by phase, by name within one.
public enum Phase
{
    BeforeCallers,       // small methods that other changes' targets call: .NET can copy a small method into its caller for good
    Default,
    AfterRenderPatches,  // changes to Program.OnFrame, which compile it anew: after all that change what it calls
    Last,                // the settings tab, the tests
}

// A change to the game: a class with "static string Apply(Harmony)", which makes it and says how for the log. Switch: the
// property of Settings that turns it on (none: always on).
[AttributeUsage(AttributeTargets.Class)]
internal sealed class ChangeAttribute(Phase phase) : Attribute
{
    public Phase Phase { get; } = phase;
    public string? Switch { get; set; }
}

public enum State { On, Off, Skipped, Failed }

// Makes MGT Orbit's changes, in memory, with Harmony. Each stands alone: one that no longer fits the game (a KSA update moved
// what it changes: Skip) or fails is taken back whole, the log says so, and the game runs without it.
internal static class Changes
{
    private static readonly ConcurrentDictionary<string, (State State, string Text)> Made = new();

    public static string Folder { get; } = Path.GetDirectoryName(typeof(Changes).Assembly.Location)!;

    public static void Make()
    {
        Settings.Load();
        // For tests: names of changes to leave out, with commas
        var leaveOut = (Environment.GetEnvironmentVariable("MGT_ORBIT_OFF") ?? "").Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
        foreach (var (type, mark) in Types().Select(t => (Type: t, Mark: t.GetCustomAttribute<ChangeAttribute>())).Where(t => t.Mark != null)
                     .OrderBy(t => t.Mark!.Phase).ThenBy(t => t.Type.Name, StringComparer.Ordinal).ToList())
            Set(type.Name, leaveOut.Contains(type.Name) ? (State.Off, "left out for a test") : Try(type, mark!));
        Log(Summary);
    }

    // A type that names something a KSA update removed does not load; the others still do
    private static IEnumerable<Type> Types()
    {
        try
        {
            return typeof(Changes).Assembly.GetTypes();
        }
        catch (ReflectionTypeLoadException e)
        {
            Set("Add-on", (State.Failed, "a part did not load: " + string.Join("; ", e.LoaderExceptions.OfType<Exception>().Select(x => x.Message).Distinct())));
            return e.Types.OfType<Type>();
        }
    }

    private static (State, string) Try(Type type, ChangeAttribute mark)
    {
        var harmony = new Harmony("mgt.mgt-orbit." + type.Name);
        try
        {
            if (mark.Switch != null && typeof(Settings).GetProperty(mark.Switch)!.GetValue(null) is not true)
                return (State.Off, "off");
            var text = type.GetMethod("Apply", BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic, [typeof(Harmony)])!
                .CreateDelegate<Func<Harmony, string>>()(harmony);
            return (text.StartsWith("off", StringComparison.Ordinal) ? State.Off : State.On, text);
        }
        catch (Exception e)
        {
            harmony.UnpatchAll(harmony.Id);
            if (Skip.In(e) is { } skip)
                return (State.Skipped, $"skipped, this KSA version differs ({skip.Message})");
            Console.WriteLine(e);
            return (State.Failed, $"failed ({Describe(e)})");
        }
    }

    private static void Set(string name, (State State, string Text) made)
    {
        Made[name] = made;
        Log($"{name}: {made.Text}");
    }

    // A change that failed while the game runs, on any thread; its caller goes on as the game would without it
    public static void Fail(string name, Exception e)
    {
        if (Made.TryGetValue(name, out var was) && was.State == State.Failed)
            return;
        Console.WriteLine(e);
        Set(name, (State.Failed, $"failed while the game ran ({Describe(e)})"));
    }

    // A part of a change that the change does without when it does not fit
    public static void Optional(string what, Action apply)
    {
        try
        {
            apply();
        }
        catch (Exception e)
        {
            Log($"{what}: {(Skip.In(e) is { } skip ? $"off ({skip.Message})" : $"failed ({Describe(e)})")}");
        }
    }

    public static bool IsOn(string name) => Made.TryGetValue(name, out var made) && made.State == State.On;

    public static bool Works(string name) => Made.TryGetValue(name, out var made) && made.State is State.On or State.Off;

    // "24 changes, 17 on, 1 not with this KSA version", for the log and the tab
    public static string Summary
    {
        get
        {
            int on = Made.Values.Count(m => m.State == State.On), missing = Made.Values.Count(m => m.State is State.Skipped or State.Failed);
            return $"{Made.Count} changes, {on} on" + (missing > 0 ? $", {missing} not with this KSA version" : "");
        }
    }

    public static string All => string.Join("; ", Made.Select(m => $"{m.Key}: {m.Value.Text}"));

    public static string Describe(Exception e)
    {
        while (e.InnerException != null)
            e = e.InnerException;
        return $"{e.GetType().Name}: {e.Message}";
    }

    public static void Log(string message) => Console.WriteLine($"[kiln] add-on: {message}");
}
