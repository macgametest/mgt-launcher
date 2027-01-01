// From the native Kitten Space Agency Mac port (src/game/changes/features/PlumeShadows.cs, v6067.1, commit 7fb19cd; MIT, see LICENSE-ksa-macos-port.txt),
// changed for MGT Orbit.
using System.Globalization;
using System.Linq;
using HarmonyLib;
using KSA;

namespace MgtOrbit;

// Lighter Plume Shadows, lighter_plume_shadows (orbit-settings.toml): with the game's Plume trail shadows on, the game
// draws the smoke's density as seen from the sun into 8 shadow cascades of 384^2 out to 20 km, which the raymarch reads
// beside its own self-shadow samples and which cast the smoke's shadows on the ground. Lighter makes them 4 of 128^2 out
// to 3 km: on an M5, five games a side at the Balanced preset, the Mixed Test's liftoff, view from above and explosion
// 2-4 % faster (the other views within noise); the ground shadows are coarser and end 3 km from the camera. The
// self-shadow samples stay, so the smoke beyond the cascades is still shaded.
[Change(Phase.Default)]
internal static class PlumeShadows
{
    private static readonly double[] _shadows = [4, 128, 3000];

    public static string Apply(Harmony harmony)
    {
        harmony.Patch(Find.Method(typeof(VolumetricTrailShadowCascades), "CreateResources"),
            prefix: new HarmonyMethod(typeof(PlumeShadows), nameof(Prefix)));
        return "lighter below Graphics High, " + string.Join(',', _shadows.Select(v => v.ToString(CultureInfo.InvariantCulture)));
    }

    private static (int Count, int Resolution, float Distance)? _own;   // the game's, once ours took their place

    // Runs again at each rebuild of the renderer
    private static void Prefix(VolumetricTrailShadowCascades __instance)
    {
        if (!Settings.LighterPlumeShadows)
        {
            if (_own is { } own)
                (__instance.ShadowCascadeCount, __instance.ShadowCascadeResolution, __instance.ShadowCascadeMaxDistance) = own;
            return;
        }
        _own ??= (__instance.ShadowCascadeCount, __instance.ShadowCascadeResolution, __instance.ShadowCascadeMaxDistance);
        __instance.ShadowCascadeCount = (int)_shadows[0];
        __instance.ShadowCascadeResolution = (int)_shadows[1];
        __instance.ShadowCascadeMaxDistance = (float)_shadows[2];
    }
}
