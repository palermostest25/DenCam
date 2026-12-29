using System.Diagnostics;
using System.Runtime.InteropServices;
using DenCam.Core;
using DenCam.Studio.Platform;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;

namespace DenCam.Studio.Views;

/// <summary>One camera, as large as you like, for framing. Put it on a second screen if you have one.</summary>
sealed class FramingWindow : Window
{
    readonly Camera camera;
    readonly Image picture = new() { Stretch = Stretch.Uniform };
    readonly TextBlock state = new() { FontWeight = Microsoft.UI.Text.FontWeights.SemiBold }, warning = new() { Foreground = App.Brush("Warn") };
    readonly Border below;
    readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(50) };
    readonly Canvas grid = new() { IsHitTestVisible = false };
    long shown = -1;
    bool decoding;

    public FramingWindow(Camera c)
    {
        camera = c;
        Title = c.Name;
        AppWindow.SetIcon("Assets/DenCam.ico");
        AppWindow.TitleBar.PreferredTheme = Microsoft.UI.Windowing.TitleBarTheme.Dark;
        var scale = Native.GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        AppWindow.Resize(new((int)(960 * scale), (int)(600 * scale)));
        var thirds = new CheckBox { Content = "Grid", IsChecked = true, MinWidth = 0 };
        thirds.Click += (_, _) => grid.Visibility = thirds.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        var top = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { state } };
        if (c.Simulated) top.Children.Add(new TextBlock { Text = "Simulated", Foreground = App.Brush("Warn") });
        below = Plate(warning, HorizontalAlignment.Left, VerticalAlignment.Bottom);
        var over = new Grid { Padding = new(12), Children = { Plate(top, HorizontalAlignment.Left, VerticalAlignment.Top), Plate(thirds, HorizontalAlignment.Right, VerticalAlignment.Top), below } };
        var root = new Grid { Background = new SolidColorBrush(Microsoft.UI.Colors.Black), RequestedTheme = ElementTheme.Dark, Children = { picture, grid, over } };
        root.SizeChanged += (_, e) => Lines(e.NewSize.Width, e.NewSize.Height);
        Content = root;
        timer.Tick += (_, _) => Tick();
        timer.Start();
        App.Core.Watch(c, true);
        Closed += (_, _) => { timer.Stop(); App.Core.Watch(c, false); };
    }

    /// <summary>Keeps text readable on top of any picture.</summary>
    static Border Plate(UIElement child, HorizontalAlignment h, VerticalAlignment v) => new()
    {
        Child = child, HorizontalAlignment = h, VerticalAlignment = v, Padding = new(12, 6, 12, 6), CornerRadius = new(8),
        Background = new SolidColorBrush(Windows.UI.Color.FromArgb(204, 0, 0, 0)),
    };

    void Lines(double w, double h)
    {
        grid.Children.Clear();
        var brush = new SolidColorBrush(Windows.UI.Color.FromArgb(64, 255, 255, 255));
        for (var i = 1; i < 3; i++)
        {
            grid.Children.Add(new Line { X1 = w * i / 3, X2 = w * i / 3, Y2 = h, Stroke = brush });
            grid.Children.Add(new Line { Y1 = h * i / 3, Y2 = h * i / 3, X2 = w, Stroke = brush });
        }
    }

    void Tick()
    {
        var now = Core.Studio.Now;
        var (text, color) = CameraTile.Describe(camera, now);
        (state.Text, state.Foreground) = (text, App.Brush(color));
        var age = camera.PreviewAt == 0 ? 0 : now - camera.PreviewAt;
        warning.Text = camera.Link(now) == LinkState.Offline ? "Offline. This is the last picture." : age > 2000 ? $"Picture is {age / 1000} s old" : "";
        below.Visibility = warning.Text == "" ? Visibility.Collapsed : Visibility.Visible;
        if (camera.PreviewCount != shown && !decoding) _ = Draw();
    }

    async Task Draw()
    {
        decoding = true;
        shown = camera.PreviewCount;
        try { if (camera.Preview is { } jpeg) picture.Source = await CameraTile.Decode(jpeg, camera.PreviewRotation); }
        catch (Exception e) { App.Core.Log($"Framing window: {e.Message}"); }
        finally { decoding = false; }
    }
}

/// <summary>Counts down to the sync flash on this screen too.</summary>
sealed partial class CueOverlay : Grid
{
    readonly TextBlock number = new() { FontSize = 200, FontWeight = Microsoft.UI.Text.FontWeights.Bold, HorizontalAlignment = HorizontalAlignment.Center };
    readonly Brush dark = new SolidColorBrush(Windows.UI.Color.FromArgb(217, 0, 0, 0)), white = new SolidColorBrush(Microsoft.UI.Colors.White);
    readonly StackPanel text;

    public CueOverlay()
    {
        text = new() { VerticalAlignment = VerticalAlignment.Center, Children = { number, new TextBlock { Text = "Sync flash", FontSize = 28, HorizontalAlignment = HorizontalAlignment.Center } } };
        Children.Add(text);
        Visibility = Visibility.Collapsed;
        SetRowSpan(this, 2);
        CompositionTarget.Rendering += (_, _) => Draw();
    }

    void Draw()
    {
        if (App.Core.CueAt is not { } at) { if (Visibility == Visibility.Visible) Visibility = Visibility.Collapsed; return; }
        var left = at - Core.Studio.Now;
        Visibility = Visibility.Visible;
        Background = left <= 0 ? white : dark;
        text.Visibility = left <= 0 ? Visibility.Collapsed : Visibility.Visible;
        if (left > 0) number.Text = $"{(left + 999) / 1000}";
    }
}

static class ObsControls
{
    public static DropDownButton Menu()
    {
        var button = new DropDownButton { Content = App.ObsText };
        AutomationProperties.SetAutomationId(button, "ObsMenu");
        var flyout = new MenuFlyout();
        flyout.Opening += (_, _) =>
        {
            flyout.Items.Clear();
            var o = App.Obs;
            Add(o.Recording ? "Stop OBS recording" : "Start OBS recording", o.Recording ? "Stop the OBS recording?" : null, "The phones keep recording.", "Stop OBS recording", () => o.RecordAsync(!o.Recording));
            Add(o.Streaming ? "End live stream" : "Go live", o.Streaming ? "End the live stream?" : "Go live now?", o.Streaming ? "The cameras keep recording." : "OBS starts streaming to the service set up in OBS.", o.Streaming ? "End stream" : "Go live", () => o.StreamAsync(!o.Streaming));
        };
        button.Flyout = flyout;
        return button;

        void Add(string label, string? question, string text, string yes, Func<Task<Outcome>> work)
        {
            var item = new MenuFlyoutItem { Text = label };
            item.Click += async (_, _) =>
            {
                if (question != null && !await Ui.Confirm(question, text, yes)) return;
                var r = await work();
                if (!r.Ok) await Ui.Tell("OBS did not do that", r.Message ?? $"Code {r.Code ?? "unknown"}");
            };
            flyout.Items.Add(item);
        }
    }
}

/// <summary>Runs only when the operator asks. Studio downloads and checks the installer; the operator starts it.</summary>
static class Updater
{
    public static async Task Install(Release r, Action<string> status)
    {
        var name = $"DenCamStudio-{r.Version}-windows-{(RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "arm64" : "x64")}-setup.exe";
        status("Downloading…");
        try
        {
            var file = await r.DownloadAsync(name, System.IO.Path.Combine(System.IO.Path.GetTempPath(), "DenCam update"));
            status("Downloaded and checked.");
            if (!await Ui.Confirm($"Version {r.Version} is ready", "Studio closes and the installer opens. Cameras, sessions and settings stay.", "Close Studio and install")) return;
            if (App.Core.RecordingNow || App.Core.Working) { status("Waits until recording and copying have ended."); return; }
            Process.Start(new ProcessStartInfo(file) { UseShellExecute = true });
            await App.Shutdown();
            Application.Current.Exit();
        }
        catch (Exception e) when (e is ProtocolException or IOException or HttpRequestException or TaskCanceledException or UnauthorizedAccessException or System.ComponentModel.Win32Exception) { status(e.Message); }
    }
}
