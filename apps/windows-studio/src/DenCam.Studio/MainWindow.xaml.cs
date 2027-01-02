using DenCam.Core;
using DenCam.Studio.Platform;
using DenCam.Studio.Views;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace DenCam.Studio;

/// <summary>Pages refresh from the core on one shared timer, so what is shown is always the current state.</summary>
public interface IRefresh { void Refresh(); }

public sealed partial class MainWindow : Window
{
    readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(250) };
    bool closing;
    int badge;

    public MainWindow()
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(Bar);
        var bar = AppWindow.TitleBar;
        (bar.ButtonForegroundColor, bar.ButtonInactiveForegroundColor, bar.ButtonHoverForegroundColor) = (Microsoft.UI.Colors.White, Microsoft.UI.Colors.Gray, Microsoft.UI.Colors.White);
        (bar.ButtonBackgroundColor, bar.ButtonInactiveBackgroundColor, bar.ButtonHoverBackgroundColor) = (Microsoft.UI.Colors.Transparent, Microsoft.UI.Colors.Transparent, Windows.UI.Color.FromArgb(40, 255, 255, 255));
        AppWindow.SetIcon("Assets/DenCam.ico");
        // Sizes are physical pixels: follow the display scale and never open larger than the screen.
        var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Nearest).WorkArea;
        var scale = Platform.Native.GetDpiForWindow(Handle) / 96.0;
        int w = (int)Math.Min(1440 * scale, area.Width * 0.96), h = (int)Math.Min(920 * scale, area.Height * 0.96);
        AppWindow.MoveAndResize(new(area.X + (area.Width - w) / 2, area.Y + (area.Height - h) / 2, w, h));
        AppWindow.Closing += OnClosing;
        Nav.SelectedItem = Nav.MenuItems[0];
        ((Grid)Content).Children.Add(new CueOverlay());
        Hotkeys.Attach(Handle, Pressed);
        if (!Hotkeys.Set(App.Core.Settings.Shortcuts)) App.Core.Log("Global shortcuts are taken by another app");
        timer.Tick += (_, _) => Tick();
        timer.Start();
    }

    public nint Handle => WinRT.Interop.WindowNative.GetWindowHandle(this);
    public XamlRoot Root => Nav.XamlRoot;

    // Set directly: Frame.Navigate crashes for pages that have no XAML file.
    void Navigate(NavigationView sender, NavigationViewSelectionChangedEventArgs e) => Pages.Content = (e.SelectedItem as NavigationViewItem)?.Tag switch
    {
        "Sessions" => new SessionsPage(),
        "Transfers" => new TransfersPage(),
        "Settings" => new SettingsPage(),
        "Diagnostics" => new DiagnosticsPage(),
        _ => (Page)new CamerasPage(),
    };

    void Pressed(Shortcut s)
    {
        if (Ui.Busy) { Forward(); return; } // a question is open already; show it
        var recording = App.Core.Sessions.Active != null;
        if (s switch { Shortcut.Record => recording, Shortcut.Pause => !recording, _ => !recording && App.Core.Paused == null }) return;
        if (Pages.Content is not CamerasPage) Nav.SelectedItem = Nav.MenuItems[0];
        // Studio stays behind Rekordbox unless it needs an answer. Stopping always does.
        ViaShortcut = true;
        if (s == Shortcut.Stop) Forward();
        (Pages.Content as CamerasPage)?.Do(s);
    }
    public static bool ViaShortcut { get; private set; }
    public void Forward() { ViaShortcut = false; if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } p) p.Restore(); Activate(); Platform.Native.SetForegroundWindow(Handle); }

    void Tick()
    {
        App.FollowSession();
        App.Sleep.Set(App.Core.Awake);
        var open = App.Core.Transfers.Count(t => t.State is not (TransferState.Verified or TransferState.Paused));
        if (open != badge) { badge = open; TransfersItem.Content = open > 0 ? $"Transfers ({open})" : "Transfers"; }
        (Pages.Content as IRefresh)?.Refresh();
    }

    async void OnClosing(AppWindow sender, AppWindowClosingEventArgs e)
    {
        if (closing) return;
        e.Cancel = true;
        if (App.Core.Working && !await Ui.Confirm(App.Core.Sessions.Active != null ? "Cameras are still recording" : App.Core.Finishing ? "Files are still being made" : "Footage is still copying",
            "Closing Studio does not stop the cameras. They keep recording on the phones, and the rest goes on when you open Studio again.", "Close Studio")) return;
        closing = true;
        timer.Stop();
        await App.Shutdown();
        Close();
    }
}

static class Ui
{
    public static bool Busy { get; private set; }

    /// <summary>One dialog at a time. After a global shortcut the window comes forward only when there is something to answer.</summary>
    public static async Task<ContentDialogResult> Show(ContentDialog d)
    {
        while (Busy) await Task.Delay(100);
        Busy = true;
        if (MainWindow.ViaShortcut) App.Window.Forward();
        try { return await d.ShowAsync(); } finally { Busy = false; }
    }

    public static async Task<bool> Confirm(string title, string text, string action, string cancel = "Cancel") => await Show(new ContentDialog
    {
        XamlRoot = App.Window.Root, Title = title, Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap }, PrimaryButtonText = action, CloseButtonText = cancel, DefaultButton = ContentDialogButton.Close,
    }) == ContentDialogResult.Primary;

    public static async Task Tell(string title, string text) => await Show(new ContentDialog
    {
        XamlRoot = App.Window.Root, Title = title, Content = new ScrollViewer { Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true } }, CloseButtonText = "Close",
    });

    public static string Clock(double ms) { var t = TimeSpan.FromMilliseconds(Math.Max(0, ms)); return t.TotalHours >= 1 ? $"{(int)t.TotalHours}:{t:mm\\:ss}" : $"{t:mm\\:ss}"; }
    public static string Size(double bytes) => bytes >= 1e12 ? $"{bytes / 1e12:0.0} TB" : bytes >= 1e9 ? $"{bytes / 1e9:0.0} GB" : $"{bytes / 1e6:0} MB";

    public static async Task ShowFolder(string folder)
    {
        string? path = null;
        try { if (App.Core.Destination.Current != null) path = App.Core.Destination.Resolve(folder); } catch (ProtocolException) { }
        if (path != null && Directory.Exists(path)) System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = false });
        else await Tell("Nothing copied yet", "The folder appears once the first clip is copied, and only while its drive is connected.");
    }

    public static async Task<bool> ChooseDestination()
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(App.Window.AppWindow.Id) { CommitButtonText = "Save footage here" };
        if (await picker.PickSingleFolderAsync() is not { } folder) return false;
        try { App.Core.Destination.Choose(folder.Path); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { await Tell("DenCam cannot write to this folder", e.Message); return false; }
        if (App.Core.Destination.FileSystem == "FAT32") await Tell("This drive is FAT32", "Files on it cannot be larger than 4 GB. DenCam's segments stay below that, but exFAT or NTFS is safer for footage.");
        return true;
    }

    public static string DestinationText()
    {
        var (status, free) = App.Core.Destination.Check();
        var path = App.Core.Destination.Current?.Path;
        return status switch
        {
            DestinationStatus.NotChosen => "Choose where to save footage",
            DestinationStatus.Missing => $"Not connected: {path}",
            DestinationStatus.WrongDrive => $"A different drive is at {path}",
            DestinationStatus.NotWritable => $"Not writable: {path}",
            DestinationStatus.LowSpace => $"Nearly full: {path}, {Size(free)} free",
            _ => $"{path}, {Size(free)} free",
        };
    }
}
