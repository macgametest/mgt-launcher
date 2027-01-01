using System;
using System.IO;
using System.Reflection;
using System.Runtime.Loader;
using System.Threading;

// Where MGT Orbit's add-on starts. .NET runs Initialize before the game (DOTNET_STARTUP_HOOKS names this library; the
// class's name and its lack of a namespace are .NET's rule). Nothing of the game is loaded yet, so it waits for KSA.dll
// and then makes the changes. KSA.dll itself is never written to.
internal class StartupHook
{
    private static int _started;

    public static void Initialize()
    {
        // Programs the game starts get the same variable: only the game itself is meant
        if (Assembly.GetEntryAssembly()?.GetName().Name != "KSA")
            return;
        string folder = Path.GetDirectoryName(typeof(StartupHook).Assembly.Location)!;
        AssemblyLoadContext.Default.Resolving += (context, name) =>   // Harmony, beside this library
            Path.Combine(folder, name.Name + ".dll") is var file && File.Exists(file) ? context.LoadFromAssemblyPath(file) : null;
        AppDomain.CurrentDomain.AssemblyLoad += (_, e) => Loaded(e.LoadedAssembly);
        foreach (Assembly assembly in AppDomain.CurrentDomain.GetAssemblies())
            Loaded(assembly);
    }

    private static void Loaded(Assembly assembly)
    {
        // Once, also when it loads on another thread while Initialize looks
        if (assembly.GetName().Name != "KSA" || Interlocked.Exchange(ref _started, 1) == 1)
            return;
        try
        {
            MgtOrbit.Changes.Make();
        }
        catch (Exception e)
        {
            Console.WriteLine($"[kiln] the add-on did not start, the game runs without it: {e}");
        }
    }
}
