using System.Diagnostics;
using DenCam.Core;
using DenCam.Studio.Platform;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace DenCam.Studio.Views;

/// <summary>Shared building blocks for the simple list pages.</summary>
public abstract partial class ListPage : Page, IRefresh
{
    protected static Core.Studio Core => App.Core;
    protected readonly StackPanel Body = new() { Spacing = 12, Padding = new(24, 16, 24, 24), MaxWidth = 1100, HorizontalAlignment = HorizontalAlignment.Stretch };

    protected ListPage(string title)
    {
        Background = App.Brush("Base");
        Body.Children.Add(new TextBlock { Text = title, Style = (Style)Application.Current.Resources["Title"] });
        // The Grid takes the full width; without it ScrollViewer places a stretched MaxWidth panel off centre.
        var frame = new Grid();
        frame.Children.Add(Body);
        Content = new ScrollViewer { Content = frame };
    }

    public virtual void Refresh() { }

    protected static TextBlock Text(string t, string brush = "Ink", bool bold = false) => new() { Text = t, TextWrapping = TextWrapping.Wrap, Foreground = App.Brush(brush), FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal, VerticalAlignment = VerticalAlignment.Center };
    protected static Border Panel(params UIElement[] items)
    {
        var s = new StackPanel { Spacing = 10 };
        foreach (var i in items) s.Children.Add(i);
        return new Border { Style = (Style)Application.Current.Resources["PanelStyle"], Child = s };
    }
    protected static StackPanel Row(params UIElement[] items)
    {
        var s = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var i in items) s.Children.Add(i);
        return s;
    }
    protected static Button Button(string text, Func<Task> action, string? id = null)
    {
        var b = new Button { Content = text };
        if (id != null) AutomationProperties.SetAutomationId(b, id);
        b.Click += async (_, _) => { (b.IsEnabled, b.Tag) = (false, "busy"); try { await action(); } finally { (b.IsEnabled, b.Tag) = (true, null); } };
        return b;
    }
    protected static void Reveal(string path) => Process.Start(new ProcessStartInfo("explorer.exe", File.Exists(path) ? $"/select,\"{path}\"" : $"\"{path}\"") { UseShellExecute = false });
}

public sealed partial class SessionsPage : ListPage
{
    readonly StackPanel list = new() { Spacing = 12 };
    string key = "";

    public SessionsPage() : base("Sessions")
    {
        Body.Children.Add(Row(Button("Import from a phone folder", Import)));
        Body.Children.Add(list);
        Refresh();
    }

    static async Task Import()
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(App.Window.AppWindow.Id) { CommitButtonText = "Import" };
        if (await picker.PickSingleFolderAsync() is { } folder) await Ui.Tell("Import", await Core.ImportFolderAsync(folder.Path));
    }

    public override void Refresh()
    {
        var sessions = Core.Sessions.All;
        var transfers = Core.Transfers;
        var now = string.Join('|', sessions.Select(s => $"{s.Id}{s.Active}{s.MasterAudio}{s.FinishNote}{s.Cameras.Count}{s.Cameras.Sum(c => c.ManualOffsetMs + (c.AudioOffsetMs ?? 0))}{transfers.Count(t => t.SessionId == s.Id)}{transfers.Count(t => t.SessionId == s.Id && t.State == TransferState.Verified)}"));
        if (now == key && list.Children.Count > 0) return;
        key = now;
        list.Children.Clear();
        if (sessions.Count == 0) list.Children.Add(Panel(Text("No sessions yet. Press Record all on the Cameras page.", "Muted")));
        foreach (var s in sessions) list.Children.Add(Card(s, [.. transfers.Where(t => t.SessionId == s.Id)]));
    }

    static Border Card(SessionRecord s, List<Transfer> transfers)
    {
        var rows = new StackPanel { Spacing = 8 };
        foreach (var c in s.Cameras)
        {
            var mine = transfers.Where(t => t.DeviceId == c.DeviceId).ToList();
            var safe = mine.Count(t => t.State == TransferState.Verified);
            var state = c.Manifest.Str("state");
            var line = $"{c.Name}: {Ui.Clock(mine.Sum(t => t.Clip.DurationMs))}, {safe} of {mine.Count} segments verified";
            if (c.StartOffsetMs is { } o) line += $", first frame {o:+0;-0;0} ms ±{c.ClockUncertaintyMs:0}";
            if (c.AudioOffsetMs is { } a) line += $", {a / 1000:0.000} s into the master";
            rows.Children.Add(Text(line));
            if (!c.Started) rows.Children.Add(Text($"   Did not record. {c.StartMessage}", "Warn"));
            if (state == "INTERRUPTED") rows.Children.Add(Text($"   Interrupted. {c.StopMessage} The listed segments are complete.", "Warn"));
            if (c.Started && !c.StopConfirmed && !s.Active && state != "COMPLETE") rows.Children.Add(Text("   Stop was never confirmed by this phone.", "Warn"));
            var offset = new NumberBox { Value = c.ManualOffsetMs, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, SmallChange = 1, Width = 130 };
            AutomationProperties.SetName(offset, $"Manual offset for {c.Name} in milliseconds");
            offset.ValueChanged += (_, e) => { if (!double.IsNaN(e.NewValue)) { c.ManualOffsetMs = e.NewValue; Core.Sessions.Save(s); Core.WriteSessionFile(s); } };
            var tools = Row(Text("   Manual offset (ms)", "Muted"), offset);
            if (Core.Find(c.DeviceId) is { Connected: true } camera && safe > 0 && !s.Active)
                tools.Children.Add(Button("Delete verified from phone", async () =>
                {
                    if (!await Ui.Confirm($"Delete {safe} verified segments from {c.Name}?", "Make sure your drive is safe first. After this the copy on the drive is the only one.", "Delete from phone")) return;
                    var r = await Core.DeleteVerifiedAsync(camera, s);
                    if (!r.Ok) await Ui.Tell("Nothing was deleted", r.Message ?? "The phone refused");
                }));
            rows.Children.Add(tools);
        }
        var folder = Core.Destination.Current == null ? null : Core.Destination.Resolve(s.Folder);
        var actions = Row(
            Button("Import DJ recording", async () =>
            {
                var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(App.Window.AppWindow.Id);
                foreach (var e in DenCam.Core.Studio.AudioExtensions) picker.FileTypeFilter.Add(e);
                if (await picker.PickSingleFileAsync() is { } f) await Ui.Tell("DJ recording", await Core.Audio!.ImportAsync(s, f.Path));
            }),
            Button("Line up angles", async () => await Ui.Tell("Audio alignment", await Core.Audio!.AlignAsync(s))),
            Button("Export for editing", async () =>
            {
                if (s.MasterAudio != null && s.Cameras.All(c => c.AudioOffsetMs == null)) await Core.Audio!.AlignAsync(s);
                var r = await Task.Run(() => Core.PrepareAsync(s));
                if (r.Folder == null) await Ui.Tell("Export for editing", r.Message);
                else if (await Ui.Confirm("Export for editing", r.Message + "\n\nDaVinci Resolve: File > Import > Timeline, resolve-timeline.fcpxml.\nFinal Cut Pro: File > Import > XML, final-cut-multicam.fcpxml.\nPremiere Pro: File > Import, premiere.xml.", "Show in Explorer", "Close")) Reveal(r.Folder);
            }, "ExportForEditing"),
            Button("Show in Explorer", async () => { if (folder != null && Directory.Exists(folder)) Reveal(folder); else await Ui.Tell("Nothing copied yet", "The folder appears once the first clip is copied, and only while its drive is connected."); }));
        return Panel(Text(s.Name, bold: true), Text($"{s.Started.LocalDateTime:f}{(s.Active ? ", recording now" : "")}", "Muted"), rows,
            Text(s.MasterAudio == null ? "Master audio: not imported. Record your set in Rekordbox, then import the file here, or choose the folder of your recordings in Settings." : $"Master audio: {s.MasterAudio}", "Muted"), Text(s.Active ? "" : s.FinishNote ?? "", "Ok"), actions);
    }
}

public sealed partial class TransfersPage : ListPage
{
    readonly TextBlock summary = Text(""), drive = Text("", "Muted");
    readonly ProgressBar total = new() { Maximum = 1 };
    readonly StackPanel list = new() { Spacing = 6 };
    readonly Button pause;
    readonly Dictionary<string, (Border Row, TextBlock Text, ProgressBar Bar, Button Action)> rows = [];

    public TransfersPage() : base("Transfers")
    {
        pause = Button("Pause all", () => { Core.PauseAll(!Core.TransfersPaused); return Task.CompletedTask; });
        Body.Children.Add(Panel(summary, total, drive, Row(pause,
            Button("Copy everything", () => { Core.PauseAll(false); Core.Enqueue(Core.Transfers); return Task.CompletedTask; }),
            Button("Change folder", async () => { await Ui.ChooseDestination(); }))));
        Body.Children.Add(Text("Footage stays on the phones after copying. Delete it there from the Sessions page when you are sure. Phones that send straight to this computer clear themselves.", "Muted"));
        Body.Children.Add(list);
        Refresh();
    }

    public override void Refresh()
    {
        var all = Core.Transfers.OrderBy(t => t.State == TransferState.Verified).ThenBy(t => t.State != TransferState.Active).ThenBy(t => t.Clip.Seq).ToList();
        var open = all.Where(t => t.State is not (TransferState.Verified or TransferState.Paused)).ToList();
        double left = open.Sum(t => t.Clip.Bytes - t.Received), rate = open.Sum(t => t.BytesPerSecond), bytes = all.Sum(t => t.Clip.Bytes);
        summary.Text = all.Count == 0 ? "No footage to copy yet." : open.Count == 0 ? $"{all.Count(t => t.State == TransferState.Verified)} clips copied and verified"
            : $"{open.Count} clips left, {Ui.Size(left)}" + (rate > 0 ? $" at {rate * 8 / 1e6:0} Mb/s, about {Ui.Clock(left / rate * 1000)}" : "");
        total.Value = bytes == 0 ? 0 : all.Sum(t => t.Received) / bytes;
        drive.Text = Ui.DestinationText();
        pause.Content = Core.TransfersPaused ? "Resume" : "Pause all";
        var visible = all.Take(200).ToList();
        foreach (var gone in rows.Keys.Except(visible.Select(t => t.Clip.ClipId)).ToList()) rows.Remove(gone);
        for (var i = 0; i < visible.Count; i++)
        {
            var t = visible[i];
            if (!rows.TryGetValue(t.Clip.ClipId, out var r)) rows[t.Clip.ClipId] = r = Make(t);
            var camera = Core.Sessions.Find(t.SessionId)?.Cameras.FirstOrDefault(c => c.DeviceId == t.DeviceId)?.Name;
            r.Text.Text = $"{camera}, segment {t.Clip.Seq}, {Ui.Size(t.Clip.Bytes)}: " + t.State switch
            {
                TransferState.Active => $"copying at {t.BytesPerSecond * 8 / 1e6:0} Mb/s", TransferState.Verified => "verified", TransferState.Paused => "paused",
                TransferState.Failed => "failed. " + t.Detail, TransferState.Waiting => t.Detail, _ => "queued",
            };
            r.Text.Foreground = App.Brush(t.State switch { TransferState.Verified => "Ok", TransferState.Failed => "Rec", TransferState.Active => "Ink", _ => "Muted" });
            r.Bar.Value = t.Clip.Bytes == 0 ? 0 : (double)t.Received / t.Clip.Bytes;
            r.Bar.Visibility = t.State == TransferState.Active ? Visibility.Visible : Visibility.Collapsed;
            r.Action.Content = t.State switch { TransferState.Verified => "Show in Explorer", TransferState.Paused or TransferState.Failed => "Resume", _ => "Pause" };
            var at = list.Children.IndexOf(r.Row);
            if (at == i) continue;
            if (at >= 0) list.Children.RemoveAt(at);
            list.Children.Insert(Math.Min(i, list.Children.Count), r.Row);
        }
        while (list.Children.Count > visible.Count) list.Children.RemoveAt(list.Children.Count - 1);
    }

    static (Border, TextBlock, ProgressBar, Button) Make(Transfer t)
    {
        var text = Text("");
        var bar = new ProgressBar { Maximum = 1 };
        var button = Button("", () =>
        {
            if (t.State == TransferState.Verified) Reveal(t.Path!);
            else if (t.State is TransferState.Paused or TransferState.Failed) Core.Enqueue([t]);
            else Core.Pause([t]);
            return Task.CompletedTask;
        });
        button.HorizontalAlignment = HorizontalAlignment.Right;
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        grid.RowDefinitions.Add(new());
        grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
        Grid.SetColumn(button, 1);
        Grid.SetRow(bar, 1);
        Grid.SetColumnSpan(bar, 2);
        foreach (var e in (UIElement[])[text, button, bar]) grid.Children.Add(e);
        return (new Border { Child = grid, Background = App.Brush("Panel"), CornerRadius = new(8), Padding = new(12, 8, 12, 8) }, text, bar, button);
    }
}

public sealed partial class SettingsPage : ListPage
{
    public SettingsPage() : base("Settings")
    {
        var s = Core.Settings;
        void Save() => Core.SaveSettings();
        ToggleSwitch Toggle(string header, bool on, Action<bool> set) { var t = new ToggleSwitch { Header = header, IsOn = on }; t.Toggled += (_, _) => { set(t.IsOn); Save(); }; return t; }
        NumberBox Number(string header, double value, double min, double max, Action<int> set) { var n = new NumberBox { Header = header, Value = value, Minimum = min, Maximum = max, Width = 260, HorizontalAlignment = HorizontalAlignment.Left, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline }; n.ValueChanged += (_, e) => { if (!double.IsNaN(e.NewValue)) { set((int)e.NewValue); Save(); } }; return n; }
        var shortcuts = new ToggleSwitch { Header = "Global shortcuts", IsOn = s.Shortcuts };
        shortcuts.Toggled += async (_, _) =>
        {
            if (shortcuts.IsOn == s.Shortcuts) return;
            var ok = Hotkeys.Set(shortcuts.IsOn);
            s.Shortcuts = ok && shortcuts.IsOn;
            Save();
            if (ok) return;
            shortcuts.IsOn = false;
            await Ui.Tell("Shortcuts are taken", "Another app already uses one of these combinations.");
        };
        var name = new TextBox { Header = "Studio name", Text = s.Name, MaxLength = 40, Width = 320, HorizontalAlignment = HorizontalAlignment.Left };
        name.LostFocus += (_, _) => { if (name.Text.Trim().Length > 0 && name.Text != s.Name) { s.Name = name.Text.Trim(); Save(); App.Advertise(); } };
        Body.Children.Add(Panel(Text("Studio", bold: true), name, Text($"Studio ID {Protocol.ShortFingerprint(Core.Identity.Fingerprint)}", "Muted"),
            Number("Network port (applies after restart)", s.Port, 1024, 65535, v => s.Port = v), Text($"In use now: {Core.Port}. Phones that lose the port find it again through discovery or by pairing.", "Muted")));
        Body.Children.Add(Panel(Text("Recording", bold: true), Number("Planned length in minutes", s.PlannedMinutes, 5, 720, v => s.PlannedMinutes = v),
            Text("Used to check that every phone has enough storage before you start.", "Muted"), Toggle("Short tone with the sync cue, played by the phones", s.CueSound, v => s.CueSound = v), shortcuts, Text(Hotkeys.Help, "Muted")));
        Body.Children.Add(Panel(Text("Alerts", bold: true), Toggle("Sound for critical alerts", s.AlertSound, v => s.AlertSound = v), Toggle("No Windows notifications for warnings", s.MuteWarnings, v => s.MuteWarnings = v),
            Number("Battery warning below (%)", s.BatteryWarning, 10, 80, v => s.BatteryWarning = v), Number("Battery critical below (%)", s.BatteryCritical, 5, 50, v => s.BatteryCritical = v),
            Number("Storage warning when fewer minutes are left beyond the planned length", s.StorageMargin, 5, 120, v => s.StorageMargin = v), Text("Critical problems always show in the window and as a notification.", "Muted")));
        Body.Children.Add(Panel(Text("Copying", bold: true), Toggle("Copy footage automatically after a session", s.AutoTransfer, v => s.AutoTransfer = v),
            Number("Phones copying at the same time", s.ParallelTransfers, 1, 4, v => s.ParallelTransfers = v), Button("Choose footage folder", async () => { await Ui.ChooseDestination(); })));
        CopyDuring(s, Save);
        AfterRecording(s, Save, Toggle);
        ObsPanel(s, Save, Toggle);
        UpdatePanel(s, Toggle("Check when this page opens", s.CheckForUpdates, v => s.CheckForUpdates = v));
    }

    void CopyDuring(StudioSettings s, Action save)
    {
        var limit = new ComboBox { Header = "At most, per phone", Width = 260 };
        foreach (var v in new SortedSet<int> { 0, 1, 3, 6, 12, s.CopyLimitMBps }) limit.Items.Add(new ComboBoxItem { Content = v == 0 ? "Automatic" : $"{v * 8} Mb/s", Tag = v });
        limit.SelectedItem = limit.Items.First(i => (int)((ComboBoxItem)i).Tag == s.CopyLimitMBps);
        limit.SelectionChanged += (_, _) => { s.CopyLimitMBps = (int)((ComboBoxItem)limit.SelectedItem).Tag; save(); };
        var on = new ToggleSwitch { Header = "Copy finished files during a recording", IsOn = s.CopyWhileRecording };
        limit.IsEnabled = s.CopyWhileRecording;
        on.Toggled += (_, _) => { limit.IsEnabled = s.CopyWhileRecording = on.IsOn; save(); };
        Body.Children.Add(Panel(on, limit, Text("The recording comes first: a phone stops copying when it is hot, low on battery or has dropped a frame, and catches up later. Try it for a full set length before you rely on it.", "Muted")));
    }

    void AfterRecording(StudioSettings s, Action save, Func<string, bool, Action<bool>, ToggleSwitch> toggle)
    {
        var on = toggle("Prepare everything for editing by itself", s.FinishAutomatically, v => s.FinishAutomatically = v);
        AutomationProperties.SetAutomationId(on, "FinishAutomatically");
        var where = Text("", "Muted");
        Button none = null!;
        void Show()
        {
            where.Text = s.DjFolder.Length == 0 ? "Folder of your DJ recordings: not chosen. Choose the one Rekordbox records into, and the right recording is found by its time." : $"Folder of your DJ recordings: {s.DjFolder}";
            none.Visibility = s.DjFolder.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        none = Button("Do not look for it", () => { s.DjFolder = ""; save(); Show(); return Task.CompletedTask; });
        Show();
        Body.Children.Add(Panel(Text("After a recording", bold: true), on,
            Text("Once all footage is on the drive, Studio lines the DJ recording up, cuts it to the footage and writes the files for DaVinci Resolve, Final Cut Pro and Premiere Pro. Then it tells you that you can pack up.", "Muted"),
            where, Row(Button("Choose DJ folder", async () =>
            {
                var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(App.Window.AppWindow.Id) { CommitButtonText = "Look here" };
                if (await picker.PickSingleFolderAsync() is { } folder) { s.DjFolder = folder.Path; save(); Show(); }
            }, "ChooseDjFolder"), none)));
    }

    readonly TextBlock obsStatus = Text("");
    readonly List<(Button Button, Func<bool> On)> live = [];

    void ObsPanel(StudioSettings s, Action save, Func<string, bool, Action<bool>, ToggleSwitch> toggle)
    {
        var host = new TextBox { Header = "Address", Text = s.Obs.Host, Width = 180 };
        var port = new NumberBox { Header = "Port", Value = s.Obs.Port, Minimum = 1, Maximum = 65535, Width = 100 };
        var password = new PasswordBox { Header = "Password", Password = Core.ObsPassword, Width = 200 };
        var on = toggle("Connect to OBS", s.Obs.Enabled, v => { s.Obs.Enabled = v; App.ApplyObs(); });
        AutomationProperties.SetAutomationId(on, "ObsEnabled");
        AutomationProperties.SetAutomationId(obsStatus, "ObsStatus");
        var apply = Button("Apply", () => { s.Obs.Host = host.Text.Trim(); if (!double.IsNaN(port.Value)) s.Obs.Port = (int)port.Value; Core.ObsPassword = password.Password; App.ApplyObs(); return Task.CompletedTask; });
        apply.VerticalAlignment = VerticalAlignment.Bottom;
        var scenes = Button("Add scenes to OBS", async () => await Ui.Tell("OBS scenes", await App.Obs.AddScenesAsync(Core.Cameras.Select(c => (c.Name, App.Feed.Url(c))))));
        var copy = new DropDownButton { Content = "Copy address" };
        var menu = new MenuFlyout();
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            foreach (var c in Core.Cameras)
            {
                var item = new MenuFlyoutItem { Text = c.Name };
                item.Click += (_, _) => { var data = new Windows.ApplicationModel.DataTransfer.DataPackage(); data.SetText(App.Feed.Url(c)); Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data); };
                menu.Items.Add(item);
            }
        };
        copy.Flyout = menu;
        live.Add((scenes, () => App.Obs.State == ObsState.Connected && s.PictureFeed));
        var feed = toggle("Offer camera pictures to OBS on this PC", s.PictureFeed, v => { s.PictureFeed = v; copy.IsEnabled = v; App.ApplyObs(); });
        copy.IsEnabled = s.PictureFeed;
        Body.Children.Add(Panel(Text("OBS Studio", bold: true),
            Text("Optional. Controls OBS on this PC or in your network, and gives it your camera pictures for a live stream. In OBS, turn on Tools > WebSocket Server Settings and copy the password from there.", "Muted"),
            on, Row(host, port, password, apply), obsStatus, toggle("Start and stop the OBS recording together with the cameras", s.Obs.FollowRecording, v => s.Obs.FollowRecording = v), feed,
            Text("These are preview pictures, up to 1280 × 720. The full-quality recording stays on the phones and does not depend on them. Only programs on this PC can read them.", "Muted"), Row(scenes, copy),
            Text("Or add a Browser source in OBS yourself and paste the address, 1920 × 1080.", "Muted")));
        Refresh();
    }

    void UpdatePanel(StudioSettings s, ToggleSwitch auto)
    {
        Release? newer = null;
        TextBlock version = Text(""), status = Text("", "Muted");
        void Show()
        {
            version.Text = $"Version {App.Version}." + (newer == null ? "" : $" Version {newer.Version} is available. Install it before your next gig, not at it.");
            version.Foreground = App.Brush(newer == null ? "Muted" : "Warn");
        }
        async Task Check(bool loud)
        {
            var r = await Release.LatestAsync();
            newer = r?.IsNewer(App.Version) == true ? r : null;
            if (loud) status.Text = r == null ? "The release page cannot be reached." : newer == null ? "This is the newest version." : "";
            Show();
        }
        var get = Button("Download and install", () => newer == null ? Task.CompletedTask : Updater.Install(newer, t => status.Text = t));
        live.Add((get, () => newer != null && !Core.RecordingNow && !Core.Working));
        Show();
        Body.Children.Add(Panel(Text("Updates", bold: true), version, status, Row(Button("Check now", () => Check(true), "CheckNow"), get, new HyperlinkButton { Content = "Open the releases page", NavigateUri = new(Release.Page) }), auto,
            Text("DenCam never installs or restarts anything by itself.", "Muted")));
        if (s.CheckForUpdates && !Core.Working) Loaded += async (_, _) => await Check(false);
    }

    public override void Refresh()
    {
        obsStatus.Text = Core.Settings.Obs.Enabled ? App.ObsText : "";
        obsStatus.Foreground = App.Brush(App.Obs.State == ObsState.Connected ? "Ok" : "Warn");
        foreach (var (b, on) in live) b.IsEnabled = on() && b.Tag == null;
    }
}

public sealed partial class DiagnosticsPage : ListPage
{
    readonly TextBlock log = new() { FontFamily = new("Consolas"), FontSize = 12, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Foreground = App.Brush("Muted") };
    readonly TextBlock network = Text("");
    long at;

    public DiagnosticsPage() : base("Diagnostics")
    {
        Body.Children.Add(Panel(Text("A camera does not connect?", bold: true), network, Text(
            "1. Phone and computer must be on the same Wi-Fi network.\n2. Some routers isolate wireless clients (AP or client isolation, guest networks). Then nothing can connect, even by address. Turn isolation off or use another router.\n" +
            "3. If Windows asks, allow DenCam Studio on private networks. Set the camera Wi-Fi to Private in Windows network settings.\n4. If only discovery is blocked, pair by hand with the address above.", "Muted"), Row(Button("Save report with phone logs", Save))));
        Body.Children.Add(Panel(log));
        Refresh();
    }

    static async Task Save()
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(App.Window.AppWindow.Id) { SuggestedFileName = $"DenCam-report-{DateTime.Now:yyyyMMdd-HHmm}" };
        picker.FileTypeChoices.Add("Text", [".txt"]);
        if (await picker.PickSaveFileAsync() is { } f) await File.WriteAllTextAsync(f.Path, await Core.ReportAsync(App.Version));
    }

    public override void Refresh()
    {
        if (DenCam.Core.Studio.Now - at < 1000) return;
        at = DenCam.Core.Studio.Now;
        network.Text = string.Join("\n", LocalNetwork.Addresses().Select(a => $"{a.Interface}: {a.Ip}:{Core.Port}{(a.Wireless ? " (Wi-Fi)" : "")}").DefaultIfEmpty("No network connection"));
        log.Text = string.Join("\n", Core.LogLines.Reverse().Take(200));
    }
}
