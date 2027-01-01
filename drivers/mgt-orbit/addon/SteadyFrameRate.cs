using System;
using System.Runtime.InteropServices;
using HarmonyLib;

namespace MgtOrbit;

// Steady frame rate: the driver does it (steady_stays in swap.m, ../kiln-src.patch). It reads IDM_KSA_STEADY in the Mac's
// environment at every frame, so it can be switched while the game runs.
[Change(Phase.Default)]
internal static class SteadyFrameRate
{
    [DllImport(Driver.Library)]
    private static extern int ksaBridgeSetenv([MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.LPUTF8Str)] string? value);

    public static bool On { get; private set; }

    public static string Apply(Harmony harmony)
    {
        if (Settings.Running.Steady)
            Set(true);
        return On ? "on" : "off";
    }

    public static void Set(bool on)
    {
        if (ksaBridgeSetenv("IDM_KSA_STEADY", on ? "1" : "0") != 0)
            throw new InvalidOperationException("the driver's environment could not be set");
        On = on;
    }
}
