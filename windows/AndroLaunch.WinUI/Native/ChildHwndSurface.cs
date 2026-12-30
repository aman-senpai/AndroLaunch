using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace AndroLaunch.WinUI.Native
{
    /// <summary>
    /// Host-owned child window passed to <c>andro_mirror_create()</c> as the
    /// native view. SDL wraps this HWND; the engine never creates, shows, hides,
    /// moves or resizes a top-level window. WinUI XAML cannot draw over a child
    /// HWND, so the Mirror window keeps its chrome outside the video rectangle.
    /// </summary>
    internal sealed class ChildHwndSurface : IDisposable
    {
        private const uint WsChild = 0x40000000;
        private const uint WsVisible = 0x10000000;
        private const uint WsClipSiblings = 0x04000000;
        private const uint WsClipChildren = 0x02000000;
        private const uint SwpNoZOrder = 0x0004;
        private const uint SwpNoActivate = 0x0010;
        private const uint SwpShowWindow = 0x0040;

        private static readonly string WindowClassName = "AndroLaunch.NativeMirror." + Guid.NewGuid().ToString("N");
        private static readonly WndProcDelegate WindowProc = DefWindowProc;
        private static bool classRegistered;

        private IntPtr handle;

        internal ChildHwndSurface(IntPtr parent, int width, int height)
        {
            if (parent == IntPtr.Zero)
            {
                throw new ArgumentException("The WinUI parent window handle is required.", nameof(parent));
            }

            EnsureWindowClass();

            IntPtr instance = GetModuleHandle(null);
            handle = CreateWindowEx(
                0,
                WindowClassName,
                string.Empty,
                WsChild | WsVisible | WsClipSiblings | WsClipChildren,
                0,
                0,
                Math.Max(1, width),
                Math.Max(1, height),
                parent,
                IntPtr.Zero,
                instance,
                IntPtr.Zero);

            if (handle == IntPtr.Zero)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not create the mirror surface window.");
            }
        }

        internal IntPtr Handle => handle;

        internal bool IsCreated => handle != IntPtr.Zero;

        internal void SetBounds(int x, int y, int width, int height)
        {
            if (handle == IntPtr.Zero)
            {
                return;
            }

            bool ok = SetWindowPos(
                handle,
                IntPtr.Zero,
                x,
                y,
                Math.Max(1, width),
                Math.Max(1, height),
                SwpNoZOrder | SwpNoActivate | SwpShowWindow);

            if (!ok)
            {
                Debug.WriteLine($"SetWindowPos failed for the mirror surface: {Marshal.GetLastWin32Error()}");
            }
        }

        public void Dispose()
        {
            if (handle == IntPtr.Zero)
            {
                return;
            }

            DestroyWindow(handle);
            handle = IntPtr.Zero;
        }

        private static void EnsureWindowClass()
        {
            if (classRegistered)
            {
                return;
            }

            var windowClass = new WndClassEx
            {
                cbSize = (uint)Marshal.SizeOf<WndClassEx>(),
                style = 0x0001 | 0x0002, // CS_VREDRAW | CS_HREDRAW
                lpfnWndProc = Marshal.GetFunctionPointerForDelegate(WindowProc),
                hInstance = GetModuleHandle(null),
                lpszClassName = WindowClassName,
            };

            ushort atom = RegisterClassEx(ref windowClass);
            if (atom == 0)
            {
                int error = Marshal.GetLastWin32Error();
                const int ErrorClassAlreadyExists = 1410;
                if (error != ErrorClassAlreadyExists)
                {
                    throw new Win32Exception(error, "Could not register the mirror surface window class.");
                }
            }

            classRegistered = true;
        }

        private static IntPtr DefWindowProc(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam)
        {
            return DefWindowProcNative(hwnd, message, wParam, lParam);
        }

        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        private delegate IntPtr WndProcDelegate(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct WndClassEx
        {
            public uint cbSize;
            public uint style;
            public IntPtr lpfnWndProc;
            public int cbClsExtra;
            public int cbWndExtra;
            public IntPtr hInstance;
            public IntPtr hIcon;
            public IntPtr hCursor;
            public IntPtr hbrBackground;
            [MarshalAs(UnmanagedType.LPWStr)] public string? lpszMenuName;
            [MarshalAs(UnmanagedType.LPWStr)] public string? lpszClassName;
            public IntPtr hIconSm;
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern ushort RegisterClassEx(ref WndClassEx windowClass);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateWindowEx(
            uint exStyle,
            string className,
            string windowName,
            uint style,
            int x,
            int y,
            int width,
            int height,
            IntPtr parent,
            IntPtr menu,
            IntPtr instance,
            IntPtr parameter);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool DestroyWindow(IntPtr hwnd);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SetWindowPos(
            IntPtr hwnd,
            IntPtr insertAfter,
            int x,
            int y,
            int width,
            int height,
            uint flags);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr DefWindowProcNative(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr GetModuleHandle(string? moduleName);
    }
}
