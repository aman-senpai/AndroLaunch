using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;

namespace AndroLaunch.WinUI.Native
{
    /// <summary>
    /// Resolves the AndroLaunch native libraries from the app directory and the
    /// optional <c>native\win-x64</c> staging folder. The libraries are source-built
    /// artifacts (native/engine, native/adb); when they are not staged the
    /// DllImport below throws DllNotFoundException and the UI reports the missing
    /// prerequisite instead of falling back to a CLI tool.
    /// </summary>
    internal static class NativeDllResolver
    {
        private static int registered;

        internal static void Register()
        {
            if (Interlocked.Exchange(ref registered, 1) != 0)
            {
                return;
            }

            try
            {
                NativeLibrary.SetDllImportResolver(typeof(NativeDllResolver).Assembly, Resolve);
            }
            catch (InvalidOperationException)
            {
                // Another component already installed a resolver for this assembly.
            }
        }

        private static IntPtr Resolve(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
        {
            if (libraryName is not ("andro_mirror" or "andro_adb"))
            {
                return IntPtr.Zero;
            }

            string fileName = libraryName + ".dll";
            foreach (string directory in SearchDirectories())
            {
                string candidate = Path.Combine(directory, fileName);
                if (File.Exists(candidate) && NativeLibrary.TryLoad(candidate, out IntPtr handle))
                {
                    return handle;
                }
            }

            return IntPtr.Zero;
        }

        private static string[] SearchDirectories()
        {
            string baseDirectory = AppContext.BaseDirectory;
            string? overrideDirectory = Environment.GetEnvironmentVariable("ANDROLAUNCH_NATIVE_DIR");

            return overrideDirectory is { Length: > 0 }
                ? new[] { overrideDirectory, Path.Combine(baseDirectory, "native", "win-x64"), baseDirectory }
                : new[] { Path.Combine(baseDirectory, "native", "win-x64"), baseDirectory };
        }
    }
}
