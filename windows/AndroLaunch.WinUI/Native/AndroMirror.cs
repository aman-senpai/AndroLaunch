using System;
using System.Runtime.InteropServices;

namespace AndroLaunch.WinUI.Native
{
    /// <summary>
    /// P/Invoke surface for <c>native/engine/include/andro_mirror.h</c> (ABI 3).
    /// The native view is an HWND owned by the WinUI host; the engine wraps it in
    /// an SDL external window and never creates or manipulates a top-level window.
    /// The struct layout below MUST stay byte-identical to the header's
    /// <c>struct andro_mirror_options</c> / <c>struct andro_mirror_input</c>.
    /// </summary>
    internal static class AndroMirror
    {
        internal const string Library = "andro_mirror";
        internal const int AbiVersion = 3;

        static AndroMirror()
        {
            NativeDllResolver.Register();
        }

        internal enum Result
        {
            Ok = 0,
            Disconnected = 1,
            Error = -1,
            InvalidArgument = -2,
            Busy = -3,
            NoBackend = -4,
            Server = -5,
        }

        internal enum State
        {
            Idle = 0,
            Connecting = 1,
            Streaming = 2,
            Stopped = 3,
            Disconnected = 4,
            Error = 5,
        }

        internal enum PumpResult
        {
            Active = 0,
            Finished = 1,
        }

        internal enum LogLevel
        {
            Verbose = 0,
            Debug = 1,
            Info = 2,
            Warn = 3,
            Error = 4,
        }

        internal enum VideoSource
        {
            Display = 0,
            Camera = 1,
        }

        internal enum CameraFacing
        {
            Any = 0,
            Front = 1,
            Back = 2,
            External = 3,
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate void StateChangedCallback(IntPtr userdata, int state);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate void DeviceConnectedCallback(IntPtr userdata, IntPtr deviceName);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate void FinishedCallback(IntPtr userdata, int result);

        [StructLayout(LayoutKind.Sequential)]
        internal struct Callbacks
        {
            public IntPtr userdata;
            public StateChangedCallback? on_state_changed;
            public DeviceConnectedCallback? on_device_connected;
            public FinishedCallback? on_finished;
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendStartServer(IntPtr userdata);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendKillServer(IntPtr userdata);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendForward(
            IntPtr userdata,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            ushort localPort,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceSocketName);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendForwardRemove(
            IntPtr userdata,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            ushort localPort);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendReverse(
            IntPtr userdata,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            ushort localPort,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceSocketName);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendReverseRemove(
            IntPtr userdata,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceSocketName);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendPush(
            IntPtr userdata,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string localPath,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string remotePath);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendInstall(
            IntPtr userdata,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string localPath);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate int BackendExecute(
            IntPtr userdata,
            IntPtr argv,
            out IntPtr stdout,
            out IntPtr stderr,
            out int exitCode);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate void BackendFreeString(IntPtr userdata, IntPtr value);

        [StructLayout(LayoutKind.Sequential)]
        internal struct AdbBackend
        {
            public IntPtr userdata;
            public BackendStartServer? start_server;
            public BackendKillServer? kill_server;
            public BackendForward? forward;
            public BackendForwardRemove? forward_remove;
            public BackendReverse? reverse;
            public BackendReverseRemove? reverse_remove;
            public BackendPush? push;
            public BackendInstall? install;
            public BackendExecute? execute;
            public BackendFreeString? free_string;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct Options
        {
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? serial;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? server_path;

            public ushort max_size;
            public ushort max_fps;
            public uint video_bit_rate;

            [MarshalAs(UnmanagedType.I1)] public bool audio;
            [MarshalAs(UnmanagedType.I1)] public bool force_adb_forward;
            public uint time_limit_ms;

            public LogLevel log_level;
            public VideoSource video_source;
            public CameraFacing camera_facing;

            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? camera_id;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? camera_size;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? camera_ar;
            public ushort camera_fps;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? camera_zoom;
            [MarshalAs(UnmanagedType.I1)] public bool camera_torch;

            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? start_app;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? new_display;
            [MarshalAs(UnmanagedType.I1)] public bool flex_display;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? window_title;

            [MarshalAs(UnmanagedType.I1)] public bool no_control;
            [MarshalAs(UnmanagedType.I1)] public bool no_video;
            [MarshalAs(UnmanagedType.I1)] public bool no_window;
            [MarshalAs(UnmanagedType.I1)] public bool disable_clipboard_autosync;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? capture_orientation;
            [MarshalAs(UnmanagedType.LPUTF8Str)] public string? record_path;
            [MarshalAs(UnmanagedType.I1)] public bool turn_screen_off;
            [MarshalAs(UnmanagedType.I1)] public bool no_keyboard;
            // Host forwards input explicitly; suppress duplicate SDL native input.
            [MarshalAs(UnmanagedType.I1)] public bool host_input;
            [MarshalAs(UnmanagedType.I1)] public bool audio_to_blackhole;
        }

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern IntPtr andro_mirror_create(
            ref Options options,
            IntPtr backend,
            IntPtr nativeView,
            ref Callbacks callbacks);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_mirror_pump(IntPtr session, int timeoutMs);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern void andro_mirror_stop(IntPtr session);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_mirror_result(IntPtr session);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_mirror_state(IntPtr session);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern IntPtr andro_mirror_device_name(IntPtr session);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.I1)]
        internal static extern bool andro_mirror_is_finished(IntPtr session);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern void andro_mirror_destroy(IntPtr session);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern IntPtr andro_mirror_last_error();

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern IntPtr andro_mirror_version();

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_mirror_abi_version();
        // Host-driven input. Byte-identical to struct andro_mirror_input in
        // andro_mirror.h: coordinates are logical points in the embedded view
        // (top-left origin), buttons use SDL numbers (1=left, 2=middle,
        // 3=right, 4/5=back/forward), key is a USB HID usage (SDL scancode)
        // and modifiers use SDL's stable mask.
        internal enum InputType : int
        {
            Motion = 1,
            Down,
            Up,
            Scroll,
            KeyDown,
            KeyUp,
            Text,
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct Input
        {
            public InputType type;
            public float x;
            public float y;
            public float delta_x;
            public float delta_y;
            public uint buttons;
            public ushort key;
            public ushort modifiers;
            public byte button;
            [MarshalAs(UnmanagedType.I1)] public bool repeat;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)] public byte[] text;
        }

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.I1)]
        internal static extern bool andro_mirror_send_input(IntPtr session, ref Input input);

        // Host view geometry in logical points (matching SDL_SetWindowSize),
        // not backing pixels. Never resizes the host HWND or window.
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern void andro_mirror_resize(IntPtr session, int width, int height);

        // Most recently decoded video dimensions, 0 until the first frame.
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.I1)]
        internal static extern bool andro_mirror_video_size(IntPtr session, out ushort width, out ushort height);


        internal static string LastError()
        {
            IntPtr value = andro_mirror_last_error();
            return value == IntPtr.Zero ? string.Empty : Marshal.PtrToStringUTF8(value) ?? string.Empty;
        }

        internal static string Version()
        {
            IntPtr value = andro_mirror_version();
            return value == IntPtr.Zero ? string.Empty : Marshal.PtrToStringUTF8(value) ?? string.Empty;
        }

        internal static string DeviceName(IntPtr session)
        {
            IntPtr value = andro_mirror_device_name(session);
            return value == IntPtr.Zero ? string.Empty : Marshal.PtrToStringUTF8(value) ?? string.Empty;
        }
    }
}
