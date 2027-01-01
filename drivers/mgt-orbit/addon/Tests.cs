using System;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using HarmonyLib;
using KSA;

namespace MgtOrbit;

// Test runs only, never in the app: with MGT_ORBIT_BENCH naming a folder that holds the Mac port's benchmark (its
// KsaMetal.Benchmark.dll in Benchmark/, KsaPort.Common.dll in Hooks/), it plays the run KSA_BENCH_OUT describes: fixed places,
// pictures, times. Found by name, so this library needs nothing of it.
[Change(Phase.Last)]
internal static class Tests
{
    public static string Apply(Harmony harmony)
    {
        if (Environment.GetEnvironmentVariable("MGT_ORBIT_BENCH") is not { Length: > 0 } folder)
            return "off";
        var common = AssemblyLoadContext.Default.LoadFromAssemblyPath(Path.Combine(folder, "Hooks", "KsaPort.Common.dll"));
        NativeLibrary.SetDllImportResolver(common, (name, _, _) =>
            name is "libvulkan.1.dylib" or "libc" && NativeLibrary.TryLoad(Driver.Library, out var library) ? library : 0);
        var runs = AssemblyLoadContext.Default.LoadFromAssemblyPath(Path.Combine(folder, "Benchmark", "KsaMetal.Benchmark.dll"))
            .GetType("KsaMetal.Benchmark.Runs", true)!;
        HarmonyMethod Of(string name) => new(AccessTools.Method(runs, name));
        harmony.Patch(Find.Method(typeof(Program), "OnFrame", typeof(double), typeof(double)), postfix: Of("AfterFrame"));
        harmony.Patch(Find.Method(typeof(Universe), "GetJobSimStep", typeof(double)), prefix: Of("BeforeStep"));
        harmony.Patch(Find.Method(typeof(InputEvents), "ApplyInputEvents"), postfix: Of("AfterGameEvents"));
        static HarmonyMethod? Maybe(MethodInfo? m) => m == null ? null : new HarmonyMethod(m);
        Action<string> log = Changes.Log;
        Func<string> summary = () => Changes.All;
        Action<MethodBase, MethodInfo?, MethodInfo?, MethodInfo?> patch = (target, before, after, code) => harmony.Patch(target, Maybe(before), Maybe(after), Maybe(code));
        Func<Type, string, Type[], MethodInfo> method = (type, name, parameters) => Find.Method(type, name, parameters);
        Func<string, bool> pick = Tab.Pick;
        return (string)AccessTools.Method(runs, "Install").Invoke(null, [log, summary, null, patch, method, pick])!;
    }
}
