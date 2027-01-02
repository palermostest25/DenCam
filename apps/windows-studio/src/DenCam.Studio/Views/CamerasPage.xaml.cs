using DenCam.Core;
using DenCam.Studio.Platform;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace DenCam.Studio.Views;

public sealed partial class CamerasPage : Page, IRefresh
{
    static Core.Studio Core => App.Core;
    readonly Dictionary<string, CameraTile> tiles = [];
    Inspector? inspector;
    bool busy;
    string alertKey = "", networkText = "", shownPlace = "";
    long networkAt;

    public CamerasPage()
    {
        InitializeComponent();
        SessionName.Text = Core.Settings.LastSessionName;
        SessionName.LostFocus += (_, _) => { Core.Settings.LastSessionName = SessionName.Text; Core.SaveSettings(); };
        Unloaded += (_, _) => inspector?.Close();
        obs = ObsControls.Menu();
        Tools.Children.Insert(0, obs);
        Refresh();
    }
    readonly DropDownButton obs;

    CameraTile? Current => Tiles.SelectedItem as CameraTile;

    public void Refresh()
    {
        var cameras = Core.Cameras;
        foreach (var gone in tiles.Keys.Except(cameras.Select(c => c.Id)).ToList()) { Tiles.Items.Remove(tiles[gone]); tiles.Remove(gone); }
        foreach (var c in cameras) if (!tiles.ContainsKey(c.Id)) { Tiles.Items.Add(tiles[c.Id] = new(c)); Resize(this, null); }
        foreach (var t in tiles.Values) t.Refresh(t == Current);
        Welcome.Visibility = cameras.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        inspector?.Refresh();

        var now = DenCam.Core.Studio.Now;
        Camera[] online = [.. cameras.Where(c => c.Link(now) == LinkState.Online)];
        var recording = cameras.Count(c => c.RecState == "RECORDING" && c.Link(now) != LinkState.Offline);
        var ready = online.Count(c => c.RecState is "READY" or "COMPLETE");
        Camera[] off = [.. online.Where(c => c.RecState is not ("READY" or "COMPLETE"))];
        var session = Core.Sessions.Active;
        var pause = session == null ? Core.Paused : null;
        static void Show(UIElement e, bool on) => e.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        static void Write(TextBlock t, string? text) { t.Text = text ?? ""; Show(t, t.Text != ""); }
        Write(EventName, session?.Name ?? pause?.Name);
        Write(SetTitle, session != null && Core.GroupOf(session) is { } g ? Core.Title(g) : null);
        Write(OnBreak, pause == null ? null : $"Break after {(Core.Sets(pause).LastOrDefault() is { } last ? Core.Title(last) : "")}");
        Show(SetName, pause != null);
        Show(SessionName, session == null && pause == null);
        var word = Core.Settings.SetWord.Trim() is { Length: > 0 } w ? w.ToLowerInvariant() : "set";
        if (pause != null) SetName.PlaceholderText = $"Name of {word} {Core.NextSet(pause)}, if you like";
        if (session != null)
        {
            // The longest duration a phone reports; Studio does not run a clock of its own.
            var running = Core.Sessions.AllActive.Select(s => s.Id).ToHashSet();
            Write(Elapsed, Ui.Clock(cameras.Where(c => c.SessionId is { } id && running.Contains(id)).Select(c => c.State.Obj("recording").Int("elapsedMs") ?? 0).DefaultIfEmpty().Max()));
            var expected = Core.Expected.Count;
            Write(Readiness, $"{recording} of {expected} cameras recording");
            Readiness.Foreground = App.Brush(recording == expected ? "Ink" : "Rec");
        }
        else
        {
            Write(Elapsed, null);
            Write(Readiness, cameras.Count == 0 || pause != null ? null : $"{ready} of {cameras.Count} cameras ready");
            Readiness.Foreground = App.Brush(ready == cameras.Count ? "Ok" : "Warn");
            ToolTipService.SetToolTip(Readiness, off.Length == 0 ? null : "Record all turns on the cameras that are off, on every phone that shows DenCam.");
        }
        RecordButton.Content = session != null ? "Stop all" : pause != null ? $"Record {word} {Core.NextSet(pause)}" : "Record all";
        RecordButton.IsEnabled = !busy && (session != null || (Core.Settings.ArmAutomatically ? online.Length : ready) > 0);
        Show(CheckButton, session == null);
        CheckButton.IsEnabled = !busy && cameras.Any(c => c.Connected);
        Show(FinishButton, pause != null);
        Show(PauseButton, session != null);
        FinishButton.IsEnabled = PauseButton.IsEnabled = !busy;
        var sound = Core.SoundText;
        Write(SoundLine, sound?.Text);
        ToolTipService.SetToolTip(SoundLine, sound?.Text);
        if (sound is { } line) SoundLine.Foreground = App.Brush(line.Good ? "Ok" : "Warn");
        var place = Ui.DestinationText();
        if (place != shownPlace)
        {
            shownPlace = place;
            // A long path is shortened; what follows it, the free space, always shows.
            var cut = place.EndsWith(" free") ? place.LastIndexOf(", ") : place.Length;
            (DestinationPath.Text, DestinationFree.Text) = (place[..cut], place[cut..]);
            ToolTipService.SetToolTip(DestinationButton, place);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DestinationButton, place);
        }
        if (now - networkAt > 5000)
        {
            networkAt = now;
            var a = LocalNetwork.Addresses();
            networkText = a.Count == 0 ? "No network. Join the camera Wi-Fi." : $"{a[0].Interface}: {a[0].Ip}:{Core.Port}";
        }
        NetworkText.Text = networkText;
        obs.Visibility = Core.Settings.Obs.Enabled ? Visibility.Visible : Visibility.Collapsed;
        (obs.Content, obs.IsEnabled) = (App.ObsText, App.Obs.State == ObsState.Connected);
        SetupsButton.IsEnabled = !busy && !Core.RecordingNow;
        CueButton.IsEnabled = !busy && Core.CueCameras.Count > 0;
        ShowAlerts();
    }

    void ShowAlerts()
    {
        var alerts = Core.Alerts.Active.Where(a => !a.Acknowledged && a.Severity == Severity.Critical).Take(3).ToList();
        var pack = Core.PackUp;
        var pause = Core.Paused != null;
        var key = string.Join('|', alerts.Select(a => a.Key + a.Message)) + pack + pause;
        if (key == alertKey) return;
        alertKey = key;
        AlertList.Items.Clear();
        foreach (var a in alerts)
        {
            var bar = new InfoBar { IsOpen = true, Severity = InfoBarSeverity.Error, Title = a.Source, Message = a.Message, Margin = new(0, 0, 0, 6), IsClosable = false };
            var ok = new Button { Content = "Acknowledge" };
            ok.Click += (_, _) => Core.Alerts.Acknowledge(a.Key);
            bar.ActionButton = ok;
            AlertList.Items.Add(bar);
        }
        if (pack is { } p)
        {
            var bar = new InfoBar { IsOpen = true, Severity = p.Done ? InfoBarSeverity.Success : InfoBarSeverity.Warning, Title = pause ? p.Done ? "Everything so far is safe" : "Break" : Core.FootageHere ? "You can pack up" : "Do not pack up yet", Message = p.Text, Margin = new(0, 0, 0, 6), IsClosable = false };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(bar, "PackUp");
            if (Core.Events.FirstOrDefault(e => Core.Sets(e).Count > 0) is { } latest)
            {
                var show = new Button { Content = "Show files" };
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(show, "ShowFiles");
                show.Click += async (_, _) => await Ui.ShowFolder(latest.Folder);
                bar.ActionButton = show;
            }
            AlertList.Items.Add(bar);
        }
    }

    void Resize(object sender, SizeChangedEventArgs? e)
    {
        var width = Tiles.ActualWidth;
        if (width < 100 || Tiles.ItemsPanelRoot is not ItemsWrapGrid grid) return;
        var wanted = Core.Settings.TileColumns;
        var columns = wanted > 0 ? Math.Clamp(tiles.Count, 1, wanted) : Math.Clamp((int)(width / 340), 1, tiles.Count switch { <= 1 => 1, <= 4 => 2, _ => 4 });
        var cell = Math.Floor(width / columns) - 1;
        grid.ItemWidth = cell;
        // All cameras stay visible at once when the window allows it; otherwise the grid scrolls.
        var rows = Math.Max(1, (int)Math.Ceiling(Tiles.Items.Count / (double)columns));
        grid.ItemHeight = Math.Min((cell - 12) * 9 / 16 + 92, Math.Max(240, Math.Floor((Tiles.ActualHeight - 4) / rows)));
    }

    void Selected(object sender, SelectionChangedEventArgs e)
    {
        inspector?.Close();
        inspector = Current is { } t ? new Inspector(t.Camera, () => Tiles.SelectedItem = null) : null;
        Side.Content = inspector;
    }

    async void Add(object sender, RoutedEventArgs e) => await PairDialog.Show();
    async void ChooseDestination(object sender, RoutedEventArgs e) { await Ui.ChooseDestination(); }

    async void Check(object sender, RoutedEventArgs e)
    {
        await Run(async () =>
        {
            if (Core.Settings.ArmAutomatically) await Core.WakeAsync(Core.Cameras);
            var report = await Core.PreflightAsync(Core.Cameras);
            (bool Ok, string Text)? sound = Core.Settings.SoundSource == "audacity" ? await Core.TestSoundAsync() : null;
            await Ui.Tell(report.All(r => r.Outcome.Data.Bool("ready") == true) && sound?.Ok != false ? "Everything is ready" : "Something needs attention", Describe(report) + (sound is { } s ? "\n\nAudacity: " + s.Text : ""));
        });
    }

    static string Describe(IEnumerable<(Camera Camera, Outcome Outcome)> report) => string.Join("\n\n", report.Select(r =>
    {
        var issues = r.Outcome.Data.Arr("issues").OfType<System.Text.Json.Nodes.JsonObject>().Select(i => $"   {(i.Str("severity") == "critical" ? "Must fix" : "Check")}: {i.Str("message")}").ToList();
        return $"{r.Camera.Name}: {(!r.Outcome.Ok ? r.Outcome.Message : r.Outcome.Data.Bool("ready") == true ? "ready" : "not ready")}{(issues.Count > 0 ? "\n" + string.Join("\n", issues) : "")}";
    }));

    void FillSetups(object? sender, object e)
    {
        SetupsMenu.Items.Clear();
        var setups = Core.Settings.Setups;
        MenuFlyoutItem Item(string text, Func<Task> work, bool on = true)
        {
            var i = new MenuFlyoutItem { Text = text, IsEnabled = on };
            i.Click += async (_, _) => { if (busy) return; busy = true; try { await work(); } finally { busy = false; } };
            return i;
        }
        foreach (var s in setups) SetupsMenu.Items.Add(Item($"Apply {s.Name}", async () => await Ui.Tell($"Setup {s.Name}", await Core.ApplySetupAsync(s))));
        if (setups.Count > 0) SetupsMenu.Items.Add(new MenuFlyoutSeparator());
        SetupsMenu.Items.Add(Item("Save current setup", async () =>
        {
            var name = new TextBox { Header = "Name", Text = SessionName.Text, MaxLength = 60 };
            var body = new StackPanel { Spacing = 12, Children = { new TextBlock { Text = "Keeps lens, zoom, format and audio of every connected camera, for example under the name of the venue.", TextWrapping = TextWrapping.Wrap }, name } };
            var r = await Ui.Show(new ContentDialog { XamlRoot = App.Window.Root, Title = "Save this setup", Content = body, PrimaryButtonText = "Save", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Primary });
            if (r == ContentDialogResult.Primary && name.Text.Trim() is { Length: > 0 } n) Core.SaveSetup(n);
        }, Core.Cameras.Any(c => c.State != null)));
        if (setups.Count == 0) return;
        var delete = new MenuFlyoutSubItem { Text = "Delete" };
        foreach (var s in setups) delete.Items.Add(Item(s.Name, () => { Core.Settings.Setups.Remove(s); Core.SaveSettings(); return Task.CompletedTask; }));
        SetupsMenu.Items.Add(delete);
    }

    async void Cue(object sender, RoutedEventArgs e)
    {
        var sound = Core.Settings.CueSound;
        if (busy || !await Ui.Confirm("Show the sync cue?", $"All armed phones and this screen count down for four seconds, then flash white together{(sound ? " with a short tone" : "")}. Do it once after Record all and before the set, with the phones or this screen in view of the cameras.", "Start countdown")) return;
        busy = true;
        try
        {
            var r = await Core.SyncCueAsync(sound);
            await Ui.Tell("Sync cue", r + (Core.Sessions.Active == null ? "\n\nNothing was recording, so this was only a rehearsal." : "\n\nThe moment is marked in the files for your editor."));
        }
        finally { busy = false; }
    }

    async Task Run(Func<Task> work) { if (busy) return; busy = true; try { await work(); } finally { busy = false; } }

    async void RecordOrStop(object sender, RoutedEventArgs e) => await Run(Core.Sessions.Active == null ? Record : Stop);
    async void Pause(object sender, RoutedEventArgs e) => await Run(Pause);
    async void Stop(object sender, RoutedEventArgs e) => await Run(Stop);
    public async void Do(Shortcut s) => await Run(s switch { Shortcut.Record => Record, Shortcut.Pause => Pause, _ => Stop });

    async Task Pause()
    {
        if (Core.Settings.AskBeforePause && !await Ui.Confirm("Pause all cameras?", "Every camera finishes this set. The phones stay connected, and the next set goes into the same folder.", "Pause", "Keep recording")) return;
        await Report(await Core.StopAsync());
    }

    async Task Stop()
    {
        if (Core.Sessions.Active == null)
        {
            if (Core.Paused is not { } e || !await Ui.Confirm($"Finish {e.Name}?", "No more sets are added. Studio then completes the folder and tells you when you can pack up.", "Finish", "Not yet")) return;
            Core.FinishEvent();
            return;
        }
        if (!await Ui.Confirm("Stop all cameras?", "Every connected camera finishes its last segment, and the evening is over. What is not copied yet then goes to your drive.", "Stop all", "Keep recording")) return;
        await Report(await Core.StopAllAsync());
    }

    static async Task Report(DenCam.Core.Studio.StopReport? r)
    {
        if (r == null) return;
        if (r.Active)
        {
            var missing = string.Join(", ", r.Cameras.Where(c => c.Started && !c.StopConfirmed).Select(c => c.Name));
            if (await Ui.Confirm("Stop is not confirmed", $"No confirmation from {missing}. Stop it on the phone, or bring it back into range and Studio stops it by itself.", "Close session anyway", "Keep waiting")) Core.ForceClose();
        }
        else if (r.Cameras.Where(c => c.StopMessage != "").ToList() is { Count: > 0 } unclean)
            await Ui.Tell("Stopped, with problems", string.Join("\n", unclean.Select(c => $"{c.Name}: {c.StopMessage}")));
    }

    async Task Record()
    {
        var first = Core.Paused == null;
        if (first) { Core.Settings.LastSessionName = SessionName.Text; Core.SaveSettings(); }
        if (Core.Settings.ArmAutomatically) await Core.WakeAsync(Core.Cameras);
        var report = await Core.PreflightAsync(Core.Cameras);
        var good = report.Where(r => r.Outcome.Data.Bool("ready") == true).Select(r => r.Camera).ToList();
        if (good.Count == 0) { await Ui.Tell("No camera can record", Describe(report)); return; }
        if (good.Count < report.Length && !await Ui.Confirm($"Record with {good.Count} of {report.Length} cameras?", Describe(report.Where(r => !good.Contains(r.Camera))), "Record anyway")) return;
        var s = await Core.RecordAsync(SessionName.Text, good, Core.Paused == null ? "" : SetName.Text);
        if (s.Active) SetName.Text = "";
        var failed = s.Cameras.Where(c => !c.Started).ToList();
        if (failed.Count == 0) return;
        var text = string.Join("\n", failed.Select(c => $"{c.Name}: {c.StartMessage}"));
        if (!s.Active) await Ui.Tell("Nothing is recording", text);
        else if (!await Ui.Confirm($"{failed.Count} camera{(failed.Count == 1 ? "" : "s")} did not start", text + "\n\nThe other cameras are recording.", "Continue without", "Stop all")) await Core.StopAsync();
    }
}
