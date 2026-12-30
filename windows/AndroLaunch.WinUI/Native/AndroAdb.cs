using System;
using System.Runtime.InteropServices;

namespace AndroLaunch.WinUI.Native
{
    /// <summary>
    /// P/Invoke surface for <c>native/adb/include/andro_adb.h</c>. The embedded
    /// AOSP adb server runs on a worker thread inside this process; none of these
    /// calls starts an adb executable.
    /// </summary>
    internal static class AndroAdb
    {
        internal const string Library = "andro_adb";

        internal const int Ok = 0;
        internal const int Error = -1;
        internal const int InvalidArgument = -2;
        internal const int AlreadyRunning = -3;
        internal const int NotRunning = -4;

        static AndroAdb()
        {
            NativeDllResolver.Register();
        }

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_server_start(int port, out IntPtr server);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern void andro_adb_server_stop(IntPtr server);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_server_port(IntPtr server);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_query(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string service,
            out IntPtr output,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_devices(IntPtr server, out IntPtr output, out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_shell(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string command,
            out IntPtr output,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_forward(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string local,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string remote,
            out IntPtr resolved,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_forward_remove(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string local,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_reverse(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string remote,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string local,
            out IntPtr resolved,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_reverse_remove(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string remote,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_push(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string localPath,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string remotePath,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_pull(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string remotePath,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string localPath,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_install(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string serial,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string apkPath,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern int andro_adb_host_command(
            IntPtr server,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string service,
            out IntPtr output,
            out IntPtr error);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern void andro_adb_string_free(IntPtr value);

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern IntPtr andro_adb_version();

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
        internal static extern IntPtr andro_adb_last_error();

        /// <summary>Copies and releases a string returned by the adb library.</summary>
        internal static string? TakeString(IntPtr value)
        {
            if (value == IntPtr.Zero)
            {
                return null;
            }

            try
            {
                return Marshal.PtrToStringUTF8(value);
            }
            finally
            {
                andro_adb_string_free(value);
            }
        }

        internal static string LastError()
        {
            IntPtr value = andro_adb_last_error();
            return value == IntPtr.Zero ? string.Empty : Marshal.PtrToStringUTF8(value) ?? string.Empty;
        }

        internal static string Version()
        {
            IntPtr value = andro_adb_version();
            return value == IntPtr.Zero ? string.Empty : Marshal.PtrToStringUTF8(value) ?? string.Empty;
        }
    }
}
