using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using WinRT.Interop;
using Windows.Graphics;

namespace AndroLaunch.WinUI.Native
{
    /// <summary>
    /// AndroLaunch-owned Windows mirror window: our chrome outside the video and
    /// an app-created child HWND rendered by the in-process engine. This is the
    /// WinUI host seam for the native mirror; it is not a scrcpy window and does
    /// not launch an adb/scrcpy process.
    /// </summary>
    internal sealed class NativeMirrorWindow : Window
    {
        private readonly string serial;
        private readonly string serverPath;
        private readonly Grid root;
        private readonly Grid videoHost;
        private readonly TextBlock status;
        private readonly Button stopButton;

        private ChildHwndSurface? surface;
        private MirrorEngineHost? host;
        private bool closed;

        private NativeMirrorWindow(string serial, string serverPath, string? displayName)
        {
            this.serial = serial;
            this.serverPath = serverPath;

            Title = displayName is { Length: > 0 } ? $"Mirror — {displayName}" : $"Mirror — {serial}";
            AppWindow.Resize(new SizeInt32(560, 900));

            root = new Grid();
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var header = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 8,
                Margin = new Thickness(12, 10, 12, 10),
            };

            var title = new TextBlock
            {
                Text = displayName is { Length: > 0 } ? displayName : serial,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            };
            header.Children.Add(title);
            header.Children.Add(new TextBlock
            {
                Text = "in-process engine",
                Opacity = 0.6,
                VerticalAlignment = VerticalAlignment.Center,
            });
            header.Children.Add(new Border
            {
                Width = 1,
                Height = 20,
                Background = new SolidColorBrush(Microsoft.UI.Colors.Gray),
                VerticalAlignment = VerticalAlignment.Center,
            });
            stopButton = new Button { Content = "Stop", VerticalAlignment = VerticalAlignment.Center };
            stopButton.Click += (_, _) =>
            {
                status.Text = "Stopping…";
                host?.Stop();
            };
            header.Children.Add(stopButton);
            Grid.SetRow(header, 0);
            root.Children.Add(header);

            // XAML cannot draw over a child HWND (airspace); the chrome stays in
            // the rows above and below this rectangle.
            videoHost = new Grid { Background = new SolidColorBrush(Microsoft.UI.Colors.Black) };
            videoHost.SizeChanged += (_, _) => UpdateSurfaceBounds();
            videoHost.LayoutUpdated += (_, _) => UpdateSurfaceBounds();
            Grid.SetRow(videoHost, 1);
            root.Children.Add(videoHost);

            status = new TextBlock
            {
                Text = "Preparing the in-process mirror…",
                TextWrapping = TextWrapping.Wrap,
                Opacity = 0.75,
                Margin = new Thickness(12, 8, 12, 10),
            };
            Grid.SetRow(status, 2);
            root.Children.Add(status);

            root.Loaded += (_, _) => StartEngine();
            root.SizeChanged += (_, _) => UpdateSurfaceBounds();
            Closed += (_, _) => Cleanup();

            Content = root;
        }

        internal static bool IsAvailable => MirrorEngineHost.NativeArtifactsAvailable;

        internal static NativeMirrorWindow? TryOpen(string serial, string? displayName, out string error)
        {
            error = string.Empty;
            if (string.IsNullOrWhiteSpace(serial))
            {
                error = "An authorized device serial is required.";
                return null;
            }

            if (!MirrorEngineHost.NativeArtifactsAvailable)
            {
                error =
                    "The in-process mirror artifacts are not staged. Build and copy " +
                    "andro_mirror.dll, andro_adb.dll, AdbWinApi.dll and AdbWinUsbApi.dll " +
                    "into native\\win-x64 (or set ANDROLAUNCH_NATIVE_DIR).";
                return null;
            }

            string? server = MirrorEngineHost.FindServerPath();
            if (server is null)
            {
                error =
                    "scrcpy-server is missing. Stage the pinned server next to the native " +
                    "libraries (tools\\scrcpy-server) or set ANDROLAUNCH_SCRCPY_SERVER.";
                return null;
            }

            try
            {
                var window = new NativeMirrorWindow(serial, server, displayName);
                window.Activate();
                return window;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return null;
            }
        }

        private void StartEngine()
        {
            if (closed || host is not null)
            {
                return;
            }

            try
            {
                IntPtr parent = WindowNative.GetWindowHandle(this);
                surface = new ChildHwndSurface(parent, 1, 1);
                UpdateSurfaceBounds();

                host = new MirrorEngineHost(surface.Handle, serial, serverPath, DispatcherQueue);
                host.StateChanged += OnEngineStateChanged;
                host.Finished += OnEngineFinished;
                host.Start();
            }
            catch (Exception ex)
            {
                status.Text = ex.Message;
                stopButton.IsEnabled = false;
                host?.Dispose();
                host = null;
                surface?.Dispose();
                surface = null;
            }
        }

        private void UpdateSurfaceBounds()
        {
            if (surface is not { IsCreated: true } || videoHost.XamlRoot is null)
            {
                return;
            }

            var transform = videoHost.TransformToVisual(root);
            Windows.Foundation.Point point = transform.TransformPoint(new Windows.Foundation.Point(0, 0));
            double scale = videoHost.XamlRoot.RasterizationScale;

            int x = (int)Math.Round(point.X * scale);
            int y = (int)Math.Round(point.Y * scale);
            int width = (int)Math.Round(videoHost.ActualWidth * scale);
            int height = (int)Math.Round(videoHost.ActualHeight * scale);

            // Engine geometry uses logical points (as laid out by XAML);
            // the child HWND above is positioned in physical pixels.
            host?.Resize(
                (int)Math.Round(videoHost.ActualWidth),
                (int)Math.Round(videoHost.ActualHeight));
        }

        private void OnEngineStateChanged(int state, string deviceName)
        {
            var value = (AndroMirror.State)state;
            string name = string.IsNullOrWhiteSpace(deviceName) ? serial : deviceName;
            status.Text = value switch
            {
                AndroMirror.State.Connecting => $"Connecting to {name} through the in-process adb…",
                AndroMirror.State.Streaming => $"Live · {name} · in-process engine",
                AndroMirror.State.Stopped => "Session stopped.",
                AndroMirror.State.Disconnected => $"{name} disconnected.",
                AndroMirror.State.Error => "The mirror session failed.",
                _ => status.Text,
            };

            if (value is AndroMirror.State.Stopped or AndroMirror.State.Disconnected or AndroMirror.State.Error)
            {
                stopButton.IsEnabled = false;
            }
        }

        private void OnEngineFinished(int result, string detail)
        {
            var value = (AndroMirror.Result)result;
            status.Text = value switch
            {
                AndroMirror.Result.Ok => "Session ended.",
                AndroMirror.Result.Disconnected => "Device disconnected.",
                _ => string.IsNullOrWhiteSpace(detail)
                    ? "The mirror session failed."
                    : $"The mirror session failed: {detail}",
            };
            stopButton.IsEnabled = false;
        }

        private void Cleanup()
        {
            if (closed)
            {
                return;
            }

            closed = true;
            host?.Dispose();
            host = null;
            surface?.Dispose();
            surface = null;
        }
    }
}
