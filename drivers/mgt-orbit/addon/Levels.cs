using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Reflection;
using HarmonyLib;
using KSA;

namespace MgtOrbit;

// One choice of a row: its name, what it does, and the game's own settings it stands for (none: only ours)
internal sealed record Level(string Id, string Label, string Help, IReadOnlyDictionary<string, string>? Game = null);

// The tab's rows. A row keeps nothing itself: picking a level sets the game's settings and ours it stands for, and the row
// shows the level the settings have now, or none ("custom").
internal sealed record Row(string Key, string Label, string Help, Level[] Levels,
    Func<GameSettings, Choice, string?> Now, Func<string, GameSettings, Choice, Choice> Pick, Func<Choice, string?> Blocked);

// The numbers of Low, Medium and Light come from the native Mac port's Performance and Balanced presets
// (src/shared/settings/TabPresets.cs, MIT); High is the game's own.
internal static class Levels
{
    private const string Cockpit = "IVARayTracing";
    private static readonly string[] Rays =
        [Cockpit, "RaytracedOpaqueReflectionResolutionScale", "RaytracedShadowResolutionScale", "RaytracedReflectionBounces", "RaytracedIndirectResolutionScale"];

    private static readonly Dictionary<string, string> Low = new()
    {
        ["AntiAliasingMethod"] = "Disabled", ["CascadedShadowMapFilter"] = "Pcf", ["CascadedShadowMapSize"] = "2048",
        ["ShadowMapCascadeCount"] = "4", ["TerrainShadowMapSize"] = "2048", ["MilkyWayQuality"] = "High", ["CloudUpscaling"] = "Low",
        ["CloudShadows"] = "Medium", ["Godrays"] = "false", ["GroundClutterShadowCasting"] = "false", ["PlumeTrailShadows"] = "false",
        ["ExplosionQuality"] = "Low", ["ExhaustUpscaling"] = "Low", ["ParticleQuality"] = "Low", ["AuroraQuality"] = "Low",
        ["AmbientOcclusionQuality"] = "Low", ["OceanSimQuality"] = "Low", ["KittenFurQuality"] = "Low", ["TerrainTextureCap"] = "2048",
    };

    private static readonly Dictionary<string, string> Medium = new(Low)
    {
        ["AntiAliasingMethod"] = "MultisampleX2", ["ShadowMapCascadeCount"] = "6", ["TerrainShadowMapSize"] = "4096",
        ["CloudUpscaling"] = "High", ["Godrays"] = "true", ["GroundClutterShadowCasting"] = "true", ["PlumeTrailShadows"] = "true",
        ["ExplosionQuality"] = "Medium", ["ExhaustUpscaling"] = "High", ["ParticleQuality"] = "High", ["AuroraQuality"] = "Medium",
        ["AmbientOcclusionQuality"] = "High", ["OceanSimQuality"] = "High", ["KittenFurQuality"] = "High", ["TerrainTextureCap"] = "0",
    };

    // The game reads these only while it starts: GameSettings.RequiresRestartOnApply's, and the cascade count (CascadeCount.cs)
    private static readonly string[] AtStart = ["CascadedShadowMapSize", "ShadowMapCascadeCount", "TerrainShadowMapSize", "TerrainTextureCap",
        .. Rays.Where(r => r != "RaytracedReflectionBounces")];

    public static Dictionary<string, string> ReadAtStart(GameSettings game) => AtStart.ToDictionary(k => k, k => Text(Field(k).GetValue(Owner(Field(k), game))));

    // Whether a part of what this row chose waits for the game's next start
    public static bool Waits(Row row, GameSettings game, Choice c, Dictionary<string, string> started) =>
        row.Key == "graphics" && c.SpeedUps != Settings.Started.SpeedUps ||
        ReadAtStart(game).Any(kv => kv.Value != started[kv.Key] && row.Levels.Any(l => l.Game?.ContainsKey(kv.Key) == true));

    // The 3D view's share of the window, each way
    private static readonly Dictionary<string, double> Scales = new() { ["performance"] = 0.5, ["balanced"] = 0.58, ["quality"] = 0.67, ["native"] = 1 };

    // Throws Skip when the game no longer has a setting or a value named here
    public static Row[] Rows()
    {
        var game = new GameSettings();
        var high = Low.Keys.ToDictionary(k => k, k => Text(Field(k).GetValue(Owner(Field(k), game))));
        Dictionary<string, string> Trace(params string[] v) => Rays.Zip(v).ToDictionary(p => p.First, p => p.Second);
        var full = Rays.Select(k => k == Cockpit ? "true" : Text(Field(k).GetValue(Owner(Field(k), game)))).ToArray();
        var speed = new Dictionary<string, string> { ["low"] = "all", ["medium"] = "some", ["high"] = "none" };

        Level[] graphics =
        [
            new("low", "Low", "The fastest: simpler shadows, clouds and effects, no light shafts, smaller planet textures.", Low),
            new("medium", "Medium", "Faster, with little visible change.", Medium),
            new("high", "High", "The game's own settings.", high),
        ];
        Level[] rays =
        [
            new("off", "Off", "The game's ordinary light in the cockpit.", new Dictionary<string, string> { [Cockpit] = "false" }),
            new("light", "Light", "Half size, one reflection.", Trace("true", "50", "50", "1", "25")),
            new("medium", "Medium", "Three quarter size, two reflections.", Trace("true", "75", "75", "2", "50")),
            new("high", "High", "The game's own ray tracing at full size.", Trace(full)),
        ];
        foreach (var (key, value) in graphics.Concat(rays).SelectMany(l => l.Game!))
            if (Parse(Field(key), value) == null)
                throw new Skip($"{key} has no value {value}");

        return
        [
            new("graphics", "Graphics", "Shadows, clouds, effects and planet textures together. Single settings are in the game's own tabs.", graphics,
                (g, c) => graphics.FirstOrDefault(l => Has(g, l) && c.SpeedUps == speed[l.Id])?.Id,
                (id, g, c) => { Set(g, graphics.First(l => l.Id == id)); return c with { SpeedUps = speed[id] }; },
                _ => null),
            new("rays", "Ray Tracing", "Real light, shadows and reflections inside the cockpit. The rest of the game has none.", rays,
                (g, _) => rays.FirstOrDefault(l => Has(g, l))?.Id,
                (id, g, c) => { Set(g, rays.First(l => l.Id == id)); return c; },
                _ => null),
            new("metalfx", "MetalFX", "Draws the 3D view smaller and scales it up with Apple's MetalFX.",
                [
                    new("off", "Off", "The 3D view at the window's size, with the game's own anti-aliasing."),
                    new("performance", "Performance", "The 3D view at 50 % of the window's size each way: the fastest and softest."),
                    new("balanced", "Balanced", "The 3D view at 58 % of the window's size each way."),
                    new("quality", "Quality", "The 3D view at 67 % of the window's size each way: a clear gain, little to see."),
                    new("native", "Native", "The 3D view at the window's size: with Temporal only smoother edges, no gain in speed."),
                ],
                (_, c) => c.MetalFx == "off" ? "off" : Scales.FirstOrDefault(s => Math.Abs(s.Value - c.Scale) < 0.001).Key,
                (id, _, c) => id == "off" ? c with { MetalFx = "off" } : c with { MetalFx = c.MetalFx == "off" ? "temporal" : c.MetalFx, Scale = Scales[id] },
                _ => ScalerMissing()),
            new("type", "MetalFX Type", "How MetalFX scales the 3D view up.",
                [
                    new("temporal", "Temporal", "Builds each image from the ones before it: the sharpest, and it smooths edges. Fast motion can look a little soft."),
                    new("spatial", "Spatial", "Scales each image on its own: no trails in motion, but softer."),
                ],
                (_, c) => c.MetalFx == "spatial" ? "spatial" : "temporal",
                (id, _, c) => c with { MetalFx = id },
                c => ScalerMissing() ?? (c.MetalFx == "off" ? "Needs MetalFX." : null)),
            new("frames", "Frame Generation", "MetalFX makes one more frame between each two: twice the frames on screen, with a little more delay.",
                [
                    new("off", "Off", "Only the game's own frames."),
                    new("on", "On", "Needs MetalFX Temporal. Every frame takes one refresh of the display, so the game itself runs at half the display's rate at most: 60 on a 120 Hz display, 30 on a 60 Hz one. On a 60 Hz display it helps only where the game would run well under 60."),
                ],
                (_, c) => c.Frames && c.MetalFx == "temporal" ? "on" : "off",
                (id, _, c) => c with { Frames = id == "on" },
                c => ScalerMissing() ?? (c.MetalFx != "temporal" ? "Needs MetalFX Temporal." : null)),
            new("steady", "Steady Frame Rate", "Shows every frame equally long, for even motion.",
                [
                    new("off", "Off", "As many frames as the game makes. Between two of the display's rates (45 on a 60 Hz display) motion is uneven."),
                    new("on", "On", "The highest even rate the game keeps up with: on a 60 Hz display 60, 30 or 20 frames a second, on a 120 Hz one also 120, 40 and 24. Smoother motion, but fewer frames when the game runs between two of them. Needs the game's VSync."),
                ],
                (_, c) => c.Steady ? "on" : "off",
                (id, _, c) => c with { Steady = id == "on" },
                c => c.Frames && c.MetalFx == "temporal" ? "Frame Generation keeps an even pace by itself." : null),
        ];
    }

    private static string? ScalerMissing() => Changes.Works(nameof(RenderScale)) ? null : "Not with this KSA version.";

    // ---- the game's settings, by the names of its fields: in its graphics settings, else in its settings
    private static FieldInfo Field(string name) =>
        AccessTools.Field(typeof(GameSettings.GraphicsSettings), name) ?? Find.Field(typeof(GameSettings), name);

    private static object Owner(FieldInfo field, GameSettings game) => field.DeclaringType == typeof(GameSettings) ? game : game.Graphics;

    private static bool Has(GameSettings game, Level level) =>
        level.Game!.All(kv => Field(kv.Key) is var f && Equals(f.GetValue(Owner(f, game)), Parse(f, kv.Value)));

    private static void Set(GameSettings game, Level level)
    {
        foreach (var (key, value) in level.Game!)
            Field(key).SetValue(Owner(Field(key), game), Parse(Field(key), value));
    }

    private static string Text(object? value) => value is bool b ? b ? "true" : "false" : Convert.ToString(value, CultureInfo.InvariantCulture)!;

    private static object? Parse(FieldInfo field, string value)
    {
        var type = field.FieldType;
        try
        {
            return type.IsEnum ? Enum.TryParse(type, value, out var e) && Enum.IsDefined(type, e!) ? e : null : Convert.ChangeType(value, type, CultureInfo.InvariantCulture);
        }
        catch (Exception e) when (e is FormatException or OverflowException or InvalidCastException)
        {
            return null;
        }
    }
}
