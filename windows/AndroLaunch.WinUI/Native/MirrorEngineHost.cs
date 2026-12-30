using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;

namespace AndroLaunch.WinUI.Native
{
    /// <summary>
    /// WinUI host for one async in-process mirror session. The engine pumps on
    /// the UI dispatcher; all adb work is routed through the in-process AOSP adb
    /// library. No adb or scrcpy executable is launched on this path.
    /// </summary>
    internal sealed class MirrorEngineHost : IDisposable
    {
        private const int FirstAdbPort = 5041;
        private const int AdbPortCount = 32;
        private const int PumpIntervalMs = 16;

        private readonly IntPtr childHwnd;
        private readonly string serial;
        private readonly string serverPath;
        private readonly DispatcherQueue dispatcher;
        private readonly GCHandle selfHandle;

        // These delegate instances are the function pointers stored in the
        // unmanaged vtable/callback structs; keep them alive for the session.
        private readonly AndroMirror.StateChangedCallback stateChanged;
        private readonly AndroMirror.DeviceConnectedCallback deviceConnected;
        private readonly AndroMirror.FinishedCallback finished;
        private readonly AndroMirror.BackendStartServer backendStartServer;
        private readonly AndroMirror.BackendKillServer backendKillServer;
        private readonly AndroMirror.BackendForward backendForward;
        private readonly AndroMirror.BackendForwardRemove backendForwardRemove;
        private readonly AndroMirror.BackendReverse backendReverse;
        private readonly AndroMirror.BackendReverseRemove backendReverseRemove;
        private readonly AndroMirror.BackendPush backendPush;
        private readonly AndroMirror.BackendInstall backendInstall;
        private readonly AndroMirror.BackendExecute backendExecute;
        private readonly AndroMirror.BackendFreeString backendFreeString;

        private IntPtr session;
        private IntPtr backendPointer;
        private IntPtr adbServer;
        private DispatcherQueueTimer? timer;
        private string deviceName = string.Empty;
        private bool disposed;

        internal MirrorEngineHost(IntPtr childHwnd, string serial, string serverPath, DispatcherQueue dispatcher)
        {
            if (childHwnd == IntPtr.Zero)
            {
                throw new ArgumentException("The child HWND must be created by the host.", nameof(childHwnd));
            }

            this.childHwnd = childHwnd;
            this.serial = serial;
            this.serverPath = serverPath;
            this.dispatcher = dispatcher;
            selfHandle = GCHandle.Alloc(this);

            stateChanged = OnStateChanged;
            deviceConnected = OnDeviceConnected;
            finished = OnFinished;
            backendStartServer = OnStartServer;
            backendKillServer = OnKillServer;
            backendForward = OnForward;
            backendForwardRemove = OnForwardRemove;
            backendReverse = OnReverse;
            backendReverseRemove = OnReverseRemove;
            backendPush = OnPush;
            backendInstall = OnInstall;
            backendExecute = OnExecute;
            backendFreeString = OnFreeString;
        }

        /// <summary>State changed: first argument is <see cref="AndroMirror.State"/>.</summary>
        internal event Action<int, string>? StateChanged;

        /// <summary>Session ended: first argument is <see cref="AndroMirror.Result"/>.</summary>
        internal event Action<int, string>? Finished;

        internal int LastResult { get; private set; } = (int)AndroMirror.Result.Error;

        internal bool IsRunning => session != IntPtr.Zero;

        internal static bool NativeArtifactsAvailable
        {
            get
            {
                foreach (string directory in CandidateDirectories())
                {
                    if (File.Exists(Path.Combine(directory, "andro_mirror.dll")) &&
                        File.Exists(Path.Combine(directory, "andro_adb.dll")))
                    {
                        return true;
                    }
                }

                return false;
            }
        }

        internal static string? FindServerPath()
        {
            string? overridePath = Environment.GetEnvironmentVariable("ANDROLAUNCH_SCRCPY_SERVER");
            if (!string.IsNullOrWhiteSpace(overridePath) && File.Exists(overridePath))
            {
                return Path.GetFullPath(overridePath);
            }

            foreach (string directory in CandidateDirectories())
            {
                string candidate = Path.Combine(directory, "scrcpy-server");
                if (File.Exists(candidate))
                {
                    return Path.GetFullPath(candidate);
                }
            }

            return null;
        }

        internal void Start()
        {
            if (session != IntPtr.Zero)
            {
                throw new InvalidOperationException("A mirror session is already running.");
            }

            adbServer = StartAdbServer();
            try
            {
                var backend = new AndroMirror.AdbBackend
                {
                    userdata = GCHandle.ToIntPtr(selfHandle),
                    start_server = backendStartServer,
                    kill_server = backendKillServer,
                    forward = backendForward,
                    forward_remove = backendForwardRemove,
                    reverse = backendReverse,
                    reverse_remove = backendReverseRemove,
                    push = backendPush,
                    install = backendInstall,
                    execute = backendExecute,
                    free_string = backendFreeString,
                };

                backendPointer = Marshal.AllocHGlobal(Marshal.SizeOf<AndroMirror.AdbBackend>());
                Marshal.StructureToPtr(backend, backendPointer, false);

                var callbacks = new AndroMirror.Callbacks
                {
                    userdata = GCHandle.ToIntPtr(selfHandle),
                    on_state_changed = stateChanged,
                    on_device_connected = deviceConnected,
                    on_finished = finished,
                };

                var options = new AndroMirror.Options
                {
                    serial = serial,
                    server_path = serverPath,
                    log_level = AndroMirror.LogLevel.Info,
                    window_title = "AndroLaunch Mirror",
                };

                session = AndroMirror.andro_mirror_create(ref options, backendPointer, childHwnd, ref callbacks);
                if (session == IntPtr.Zero)
                {
                    throw new InvalidOperationException(
                        string.IsNullOrWhiteSpace(AndroMirror.LastError())
                            ? "The in-process mirror engine could not start."
                            : AndroMirror.LastError());
                }

                timer = dispatcher.CreateTimer();
                timer.Interval = TimeSpan.FromMilliseconds(PumpIntervalMs);
                timer.IsRepeating = true;
                timer.Tick += OnTick;
                timer.Start();
            }
            catch
            {
                StopAdbServer();
                ReleaseBackend();
                throw;
            }
        }

        internal void Stop()
        {
            if (session != IntPtr.Zero)
            {
                AndroMirror.andro_mirror_stop(session);
            }
        }

        // Host view geometry in logical points. Called from the window's
        // layout path whenever the video rectangle changes; the engine never
        // resizes the host window itself.
        internal void Resize(int width, int height)
        {
            if (session != IntPtr.Zero && width > 0 && height > 0)
            {
                AndroMirror.andro_mirror_resize(session, width, height);
            }
        }

        // Most recently decoded video dimensions, 0 until the first frame.
        internal (ushort Width, ushort Height) VideoSize()
        {
            if (session != IntPtr.Zero &&
                AndroMirror.andro_mirror_video_size(session, out ushort width, out ushort height))
            {
                return (width, height);
            }

            return (0, 0);
        }

        // Forward one host-translated input event (the child HWND otherwise
        // receives Win32 input directly through SDL). Returns false when the
        // engine rejected it (not streaming, finished, no_control, keyboard
        // gated), so the caller can fall back or log.
        internal bool SendInput(ref AndroMirror.Input input)
        {
            return session != IntPtr.Zero && AndroMirror.andro_mirror_send_input(session, ref input);
        }


        public void Dispose()
        {
            if (disposed)
            {
                return;
            }

            disposed = true;
            timer?.Stop();
            timer = null;

            if (session != IntPtr.Zero)
            {
                AndroMirror.andro_mirror_stop(session);
                for (int attempt = 0; attempt < 200; attempt++)
                {
                    if (AndroMirror.andro_mirror_pump(session, 10) == (int)AndroMirror.PumpResult.Finished)
                    {
                        break;
                    }
                }

                LastResult = AndroMirror.andro_mirror_result(session);
                AndroMirror.andro_mirror_destroy(session);
                session = IntPtr.Zero;
            }

            ReleaseBackend();
            StopAdbServer();
            if (selfHandle.IsAllocated)
            {
                selfHandle.Free();
            }
        }

        private void OnTick(DispatcherQueueTimer sender, object args)
        {
            if (session == IntPtr.Zero)
            {
                return;
            }

            try
            {
                int pump = AndroMirror.andro_mirror_pump(session, 0);
                if (pump == (int)AndroMirror.PumpResult.Finished)
                {
                    CompleteSession();
                }
            }
            catch (Exception ex)
            {
                Debug.WriteLine($"Mirror engine pump failed: {ex}");
                CompleteSession(ex.Message);
            }
        }

        private void CompleteSession(string? error = null)
        {
            timer?.Stop();
            timer = null;

            LastResult = session == IntPtr.Zero
                ? (int)AndroMirror.Result.Error
                : AndroMirror.andro_mirror_result(session);
            string name = deviceName;
            string detail = error ?? (LastResult < 0 ? AndroMirror.LastError() : string.Empty);

            if (session != IntPtr.Zero)
            {
                AndroMirror.andro_mirror_destroy(session);
                session = IntPtr.Zero;
            }

            ReleaseBackend();
            StopAdbServer();
            Finished?.Invoke(LastResult, detail);
        }

        private IntPtr StartAdbServer()
        {
            string lastError = string.Empty;
            for (int port = FirstAdbPort; port < FirstAdbPort + AdbPortCount; port++)
            {
                int result = AndroAdb.andro_adb_server_start(port, out IntPtr handle);
                if (result == AndroAdb.Ok && handle != IntPtr.Zero)
                {
                    Debug.WriteLine($"In-process adb listening on 127.0.0.1:{AndroAdb.andro_adb_server_port(handle)}");
                    return handle;
                }

                lastError = AndroAdb.LastError();
            }

            throw new InvalidOperationException(
                string.IsNullOrWhiteSpace(lastError)
                    ? "Could not start the in-process adb server."
                    : lastError);
        }

        private void StopAdbServer()
        {
            if (adbServer == IntPtr.Zero)
            {
                return;
            }

            AndroAdb.andro_adb_server_stop(adbServer);
            adbServer = IntPtr.Zero;
        }

        private void ReleaseBackend()
        {
            if (backendPointer == IntPtr.Zero)
            {
                return;
            }

            Marshal.FreeHGlobal(backendPointer);
            backendPointer = IntPtr.Zero;
        }

        private static string[] CandidateDirectories()
        {
            string baseDirectory = AppContext.BaseDirectory;
            string? overrideDirectory = Environment.GetEnvironmentVariable("ANDROLAUNCH_NATIVE_DIR");
            return overrideDirectory is { Length: > 0 }
                ? new[] { overrideDirectory, Path.Combine(baseDirectory, "native", "win-x64"), Path.Combine(baseDirectory, "tools"), baseDirectory }
                : new[] { Path.Combine(baseDirectory, "native", "win-x64"), Path.Combine(baseDirectory, "tools"), baseDirectory };
        }

        private static MirrorEngineHost HostFrom(IntPtr userdata)
        {
            return (MirrorEngineHost)GCHandle.FromIntPtr(userdata).Target!;
        }

        private static void OnStateChanged(IntPtr userdata, int state)
        {
            MirrorEngineHost host = HostFrom(userdata);
            string name = host.deviceName;
            if (host.dispatcher.HasThreadAccess)
            {
                host.StateChanged?.Invoke(state, name);
            }
            else
            {
                host.dispatcher.TryEnqueue(() => host.StateChanged?.Invoke(state, name));
            }
        }

        private static void OnDeviceConnected(IntPtr userdata, IntPtr deviceName)
        {
            MirrorEngineHost host = HostFrom(userdata);
            host.deviceName = deviceName == IntPtr.Zero
                ? string.Empty
                : Marshal.PtrToStringUTF8(deviceName) ?? string.Empty;
        }

        private static void OnFinished(IntPtr userdata, int result)
        {
            // Completion is delivered from OnTick after pump() returns FINISHED,
            // so the session is destroyed exactly once on the UI thread.
        }

        private static int OnStartServer(IntPtr userdata) => AndroAdb.Ok;

        private static int OnKillServer(IntPtr userdata) => AndroAdb.Ok;

        private static int OnForward(IntPtr userdata, string serial, ushort localPort, string deviceSocketName)
        {
            MirrorEngineHost host = HostFrom(userdata);
            int result = AndroAdb.andro_adb_forward(
                host.adbServer,
                serial,
                $"tcp:{localPort}",
                $"localabstract:{deviceSocketName}",
                out _,
                out IntPtr error);
            return LogAdb(result, AndroAdb.TakeString(error), "forward");
        }

        private static int OnForwardRemove(IntPtr userdata, string serial, ushort localPort)
        {
            MirrorEngineHost host = HostFrom(userdata);
            int result = AndroAdb.andro_adb_forward_remove(
                host.adbServer,
                serial,
                $"tcp:{localPort}",
                out IntPtr error);
            return LogAdb(result, AndroAdb.TakeString(error), "forward --remove");
        }

        private static int OnReverse(IntPtr userdata, string serial, ushort localPort, string deviceSocketName)
        {
            MirrorEngineHost host = HostFrom(userdata);
            int result = AndroAdb.andro_adb_reverse(
                host.adbServer,
                serial,
                $"localabstract:{deviceSocketName}",
                $"tcp:{localPort}",
                out _,
                out IntPtr error);
            return LogAdb(result, AndroAdb.TakeString(error), "reverse");
        }

        private static int OnReverseRemove(IntPtr userdata, string serial, string deviceSocketName)
        {
            MirrorEngineHost host = HostFrom(userdata);
            int result = AndroAdb.andro_adb_reverse_remove(
                host.adbServer,
                serial,
                $"localabstract:{deviceSocketName}",
                out IntPtr error);
            return LogAdb(result, AndroAdb.TakeString(error), "reverse --remove");
        }

        private static int OnPush(IntPtr userdata, string serial, string localPath, string remotePath)
        {
            MirrorEngineHost host = HostFrom(userdata);
            int result = AndroAdb.andro_adb_push(
                host.adbServer,
                serial,
                localPath,
                remotePath,
                out IntPtr error);
            return LogAdb(result, AndroAdb.TakeString(error), "push");
        }

        private static int OnInstall(IntPtr userdata, string serial, string localPath)
        {
            MirrorEngineHost host = HostFrom(userdata);
            int result = AndroAdb.andro_adb_install(
                host.adbServer,
                serial,
                localPath,
                out IntPtr error);
            return LogAdb(result, AndroAdb.TakeString(error), "install");
        }

        private static int OnExecute(IntPtr userdata, IntPtr argv, out IntPtr stdout, out IntPtr stderr, out int exitCode)
        {
            stdout = IntPtr.Zero;
            stderr = IntPtr.Zero;
            exitCode = -1;

            MirrorEngineHost host = HostFrom(userdata);
            try
            {
                List<string> arguments = ReadArguments(argv);
                if (arguments.Count == 0)
                {
                    stderr = Allocate("empty adb argument vector");
                    return -1;
                }

                string targetSerial = host.serial;
                int index = 0;

                if (arguments[0] == "devices")
                {
                    int result = AndroAdb.andro_adb_devices(host.adbServer, out IntPtr output, out IntPtr error);
                    string? errorText = AndroAdb.TakeString(error);
                    if (result != AndroAdb.Ok)
                    {
                        stderr = Allocate(errorText ?? AndroAdb.LastError());
                        return result;
                    }

                    string body = AndroAdb.TakeString(output) ?? string.Empty;
                    stdout = Allocate("List of devices attached\n" + body);
                    exitCode = 0;
                    return 0;
                }

                if (arguments[0] == "-s" && arguments.Count > 1)
                {
                    targetSerial = arguments[1];
                    index = 2;
                }

                if (index < arguments.Count && arguments[index] == "shell")
                {
                    string command = Join(arguments, index + 1);
                    int result = AndroAdb.andro_adb_shell(host.adbServer, targetSerial, command, out IntPtr output, out IntPtr error);
                    string? errorText = AndroAdb.TakeString(error);
                    if (result != AndroAdb.Ok)
                    {
                        stderr = Allocate(errorText ?? AndroAdb.LastError());
                        return result;
                    }

                    string text = AndroAdb.TakeString(output) ?? string.Empty;
                    stdout = Allocate(text);
                    exitCode = 0;
                    return 0;
                }

                stderr = Allocate("unsupported in-process adb command: " + Join(arguments, 0));
                return -1;
            }
            catch (Exception ex)
            {
                Debug.WriteLine($"adb backend execute failed: {ex}");
                stderr = Allocate(ex.Message);
                return -1;
            }
        }

        private static void OnFreeString(IntPtr userdata, IntPtr value)
        {
            if (value != IntPtr.Zero)
            {
                Marshal.FreeCoTaskMem(value);
            }
        }

        private static int LogAdb(int result, string? error, string operation)
        {
            if (result != AndroAdb.Ok)
            {
                Debug.WriteLine($"adb {operation} failed: {error ?? AndroAdb.LastError()}");
            }

            return result;
        }

        private static List<string> ReadArguments(IntPtr argv)
        {
            var arguments = new List<string>();
            if (argv == IntPtr.Zero)
            {
                return arguments;
            }

            for (int index = 0; ; index++)
            {
                IntPtr value = Marshal.ReadIntPtr(argv, index * IntPtr.Size);
                if (value == IntPtr.Zero)
                {
                    break;
                }

                arguments.Add(Marshal.PtrToStringUTF8(value) ?? string.Empty);
            }

            return arguments;
        }

        private static string Join(List<string> values, int start)
        {
            var builder = new System.Text.StringBuilder();
            for (int index = start; index < values.Count; index++)
            {
                if (builder.Length > 0)
                {
                    builder.Append(' ');
                }

                builder.Append(values[index]);
            }

            return builder.ToString();
        }

        private static IntPtr Allocate(string value)
        {
            return Marshal.StringToCoTaskMemUTF8(value);
        }
    }
}
