namespace MgtOrbit;

// The library whose functions reach the driver from the Windows game: MGT Launcher's ksabridge (bridge/)
// passes each call on to libvulkan_orbit.dylib (KSA_BRIDGE_DRIVER), where src/ksafx.m and src/ksa.m answer it.
internal static class Driver
{
    public const string Library = "ksabridge.dll";
}
