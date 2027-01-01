// From the native Kitten Space Agency Mac port (src/game/benchmark/World.cs, Path.cs, Vehicles.cs, Runs.cs, v6067.1, commit 7fb19cd;
// MIT, see LICENSE-ksa-macos-port.txt), cut down and changed for MGT Orbit's own benchmark (../Benchmark.cs).
using System;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using Brutal.Numerics;
using KSA;
using KSA.Atmosphere.Rendering;

namespace MgtOrbit;

// The world a benchmark scene plays in, and its camera and rockets.
internal static class BenchmarkWorld
{
    // The world of a new game: its clock at the start, no vehicles, the camera far over the home body, and the clouds as at the
    // game's start, so that every run sees the same.
    public static void New()
    {
        JobSystems.WaitAll();
        var fresh = UniverseData.Create();
        fresh.GameTime = new UniverseTimeReference(UniverseTime.Zero);
        foreach (var system in fresh.CelestialSystems)
        {
            system.Vehicles.Clear();
            system.GroundClutter.Clear();
        }
        fresh.KittenRoster = KittenRosterData.Create();
        Universe.DeserializeSave(fresh);
        Program.OnGameLoaded();
        if (Universe.CurrentSystem?.HomeBody is { } home && Program.MainViewport?.BaseCamera is { } camera)
            camera.SetFollow(home, tidalLocking: false, changeControl: true, alert: false);
        _lastUp = null;
        Changes.Optional("benchmark: the clouds put back", PutCloudsBack);
    }

    // What adds up frame by frame in the clouds, which a new world leaves as it is
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void PutCloudsBack()
    {
        const BindingFlags Private = BindingFlags.NonPublic | BindingFlags.Instance;
        var transparencies = Find.Field(typeof(Program), "_planetTransparenciesRenderer");
        if ((transparencies.GetValue(Program.Instance) as PlanetTransparenciesRenderer)?.GetCloudRenderer() is not { } clouds)
            return;
        var views = Find.Field(typeof(CloudLayerRenderData), "_viewportData");
        var sums = new[] { "_noiseScroll", "_noiseScrollAtFrameStart", "_noiseFrameMovementInCloudSpace", "_volumetricsFlowMapPhase", "_twoDimensionalFlowMapPhase" }
            .Select(name => Find.Field(typeof(CloudLayerRenderData), name)).ToArray();
        foreach (var layer in clouds._planetToCloudRenderData.Values.SelectMany(l => l).Where(l => l != null))
        {
            foreach (var sum in sums)
                sum.SetValue(layer, Activator.CreateInstance(sum.FieldType));
            foreach (var view in ((CloudLayerRenderData.ViewportData?[])views.GetValue(layer)!).OfType<CloudLayerRenderData.ViewportData>())
            {
                view.DetailTextureFrameInitialized = false;
                view.DetailTextureFrameTangent = view.DetailTextureFrameTangentBitangent = view.DetailTextureFrameOrigin = default;
                view.DetailTextureFrameUVOffset = default;
                view.DetailMapFrame = default;
            }
        }
        if (typeof(CloudRenderer).GetField("_cloudShadowVolume", Private)?.GetValue(clouds) is { } volume)
            typeof(CloudShadowVolume).GetField("_shadowVolumeTransformInitialized", Private)?.SetValue(volume, false);
    }

    // The sea's waves at once as the wind under the camera makes them (the game eases them there by 1 % a frame)
    public static void SettleSea()
    {
        if (Program.GetOceanRenderer() is not { } ocean)
            return;
        ocean.EffectiveWindSpeed = ocean.DebugWindSpeed;
        ocean.EffectiveFetch = ocean.DebugWindFetch;
    }

    // One of the game's own rockets on a launch pad of the home planet, controlled, as the launch menu puts it there
    public static Vehicle Launch(string rocket, string pad)
    {
        if (Universe.CurrentSystem is not { HomeBody: Celestial body } system)
            throw new InvalidOperationException("no home planet");
        var site = body.GetLocation(pad) ?? throw new InvalidOperationException($"no launch pad {pad}");
        var tree = DefaultVehicleSaves.FindSave(rocket)?.Load(Program.MainViewport) ?? throw new InvalidOperationException($"the game has no rocket {rocket}");
        var mass = tree.ComputeInertMassPropertiesAsmb() + tree.ComputePropellantMassPropertiesAsmb();
        var (min, max) = tree.ComputeBoundingBoxAsmb();
        var state = Vehicle.GetInitialKinematicStateForLocation(body, Universe.GetNextSimStep().NextTime, site.Latitude.ToDegrees(),
            site.Longitude.ToDegrees(), min, max, double3.Unpack(in mass.Offset), new Random(1).RandomColor());
        var vehicle = Vehicle.CreateVehicle(system, state.Body2Cce, state.BodyRates, system.HomeBody, "Benchmark", tree.Root, state.Orbit);
        state.Orbit.Parent!.Children.Add(vehicle);
        vehicle.UpdatePerFrameData();
        Program.ControlledVehicle = vehicle;
        Program.MainViewport.MapCamera.SetFollow(vehicle, tidalLocking: false, changeControl: true, alert: false);
        Program.MainViewport.BaseCamera.SetFollow(vehicle, tidalLocking: false, changeControl: true, alert: false);
        return vehicle;
    }

    public static void Ignite(Vehicle v)
    {
        v.ProcessInput(InputAction.MainEngineStartup, Brutal.GlfwApi.GlfwKeyAction.Press, default);
        v.Parts.SequenceList.ActivateNextSequence(v);
    }

    // A kitten in the first free seat, and the camera at its eyes
    public static void Cockpit(Vehicle v)
    {
        var kitten = Universe.KittenRoster.Find("Benchmark");
        if (kitten == null)
        {
            kitten = new KittenRosterEntryData("Benchmark", "HunterKitten");
            Universe.KittenRoster.Kittens.Add(kitten);
        }
        if (v.AddCrewToFirstAvailableSeat(kitten.NameHash) is var seat && seat != CrewSeatResult.Seated)
            throw new InvalidOperationException($"no seat for a kitten ({seat})");
        kitten.StartMission(v.Id);
        if (Program.MainViewport is GameViewport viewport && viewport.Mode != CameraMode.IVA)
            viewport.SetCameraMode(CameraMode.IVA);
    }

    // ---- the camera
    private static double3? _lastUp;

    private static (double3 Up, double3 North, double3 East) Directions(Celestial body, double lat, double lon)
    {
        var ccf2cce = body.GetCcf2Cce();
        var up = body.GetDirCcfFromLatLon(lat, lon).Transform(ccf2cce);
        double step = lat > 89 ? -0.01 : 0.01;
        var toward = body.GetDirCcfFromLatLon(lat + step, lon).Transform(ccf2cce) - up;
        var north = double3.Normalize(toward - up * double3.Dot(toward, up)) * Math.Sign(step);
        return (up, north, double3.Cross(north, up));
    }

    // Over a place of the home planet: altitude over the sea in metres, heading from north and pitch in degrees, and how far it
    // has flown from there along its heading
    public static void Over(double lat, double lon, double altitude, double heading, double pitch, double flown)
    {
        if (Universe.CurrentSystem?.HomeBody is not Celestial body)
            return;
        var (up, north, east) = Directions(body, lat, lon);
        double h = heading * Math.PI / 180, p = pitch * Math.PI / 180, a = flown / body.MeanRadius;
        var level = north * Math.Cos(h) + east * Math.Sin(h);
        (up, level) = (up * Math.Cos(a) + level * Math.Sin(a), level * Math.Cos(a) - up * Math.Sin(a));
        Look(body, body.GetPositionEcl() + up * (body.MeanRadius + altitude), level * Math.Cos(p) + up * Math.Sin(p), up);
    }

    // Beside a rocket and climbing with it: that many metres from it, seen from that direction and that far above its horizon (degrees)
    public static void Beside(Vehicle v, double heading, double elevation, double distance)
    {
        if (v.IsDisposed || v.Parent is not Celestial body)
            return;
        var rocket = v.GetPositionEcl();
        var direction = double3.Normalize(rocket - body.GetPositionEcl()).Transform(body.GetCce2Ccf());
        var (up, north, east) = Directions(body, Math.Asin(Math.Clamp(direction.Z, -1, 1)) * 180 / Math.PI, Math.Atan2(direction.Y, direction.X) * 180 / Math.PI);
        double h = heading * Math.PI / 180, e = elevation * Math.PI / 180;
        var out_ = (north * Math.Cos(h) + east * Math.Sin(h)) * Math.Cos(e) + up * Math.Sin(e);
        Look(body, rocket + out_ * distance, -out_, up, v);
    }

    private static void Look(Celestial body, double3 position, double3 direction, double3 wantedUp, Vehicle? with = null)
    {
        if (Program.GetHoveredCamera() is not { } camera || Program.MainViewport is not GameViewport viewport)
            return;
        if (with != null && camera.Following != with)   // the game draws the camera relative to what it follows: it keeps up however fast that is
            camera.SetFollow(with, tidalLocking: false, changeControl: false, alert: false);
        else if (with == null && camera.Following != body)
            camera.SetFollow(body, tidalLocking: true, changeControl: false, alert: false);
        if (viewport.Mode != CameraMode.Free)
            viewport.SetCameraMode(CameraMode.Free);
        var forward = double3.Normalize(direction);
        var up = wantedUp - forward * double3.Dot(wantedUp, forward);
        if (up.Length() < 1e-3)   // looking straight up or down: as the frame before
            up = _lastUp ?? double3.Cross(forward, Math.Abs(forward.X) < 0.9 ? new double3(1, 0, 0) : new double3(0, 1, 0));
        up = double3.Normalize(up - forward * double3.Dot(up, forward));
        _lastUp = up;
        camera.SetPosition(position);
        if (camera.TryGetSurfaceClampPositionEcl(1.5, out var clamped))
            camera.SetPosition(clamped);
        camera.LocalRotation = Camera.LookAtRotation(forward, up);
        viewport.FlyController.CacheOffset();   // the free camera takes its place from here every frame
    }
}

// The player's game while the benchmark plays: kept in memory to come back, and as a save on disk in case the game does not
// survive the run.
internal sealed class PlayerGame
{
    private readonly UniverseData _world = UniverseData.Create();
    private readonly bool _ui = Program.DrawUI;
    private readonly double _speed;
    private readonly GameSave? _safety;

    // speed: the one to go back to, where it is known (Run Again, over a flight that is paused for the results)
    public PlayerGame(string safetySave, double? speed = null)
    {
        // The settings window pauses the game while it is open, and keeps the speed to go back to
        const BindingFlags Static = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
        _speed = speed ?? (typeof(Program).GetField("_menuPauseActive", Static)?.GetValue(null) is true &&
                 typeof(Program).GetField("_menuPauseRestoreSpeed", Static)?.GetValue(null) is double restore ? restore : Universe.GetSimulationSpeed());
        _safety = UncompressedSave.Make(safetySave);
    }

    // The flight's speed from before; paused: it waits for Resume
    public double Restore(bool paused = false)
    {
        JobSystems.WaitAll();
        Universe.DeserializeSave(_world);
        Program.OnGameLoaded();
        Resume(paused ? 0 : _speed);   // (paused, perhaps, also before)
        Program.DrawUI = _ui;
        _safety?.Delete();
        return _speed;
    }

    public static void Resume(double speed) => InputEvents.SimSpeedBuffer.Add(new InputEvents.SimSpeedData { Speed = new SimSpeed(speed) });
}
