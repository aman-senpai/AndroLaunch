using System;
using System.Runtime.InteropServices;
using System.Threading;
using Androlaunch.Core;
using AndroLaunch.WinUI.Tray;
using Microsoft.UI.Xaml;

namespace AndroLaunch.WinUI
{
    public partial class App : Application
    {
        public static App Instance { get; private set; } = null!;
        public static MainWindow MainWindowInstance { get; private set; } = null!;
        public static TrayIconService? TrayIcon { get; private set; }
        public static bool IsShuttingDown { get; private set; }

        private Mutex? instanceMutex;
        public App()
        {
            InitializeComponent();
            Instance = this;
            UnhandledException += (_, e) =>
            {
                e.Handled = true;
                ShowError("Unexpected error", e.Exception.Message);
            };
        }

        protected override void OnLaunched(LaunchActivatedEventArgs args)
        {
            instanceMutex = new Mutex(true, @"Local\AndroLaunch.WinUI", out bool firstInstance);
            if (!firstInstance)
            {
                IntPtr existing = FindWindow("WinUIDesktopWin32WindowClass", "AndroLaunch");
                if (existing != IntPtr.Zero)
                {
                    ShowWindow(existing, 9);
                    SetForegroundWindow(existing);
                }
                instanceMutex.Dispose();
                instanceMutex = null;
                Exit();
                return;
            }
            AdbHelper.RefreshToolPaths();
            MainWindowInstance = new MainWindow();
            MainWindowInstance.AppWindow.Hide();

            TrayIcon = new TrayIconService(ShowTrayMenu);
            TrayIcon.Initialize();

            TryOpenNativeMirrorFromCommandLine();

            if (!AppSettingsStore.Current.HasCompletedOnboarding)
            {
                ShowMainWindow("devices");
                _ = MainWindowInstance.ShowOnboardingAsync();
            }
        }

        private static void ShowTrayMenu()
        {
            TrayMenuWindow.ShowAtCursor();
        }

        /// <summary>
        /// Development/verification seam for the native host:
        /// <c>AndroLaunch.WinUI.exe --open-mirror-engine &lt;serial&gt;</c>.
        /// Normal mirror actions keep their existing path until the Windows
        /// engine/adb artifacts are shippable.
        /// </summary>
        private static void TryOpenNativeMirrorFromCommandLine()
        {
            string[] arguments = Environment.GetCommandLineArgs();
            int flag = Array.IndexOf(arguments, "--open-mirror-engine");
            if (flag < 0)
            {
                return;
            }

            string? serial = flag + 1 < arguments.Length && !arguments[flag + 1].StartsWith("-", StringComparison.Ordinal)
                ? arguments[flag + 1]
                : null;

            if (string.IsNullOrWhiteSpace(serial))
            {
                ShowMainWindow("devices");
                ShowError("Mirror unavailable", "Pass an authorized device serial after --open-mirror-engine.");
                return;
            }

            Native.NativeMirrorWindow? window = Native.NativeMirrorWindow.TryOpen(serial, null, out string error);
            if (window is null)
            {
                ShowMainWindow("devices");
                ShowError("Mirror unavailable", error);
            }
        }

        public static void ShowMainWindow(string page = "devices", string? serial = null)
        {
            MainWindowInstance.ShowPage(page, serial);
            MainWindowInstance.Activate();
            MainWindowInstance.AppWindow.Show();
        }

        public static void ShowError(string title, string message)
        {
            try
            {
                _ = MainWindowInstance.ShowMessageAsync(title, message);
            }
            catch
            {
                // The tray runs even if the window cannot be shown.
            }
        }

        public static async void Shutdown()
        {
            if (IsShuttingDown)
            {
                return;
            }

            IsShuttingDown = true;
            try
            {
                if (Services.CaptureService.ActiveRecording is { IsRunning: true } recording)
                    await recording.StopAsync();
                if (MainWindowInstance.CurrentPage is Pages.FilesPage files)
                    await files.StopTransfersAsync();
            }
            catch (Exception ex)
            {
                IsShuttingDown = false;
                ShowMainWindow();
                await Ui.ShowErrorAsync("Finish the active operation before exiting", ex.Message);
                return;
            }
            ClipboardSyncService.Dispose();
            TrayIcon?.Dispose();
            TrayIcon = null;
            MainWindowInstance.AllowClose();
            MainWindowInstance.Close();
            Instance.instanceMutex?.Dispose();
            Instance.Exit();
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr FindWindow(string className, string windowName);

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr window, int command);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr window);
    }
}
