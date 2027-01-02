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
    /// <summary>What changes while a card stays as it is, so that a number being typed is not lost.</summary>
    readonly List<Action> live = [];
    readonly HashSet<string> working = [];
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
        var events = Core.Events.Select(e => (Event: e, Sets: Core.Sets(e))).Where(e => e.Sets.Count > 0).ToList();
        var old = Core.Sessions.All.Where(s => s.Event == null).ToList();
        static string Of(SessionRecord s) => $"{s.Id}{s.Active}{s.Title}" + string.Concat(s.Cameras.Select(c => $"{c.DeviceId}{c.Started}{c.StopConfirmed}{c.StopMessage}{c.Manifest.Str("state")}{Core.Find(c.DeviceId)?.Connected}{c.Clips.Count > 0}"));
        var now = string.Join('|', events.Select(e => $"{e.Event.Id}{e.Event.Closed}" + string.Concat(e.Sets.SelectMany(g => g.Sessions).Select(Of)))) + "||" + string.Join('|', old.Select(Of)) + Core.RecordingNow + (Core.OpenEvent == null) + Core.Settings.SetWord;
        if (now != key || list.Children.Count == 0)
        {
            key = now;
            live.Clear();
            list.Children.Clear();
            if (events.Count + old.Count == 0) list.Children.Add(Panel(Text("No sessions yet. Press Record all on the Cameras page.", "Muted")));
            foreach (var (e, _) in events) list.Children.Add(Card(e));
            foreach (var s in old)
            {
                var adopt = Button("Make one file per camera", () => { Core.Adopt(s); return Task.CompletedTask; });
                live.Add(() => adopt.IsEnabled = !Core.RecordingNow && adopt.Tag == null);
                var rows = new StackPanel { Spacing = 8 };
                foreach (var c in s.Cameras) rows.Children.Add(CameraRow(s, c));
                list.Children.Add(Panel(Text(s.Name, bold: true), Text($"{s.Started.LocalDateTime:f}", "Muted"), rows, Row(adopt, Button("Show in Explorer", () => Ui.ShowFolder(s.Folder)))));
            }
        }
        foreach (var l in live) l();
    }

    static Border Line() => new() { Height = 1, Background = App.Brush("Line") };

    Border Card(EventRecord e)
    {
        var sets = Core.Sets(e);
        var running = sets.Any(g => g.Active);
        var body = new StackPanel { Spacing = 10 };
        body.Children.Add(Text(e.Name, bold: true));
        body.Children.Add(Text($"{e.Started.LocalDateTime:f}{(running ? ", recording now" : e.Closed == null ? ", on a break" : "")}", "Muted"));
        foreach (var g in sets)
        {
            body.Children.Add(Line());
            body.Children.Add(Row(Text(Core.Title(g), bold: true), Text($"{g.First.Started.LocalDateTime:t}", "Muted")));
            foreach (var s in g.Sessions) foreach (var c in s.Cameras.Where(c => c.Started || c.Clips.Count > 0 || g.Sessions.Count == 1)) body.Children.Add(CameraRow(s, c));
            var files = Text("", "Ok");
            (files.FontFamily, files.IsTextSelectionEnabled) = (new("Consolas"), true);
            live.Add(() =>
            {
                var text = string.Join("\n", g.Sessions.SelectMany(s => (s.Made ?? []).Concat((s.Sounds ?? []).Select(x => x.Made).OfType<MadeFile>())).Select(m => m.File));
                if (files.Text != text) files.Text = text;
                files.Visibility = text == "" ? Visibility.Collapsed : Visibility.Visible;
            });
            body.Children.Add(files);
        }
        body.Children.Add(Line());
        TextBlock status = Text("", "Muted"), making = Text("", "Warn");
        AutomationProperties.SetAutomationId(status, "EventStatus");
        var busy = new ProgressRing { Width = 20, Height = 20 };
        List<Button> buttons = [];
        async Task Work(Func<Task> work) { working.Add(e.Id); foreach (var l in live) l(); try { await work(); } finally { working.Remove(e.Id); } }
        Button Add(string text, Func<Task> action, string? id = null) { var b = Button(text, action, id); buttons.Add(b); return b; }
        var show = Add("Show in Explorer", () => Ui.ShowFolder(e.Folder), "ShowEvent");
        var sound = Add("Add sound recording", async () =>
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(App.Window.AppWindow.Id);
            foreach (var x in SoundFile.Extensions) picker.FileTypeFilter.Add(x);
            if (await picker.PickSingleFileAsync() is not { } f) return;
            string? r = null;
            await Work(async () => r = await Core.AddSoundAsync(f.Path, e));
            await Ui.Tell("Sound recording", r ?? "");
        });
        ToolTipService.SetToolTip(sound, "For a recording from any program. Studio finds the sets it belongs to by ear and cuts it for each.");
        var edit = Add("Edit files", async () =>
        {
            (string Message, string? Folder) r = default;
            await Work(async () => r = await Core.WriteEditFilesAsync(e));
            if (r.Folder is not { } folder) await Ui.Tell("Files for your editor", r.Message ?? "");
            else if (await Ui.Confirm("Files for your editor", r.Message + "\n\nDaVinci Resolve: File > Import > Timeline.\nFinal Cut Pro: File > Import > XML.\nPremiere Pro: File > Import.", "Show in Explorer", "Close")) Reveal(folder);
        }, "ExportForEditing");
        var more = new DropDownButton { Content = "More" };
        AutomationProperties.SetAutomationId(more, "More");
        var menu = new MenuFlyout();
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            void Item(string text, Func<Task> work, bool on = true) { var i = new MenuFlyoutItem { Text = text, IsEnabled = on }; i.Click += async (_, _) => await work(); menu.Items.Add(i); }
            Item("Free up the phones", async () =>
            {
                if (!await Ui.Confirm("Delete this footage from the phones?", "Only what is verified on your drive is deleted. Make sure the drive is safe first: after this its copy is the only one.", "Delete from phones")) return;
                await Ui.Tell("Free up the phones", await Core.FreePhonesAsync(e));
            });
            Item("Make the finished files again", async () =>
            {
                if (await Ui.Confirm("Make the finished files again?", "Uses the names and options from Settings and the offsets entered here. The old files stay; delete them yourself when you do not need them.", "Make them again")) Core.MakeAgain(e);
            }, Core.CanMakeAgain(e));
            if (e.Closed != null && Core.OpenEvent == null) Item("Go on with this event", () => { Core.Reopen(e); return Task.CompletedTask; });
        };
        more.Flyout = menu;
        live.Add(() =>
        {
            var text = running ? "" : Core.Status(e);
            if (status.Text != text) status.Text = text;
            status.Visibility = running ? Visibility.Collapsed : Visibility.Visible;
            making.Text = Core.Making is { } m ? m + "…" : "";
            making.Visibility = making.Text == "" ? Visibility.Collapsed : Visibility.Visible;
            var free = !running && !working.Contains(e.Id);
            foreach (var b in buttons) b.IsEnabled = free && b.Tag == null;
            more.IsEnabled = free;
            busy.IsActive = working.Contains(e.Id);
        });
        body.Children.Add(status);
        body.Children.Add(making);
        body.Children.Add(Row(show, sound, edit, more, busy));
        return Panel(body);
    }

    StackPanel CameraRow(SessionRecord s, SessionCamera c)
    {
        var rows = new StackPanel { Spacing = 6 };
        var line = Text("");
        Button? delete = null;
        List<Transfer> Mine() => [.. Core.Transfers.Where(t => t.SessionId == s.Id && t.DeviceId == c.DeviceId)];
        rows.Children.Add(line);
        if (!c.Started) rows.Children.Add(Text($"Did not record. {c.StartMessage}", "Warn"));
        var state = c.Manifest.Str("state");
        if (state == "INTERRUPTED") rows.Children.Add(Text($"Interrupted. {c.StopMessage} The listed segments are complete.", "Warn"));
        if (c.Started && !c.StopConfirmed && !s.Active && state != "COMPLETE") rows.Children.Add(Text("Stop was never confirmed by this phone.", "Warn"));
        var offset = new NumberBox { Value = c.ManualOffsetMs, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, SmallChange = 1, Width = 130 };
        AutomationProperties.SetName(offset, $"Manual offset for {c.Name} in milliseconds");
        offset.ValueChanged += (_, e) => { if (!double.IsNaN(e.NewValue)) { c.ManualOffsetMs = e.NewValue; Core.Sessions.Save(s); Core.WriteSessionFile(s); } };
        var tools = Row(Text("Manual offset (ms)", "Muted"), offset);
        if (Core.Find(c.DeviceId) is { Connected: true } camera && !s.Active)
        {
            delete = Button("Delete verified from phone", async () =>
            {
                if (!await Ui.Confirm($"Delete {Mine().Count(t => t.State == TransferState.Verified)} verified segments from {c.Name}?", "Make sure your drive is safe first. After this the copy on the drive is the only one.", "Delete from phone")) return;
                var r = await Core.DeleteVerifiedAsync(camera, s);
                if (!r.Ok) await Ui.Tell("Nothing was deleted", r.Message ?? "The phone refused");
            });
            tools.Children.Add(delete);
        }
        rows.Children.Add(tools);
        live.Add(() =>
        {
            var mine = Mine();
            var safe = mine.Count(t => t.State == TransferState.Verified);
            var text = $"{c.Name}: {Ui.Clock(mine.Sum(t => t.Clip.DurationMs))}, {safe} of {mine.Count} segments verified";
            if (c.StartOffsetMs is { } o) text += $", first picture {o:+0;-0;0} ms ±{c.ClockUncertaintyMs ?? 0:0}";
            if (c.HeardOffsetMs != null) text += ", lined up by ear";
            if (line.Text != text) line.Text = text;
            if (delete != null) delete.Visibility = safe > 0 ? Visibility.Visible : Visibility.Collapsed;
        });
        return rows;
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
            Text("Used to check that every phone has enough storage before you start. Counted for each set.", "Muted"),
            Named(Toggle("Turn the cameras on by themselves when I press Record all", s.ArmAutomatically, v => s.ArmAutomatically = v), "ArmAutomatically"),
            Named(Toggle("Ask before a pause", s.AskBeforePause, v => s.AskBeforePause = v), "AskBeforePause"),
            Choice("Cameras next to each other", [("Automatic", 0), ("1", 1), ("2", 2), ("3", 3), ("4", 4)], s.TileColumns, v => { s.TileColumns = v; Save(); }),
            Toggle("Short tone with the sync cue, played by the phones", s.CueSound, v => s.CueSound = v), shortcuts, Text(Hotkeys.Help, "Muted")));
        Body.Children.Add(Panel(Text("Alerts", bold: true), Toggle("Sound for critical alerts", s.AlertSound, v => s.AlertSound = v), Toggle("No Windows notifications for warnings", s.MuteWarnings, v => s.MuteWarnings = v),
            Number("Battery warning below (%)", s.BatteryWarning, 10, 80, v => s.BatteryWarning = v), Number("Battery critical below (%)", s.BatteryCritical, 5, 50, v => s.BatteryCritical = v),
            Number("Storage warning when fewer minutes are left beyond the planned length", s.StorageMargin, 5, 120, v => s.StorageMargin = v), Text("Critical problems always show in the window and as a notification.", "Muted")));
        Body.Children.Add(Panel(Text("Copying", bold: true), Toggle("Copy footage automatically after a session", s.AutoTransfer, v => s.AutoTransfer = v),
            Number("Phones copying at the same time", s.ParallelTransfers, 1, 4, v => s.ParallelTransfers = v), Button("Choose footage folder", async () => { await Ui.ChooseDestination(); })));
        CopyDuring(s, Save);
        SoundPanel(s, Save);
        FilesPanel(s, Save, Toggle);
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

    static T Named<T>(T e, string id) where T : DependencyObject { AutomationProperties.SetAutomationId(e, id); return e; }
    static ComboBox Choice<T>(string header, (string Text, T Value)[] all, T now, Action<T> set)
    {
        var box = new ComboBox { Header = header, Width = 360 };
        foreach (var (text, value) in all) box.Items.Add(new ComboBoxItem { Content = text, Tag = value });
        box.SelectedIndex = Math.Max(0, Array.FindIndex(all, a => Equals(a.Value, now)));
        box.SelectionChanged += (_, _) => set((T)((ComboBoxItem)box.SelectedItem).Tag);
        return box;
    }

    void SoundPanel(StudioSettings s, Action save)
    {
        var busy = new ProgressRing { Width = 20, Height = 20, IsActive = false };
        var test = Button("Test Audacity", async () =>
        {
            busy.IsActive = true;
            (bool Ok, string Text) r;
            try { r = await Core.TestSoundAsync(); } finally { busy.IsActive = false; }
            await Ui.Tell(r.Ok ? "Audacity is ready" : "Audacity is not ready", r.Text);
        }, "TestAudacity");
        live.Add((test, () => !Core.RecordingNow));
        var audacity = new StackPanel { Spacing = 10 };
        foreach (var e in (UIElement[])[
            Text("Studio starts and stops Audacity with the cameras, fetches each set, lines it up by ear and cuts it to the same length as the videos. Once: in Audacity 3, open Preferences > Modules, set mod-script-pipe to Enabled and restart Audacity. Audacity 4 cannot be run by other programs; use a folder with it, or install Audacity 3.7 next to it.", "Muted"),
            Choice("During a break", [("Pause Audacity too", false), ("Keep Audacity recording", true)], s.SoundThroughBreaks, v => { s.SoundThroughBreaks = v; save(); }),
            Row(test, new HyperlinkButton { Content = "Audacity 3.7", NavigateUri = new("https://github.com/audacity/audacity/releases/tag/Audacity-3.7.9") }, busy)]) audacity.Children.Add(e);
        var where = Text("");
        void Where() => (where.Text, where.Foreground) = s.DjFolder == "" ? ("No folder chosen yet.", App.Brush("Warn")) : (s.DjFolder, App.Brush("Muted"));
        Where();
        var folder = new StackPanel { Spacing = 10 };
        foreach (var e in (UIElement[])[
            Text("Record with any program, for example Audacity 4 or Rekordbox: one recording for the whole evening, or one for each set. Save or export it into this folder, also days later. Studio finds the right one by ear, lines it up and cuts it for each set.", "Muted"),
            where, Button("Choose folder", async () =>
            {
                var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(App.Window.AppWindow.Id) { CommitButtonText = "Look here" };
                if (await picker.PickSingleFolderAsync() is { } f) { s.DjFolder = f.Path; save(); Where(); }
            }, "ChooseDjFolder")]) folder.Children.Add(e);
        var off = Text("Only the sound of the phones is used.", "Muted");
        void Show() => (audacity.Visibility, folder.Visibility, off.Visibility) = (s.SoundSource == "audacity" ? Visibility.Visible : Visibility.Collapsed, s.SoundSource == "folder" ? Visibility.Visible : Visibility.Collapsed, s.SoundSource is "audacity" or "folder" ? Visibility.Collapsed : Visibility.Visible);
        Show();
        Body.Children.Add(Panel(Text("Clean sound", bold: true),
            Named(Choice("Comes from", [("The phones only", "off"), ("Audacity 3, run by Studio", "audacity"), ("A folder with recordings", "folder")], s.SoundSource, v => { s.SoundSource = v; save(); Show(); }), "SoundSource"),
            audacity, folder, off, Text("The phones always record their own sound too, so there is a second copy, and everything you say between songs.", "Muted")));
    }

    void FilesPanel(StudioSettings s, Action save, Func<string, bool, Action<bool>, ToggleSwitch> toggle)
    {
        TextBlock pieces = Text("", "Muted"), names = Text("", "Muted");
        names.IsTextSelectionEnabled = true;
        ToggleSwitch keep = null!;
        void Show()
        {
            pieces.Text = s.KeepPieces ? "They take the same space on the drive once more." : "Each part is deleted from the drive after the finished file was read back and checked.";
            pieces.Visibility = keep.Visibility = s.JoinFiles ? Visibility.Visible : Visibility.Collapsed;
            string word = s.SetWord.Trim() is { Length: > 0 } w ? w : "Set", session = s.LastSessionName == "" ? "Session" : s.LastSessionName;
            names.Text = $"Possible: {FileNames.Tokens}\nNow: {string.Join(", ", new[] { "Decks", "Front" }.Select(c => FileNames.File(s.NamePattern, session, word + " 1", c, DateTimeOffset.Now) + ".mp4"))}";
        }
        TextBox Field(string header, string value, int width, Action<string> set) { var t = new TextBox { Header = header, Text = value, MaxLength = 120, Width = width, HorizontalAlignment = HorizontalAlignment.Left }; t.TextChanged += (_, _) => { set(t.Text); save(); Show(); }; return t; }
        keep = toggle("Keep the original parts too", s.KeepPieces, v => { s.KeepPieces = v; Show(); });
        Body.Children.Add(Panel(Text("Finished files", bold: true),
            Named(toggle("Prepare everything for editing by itself", s.FinishAutomatically, v => s.FinishAutomatically = v), "FinishAutomatically"),
            Named(toggle("One file per camera and set", s.JoinFiles, v => { s.JoinFiles = v; Show(); }), "JoinFiles"),
            Text("The parts a phone records are joined without changing a single picture. All files of a set begin at the same moment and lie in one folder, ready to import.", "Muted"),
            keep, pieces, Named(Field("File names", s.NamePattern, 360, v => s.NamePattern = v), "NamePattern"), Field("Word for a set", s.SetWord, 160, v => s.SetWord = v), names,
            toggle("Timelines for DaVinci Resolve, Final Cut Pro and Premiere Pro", s.EditFiles, v => s.EditFiles = v)));
        Show();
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
