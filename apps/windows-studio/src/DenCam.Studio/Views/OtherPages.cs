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
        b.Click += async (_, _) => { b.IsEnabled = false; try { await action(); } finally { b.IsEnabled = true; } };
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
        var now = string.Join('|', sessions.Select(s => $"{s.Id}{s.Active}{s.MasterAudio}{s.Cameras.Count}{s.Cameras.Sum(c => c.ManualOffsetMs + (c.AudioOffsetMs ?? 0))}{transfers.Count(t => t.SessionId == s.Id)}{transfers.Count(t => t.SessionId == s.Id && t.State == TransferState.Verified)}"));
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
                foreach (var e in MasterAudio.Extensions) picker.FileTypeFilter.Add(e);
                if (await picker.PickSingleFileAsync() is { } f) await Ui.Tell("DJ recording", await MasterAudio.ImportAsync(Core, s, f.Path));
            }),
            Button("Line up angles", async () => await Ui.Tell("Audio alignment", await MasterAudio.AlignAsync(Core, s))),
            Button("Show in Explorer", async () => { if (folder != null && Directory.Exists(folder)) Reveal(folder); else await Ui.Tell("Nothing copied yet", "The folder appears once the first clip is copied, and only while its drive is connected."); }));
        return Panel(Text(s.Name, bold: true), Text($"{s.Started.LocalDateTime:f}{(s.Active ? ", recording now" : "")}", "Muted"), rows,
            Text(s.MasterAudio == null ? "Master audio: not imported. Record your set in Rekordbox, then import the file here." : $"Master audio: {s.MasterAudio}", "Muted"), actions);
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
        Body.Children.Add(Text("Footage stays on the phones after copying. Delete it there from the Sessions page when you are sure.", "Muted"));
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
        var name = new TextBox { Header = "Studio name", Text = s.Name, MaxLength = 40, Width = 320, HorizontalAlignment = HorizontalAlignment.Left };
        name.LostFocus += (_, _) => { if (name.Text.Trim().Length > 0 && name.Text != s.Name) { s.Name = name.Text.Trim(); Save(); App.Advertise(); } };
        Body.Children.Add(Panel(Text("Studio", bold: true), name, Text($"Studio ID {Protocol.ShortFingerprint(Core.Identity.Fingerprint)}", "Muted"),
            Number("Network port (applies after restart)", s.Port, 1024, 65535, v => s.Port = v), Text($"In use now: {Core.Port}. Phones that lose the port find it again through discovery or by pairing.", "Muted")));
        Body.Children.Add(Panel(Text("Recording", bold: true), Number("Planned length in minutes", s.PlannedMinutes, 5, 720, v => s.PlannedMinutes = v),
            Text("Used to check that every phone has enough storage before you start.", "Muted"), Toggle("Sound for critical alerts", s.AlertSound, v => s.AlertSound = v)));
        Body.Children.Add(Panel(Text("Copying", bold: true), Toggle("Copy footage automatically after a session", s.AutoTransfer, v => s.AutoTransfer = v),
            Number("Phones copying at the same time", s.ParallelTransfers, 1, 4, v => s.ParallelTransfers = v), Button("Choose footage folder", async () => { await Ui.ChooseDestination(); })));
        var update = Text($"Version {App.Version}", "Muted");
        Body.Children.Add(Panel(Text("Updates", bold: true), update, Toggle("Check when this page opens", s.CheckForUpdates, v => s.CheckForUpdates = v),
            new HyperlinkButton { Content = "Open the releases page", NavigateUri = new(Updates.Page) }, Text("DenCam never updates or restarts itself.", "Muted")));
        if (s.CheckForUpdates && !Core.Working) Loaded += async (_, _) => { if (await Updates.NewerAsync() is { } v) update.Text = $"Version {App.Version}. Version {v} is available. Install it before your next gig, not at it."; };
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
            "3. If Windows asks, allow DenCam Studio on private networks. Set the camera Wi-Fi to Private in Windows network settings.\n4. If only discovery is blocked, pair by hand with the address above.", "Muted"), Row(Button("Save report", Save))));
        Body.Children.Add(Panel(log));
        Refresh();
    }

    static async Task Save()
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(App.Window.AppWindow.Id) { SuggestedFileName = $"DenCam-report-{DateTime.Now:yyyyMMdd-HHmm}" };
        picker.FileTypeChoices.Add("Text", [".txt"]);
        if (await picker.PickSaveFileAsync() is { } f) await File.WriteAllTextAsync(f.Path, Core.Diagnostics(App.Version));
    }

    public override void Refresh()
    {
        if (DenCam.Core.Studio.Now - at < 1000) return;
        at = DenCam.Core.Studio.Now;
        network.Text = string.Join("\n", LocalNetwork.Addresses().Select(a => $"{a.Interface}: {a.Ip}:{Core.Port}{(a.Wireless ? " (Wi-Fi)" : "")}").DefaultIfEmpty("No network connection"));
        log.Text = string.Join("\n", Core.LogLines.Reverse().Take(200));
    }
}
