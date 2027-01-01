using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;

namespace MgtOrbit;

// What the player chose. MetalFx: off, temporal or spatial. Scale: the 3D view's share of the window, each way, with MetalFX.
// Frames: frame generation. Steady: every frame shown equally long. SpeedUps: how many of the speed-ups that can be seen: none, some, all (the Graphics row's).
internal sealed record Choice(string MetalFx, double Scale, bool Frames, bool Steady, string SpeedUps);

// MGT Orbit's settings, orbit-settings.toml in the game's documents folder. The game's own settings stay in its own file.
internal static class Settings
{
    // Without a file; and what the settings window's Reset gives
    private static readonly Choice First = new("temporal", 0.67, false, false, "some");
    public static readonly Choice Defaults = First with { SpeedUps = "none" };

    public static Choice Saved { get; private set; } = First;
    public static Choice Running { get; private set; } = First;   // what the game uses now
    public static Choice Started { get; private set; } = First;   // what it started with: for what is only read while it loads

    private static string _file = "";

    private const string Head = "# MGT Orbit's settings. Change them in the game: Settings > MGT Orbit. Changed here, they take effect when the game starts again.\n";

    public static void Load()
    {
        string folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "My Games", "Kitten Space Agency");
        _file = Path.Combine(folder, "orbit-settings.toml");
        string kiln = Path.Combine(folder, "kiln-settings.toml");     // its name until debug 914
        string before = Path.Combine(folder, "port-settings.toml");   // the native Mac port's
        try
        {
            if (!File.Exists(_file) && File.Exists(kiln))
                File.Copy(kiln, _file);
            if (File.Exists(_file))
                Saved = Read(Lines(_file), First);
            else if (File.Exists(before))
                Save(FromPort(Lines(before)));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Changes.Log($"settings not read, the usual ones are used: {e.Message}");
        }
        // For tests: "metalfx=spatial,scale=0.5" over the file's, for this start only
        Running = Environment.GetEnvironmentVariable("MGT_ORBIT_SETTINGS") is { Length: > 0 } test
            ? Read(test.Split(',').Select(p => p.Split('=', 2)).Where(p => p.Length == 2).ToDictionary(p => p[0].Trim(), p => p[1].Trim()), Saved) : Saved;
        Started = Running;
        Log();
    }

    // The saved ones hold from now on. What is drawn into follows with the next rebuild of the renderer (Upscale.Configure)
    public static void Use()
    {
        Running = Saved;
        try
        {
            if (Running.Steady != SteadyFrameRate.On)
                SteadyFrameRate.Set(Running.Steady);
        }
        catch (Exception e)
        {
            Changes.Fail(nameof(SteadyFrameRate), e);
        }
        Log();
    }

    private static void Log()
    {
        Changes.Log($"settings: MetalFX {Running.MetalFx}, scale {Number(Running.Scale)}, frame generation {(Running.Frames ? "on" : "off")}, steady frame rate {(Running.Steady ? "on" : "off")}, speed-ups {Running.SpeedUps}");
    }

    private static Dictionary<string, string> Lines(string file)
    {
        var values = new Dictionary<string, string>();
        foreach (var line in File.ReadAllLines(file).Select(l => l.Split('#')[0]).Where(l => l.Contains('=')))
            values[line[..line.IndexOf('=')].Trim()] = line[(line.IndexOf('=') + 1)..].Trim().Trim('"');
        return values;
    }

    // A value that is missing or none of its kind: the one of "other"
    private static Choice Read(Dictionary<string, string> v, Choice other) => new(
        OneOf(v.GetValueOrDefault("metalfx"), other.MetalFx, "off", "temporal", "spatial"),
        double.TryParse(v.GetValueOrDefault("scale"), NumberStyles.Float, CultureInfo.InvariantCulture, out var s) && s is >= 0.5 and <= 1 ? s : other.Scale,
        bool.TryParse(v.GetValueOrDefault("frame_generation"), out var f) ? f : other.Frames,
        bool.TryParse(v.GetValueOrDefault("steady_frame_rate"), out var e) ? e : other.Steady,
        OneOf(v.GetValueOrDefault("speed_ups"), other.SpeedUps, "none", "some", "all"));

    private static string OneOf(string? value, string other, params string[] values) => values.Contains(value) ? value! : other;

    private static Choice FromPort(Dictionary<string, string> v)
    {
        bool On(string key) => v.GetValueOrDefault(key) == "true";
        var old = new Dictionary<string, string>
        {
            ["metalfx"] = v.GetValueOrDefault("upscaling") switch { "metalfx" => "temporal", "spatial" => "spatial", _ => "off" },
            ["scale"] = v.GetValueOrDefault("render_scale", ""),
            ["frame_generation"] = v.GetValueOrDefault("frame_interpolation", "false"),
            ["speed_ups"] = On("flat_clouds_in_high_orbit") ? "all" : On("fewer_cloud_steps") ? "some" : "none",
        };
        Changes.Log("settings taken over from port-settings.toml");
        return Read(old, First);
    }

    public static void Save(Choice c)
    {
        string text = Head + $"""
            metalfx = "{c.MetalFx}"             # off, temporal, spatial
            scale = {Number(c.Scale)}                   # the 3D view's share of the window's size with MetalFX: 0.5 to 1
            frame_generation = {(c.Frames ? "true" : "false")}      # needs metalfx = "temporal"
            steady_frame_rate = {(c.Steady ? "true" : "false")}     # every frame shown equally long
            speed_ups = "{c.SpeedUps}"               # none, some, all: the Graphics row's faster, simpler effects

            """;
        Directory.CreateDirectory(Path.GetDirectoryName(_file)!);
        File.WriteAllText(_file + ".new", text);
        File.Move(_file + ".new", _file, overwrite: true);
        Saved = c;
    }

    private static string Number(double d) => d.ToString("0.0##", CultureInfo.InvariantCulture);

    // What the changes read
    public static string MetalFx => Running.MetalFx;
    public static double RenderScale => MetalFx == "off" ? 1 : Running.Scale;
    public static bool FrameGeneration => Running.Frames && MetalFx == "temporal";

    private static bool Some => Running.SpeedUps != "none";
    private static bool All => Running.SpeedUps == "all";
    public static bool FewerCloudShadowUpdates => Some;
    public static bool FewerSkyLightingUpdates => Some;
    public static bool LighterPlumeShadows => Some;
    public static bool LighterWarpCloudShadows => Some;
    public static bool NoOrbitAmbientOcclusion => All;
    public static bool CrewPortraitsAt15Fps => All;
    public static bool SkipHiddenCrewPortraits => true;

    // Read once while the game loads (the clouds' layers) or part of its physics: these stay as the game started
    public static bool FewerCloudSteps => Started.SpeedUps != "none";
    public static bool LighterTumblingPhysics => Started.SpeedUps != "none";
    public static bool DebrisSettlesInWarp => Started.SpeedUps != "none";
    public static bool FlatCloudsInHighOrbit => Started.SpeedUps == "all";
}
