using System.Text.Json.Nodes;
using DenCam.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace DenCam.Studio.Views;

/// <summary>Settings, framing view and detailed health for one camera. Built from what the phone says it supports.</summary>
sealed class Inspector : UserControl
{
    static Core.Studio Core => App.Core;
    readonly Camera camera;
    readonly Image framing = new() { Stretch = Stretch.Uniform, MaxHeight = 420 };
    readonly TextBlock status = Text(""), facts = Text(""), note = Text("", "Warn");
    readonly ComboBox lens = new() { Header = "Lens", HorizontalAlignment = HorizontalAlignment.Stretch }, format = new() { Header = "Format", HorizontalAlignment = HorizontalAlignment.Stretch },
        balance = new() { Header = "White balance", HorizontalAlignment = HorizontalAlignment.Stretch }, turn = new() { Header = "Extra rotation", HorizontalAlignment = HorizontalAlignment.Stretch }, length = new() { Header = "File length", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly TextBlock caution = Text("", "Warn");
    readonly Slider zoom = new() { Header = "Zoom", StepFrequency = 0.1 }, exposure = new() { Header = "Exposure", StepFrequency = 0.1 };
    readonly ToggleSwitch exposureLock = new() { Header = "Lock exposure" }, focusLock = new() { Header = "Lock focus" }, audio = new() { Header = "Scratch audio" }, direct = new() { Header = "Send footage straight to this computer" };
    readonly TextBlock directHelp = Text("For a phone with little storage. Full quality in files of 15 seconds. Each one is sent at once and deleted from the phone when this computer has checked its copy. If the connection stops, the phone stores the footage until it is back. It comes first: other phones pause their copying when it falls behind.");
    readonly TextBox name = new() { Header = "Name", MaxLength = 40 };
    readonly Button arm = new() { HorizontalAlignment = HorizontalAlignment.Stretch }, record = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly List<JsonObject> formats = [];
    readonly Button everywhere = new() { Content = "Use this format on all cameras", HorizontalAlignment = HorizontalAlignment.Stretch };
    bool filling, decoding;
    long shown = -1;
    JsonObject? known;

    static TextBlock Text(string t, string brush = "Muted") => new() { Text = t, TextWrapping = TextWrapping.Wrap, Foreground = App.Brush(brush) };

    public Inspector(Camera c, Action close)
    {
        camera = c;
        Width = 340;
        name.Text = c.Name;
        var top = new Grid();
        top.Children.Add(new TextBlock { Text = "Camera settings", FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        var x = new Button { Content = "Close", HorizontalAlignment = HorizontalAlignment.Right };
        x.Click += (_, _) => close();
        top.Children.Add(x);
        var remove = new Button { Content = "Remove camera" };
        remove.Click += async (_, _) => { if (await Ui.Confirm($"Remove {c.Name}?", "The phone can no longer connect until you pair it again. Its recordings stay on the phone.", "Remove")) { close(); await Core.UnpairAsync(c); } };
        everywhere.Click += async (_, _) =>
        {
            everywhere.IsEnabled = false;
            if (c.State.Obj("format") is { } f) await Ui.Tell("Format on all cameras", await Everywhere(f, audio.IsOn));
            everywhere.IsEnabled = true;
        };
        var open = new Button { Content = "Open in window" };
        open.Click += (_, _) => new FramingWindow(c).Activate();
        AutomationProperties.SetAutomationId(open, "OpenFraming");
        ToolTipService.SetToolTip(length, "If a phone loses power, only the file being written is lost.");
        foreach (var d in (int[])[0, 90, 180, 270]) turn.Items.Add($"{d}°");

        var stack = new StackPanel { Spacing = 12, Padding = new(0, 0, 14, 0) };
        foreach (var e in (UIElement[])[top, framing, Text("Click the picture to focus there."), open, status, note, arm, record, name, direct, directHelp, lens, format, caution, everywhere, audio, zoom, exposure, exposureLock, focusLock, balance, length, turn, facts, remove]) stack.Children.Add(e);
        Content = new Border { Style = (Style)Application.Current.Resources["PanelStyle"], Child = new ScrollViewer { Content = stack } };

        framing.Tapped += Focus;
        name.LostFocus += (_, _) => { if (name.Text.Trim() is { Length: > 0 } n && n != c.Name) Send("SET_NAME", new() { ["name"] = n }, () => c.Name = n); };
        lens.SelectionChanged += (_, _) => { if (lens.SelectedItem is ComboBoxItem { Tag: string id }) Send("SET_CAMERA", new() { ["lensId"] = id }); };
        format.SelectionChanged += (_, _) => { if (format.SelectedIndex >= 0) SendFormat(formats[format.SelectedIndex]); };
        audio.Toggled += (_, _) => { if (c.State.Obj("format") is { } f) SendFormat(f); };
        zoom.ValueChanged += (_, e) => Send("SET_CAMERA", new() { ["zoom"] = Math.Round(e.NewValue, 2) });
        exposure.ValueChanged += (_, _) => SendExposure();
        exposureLock.Toggled += (_, _) => SendExposure();
        focusLock.Toggled += (_, _) => Send("SET_FOCUS", new() { ["mode"] = focusLock.IsOn ? "locked" : "auto" });
        balance.SelectionChanged += (_, _) => { if (balance.SelectedItem is string m) Send("SET_WHITE_BALANCE", new() { ["mode"] = m }); };
        length.SelectionChanged += (_, _) => { if (length.SelectedItem is ComboBoxItem { Tag: long s }) Send("SET_SEGMENT", new() { ["seconds"] = s }); };
        AutomationProperties.SetAutomationId(direct, "SendDirect");
        direct.Toggled += async (_, _) =>
        {
            if (filling || direct.IsOn == c.Direct) return;
            var o = await Core.SetDirectAsync(c, direct.IsOn);
            note.Text = o.Ok ? "" : o.Message ?? o.Code ?? "The camera refused";
            known = null;
        };
        turn.SelectionChanged += (_, _) => { if (turn.SelectedIndex >= 0) Send("SET_ORIENTATION", new() { ["degrees"] = turn.SelectedIndex * 90 }); };
        arm.Click += (_, _) => Send(c.State.Bool("armed") == true ? "DISARM" : "ARM");
        record.Click += async (_, _) =>
        {
            record.IsEnabled = false;
            if (c.RecState == "RECORDING")
            {
                if (await Ui.Confirm($"Stop {c.Name}?", "Other cameras keep recording.", "Stop", "Keep recording")) await Core.StopAsync([c]);
            }
            else
            {
                var s = await Core.RecordAsync(Core.Settings.LastSessionName, [c]);
                if (s.Cameras.FirstOrDefault(k => k.DeviceId == c.Id) is { Started: false } f) note.Text = f.StartMessage;
            }
            record.IsEnabled = true;
        };
        Core.Watch(c, true);
        Refresh();
    }

    bool closed;
    public void Close() { if (closed) return; closed = true; Core.Watch(camera, false); }

    static string Caution(JsonObject? f)
    {
        List<string> parts = [];
        if (f.Int("height") >= 2160 && f.Int("fps") > 30) parts.Add($"4K60 heats the phone and needs about {f.Int("bitrate") / 8 * 3600 / 1_000_000_000} GB per hour. Test it for a full set length before a show.");
        if (f.Str("dynamicRange") == "hlg") parts.Add("HDR needs an editor set to HLG; on ordinary screens it looks flat or too bright otherwise.");
        if (f.Str("dynamicRange") == "log") parts.Add("Log looks grey until you grade it.");
        return string.Join(" ", parts);
    }

    void SendExposure() => Send("SET_EXPOSURE", new() { ["mode"] = exposureLock.IsOn ? "locked" : "auto", ["ev"] = Math.Round(exposure.Value, 1) });
    void SendFormat(JsonObject f) => Send("SET_FORMAT", new() { ["width"] = f.Int("width"), ["height"] = f.Int("height"), ["fps"] = f.Int("fps"), ["codec"] = f.Str("codec"), ["bitrate"] = f.Int("bitrate"), ["dynamicRange"] = f.Str("dynamicRange") ?? "sdr", ["audio"] = audio.IsOn });

    /// <summary>Applies one format to the group and says what every camera did. A camera that cannot do it keeps its own format.</summary>
    static async Task<string> Everywhere(JsonObject f, bool withAudio)
    {
        var lines = await Task.WhenAll(Core.Cameras.Select(async o =>
        {
            var r = await Core.CommandAsync(o, "SET_FORMAT", new() { ["width"] = f.Int("width"), ["height"] = f.Int("height"), ["fps"] = f.Int("fps"), ["codec"] = f.Str("codec"), ["bitrate"] = f.Int("bitrate"), ["dynamicRange"] = f.Str("dynamicRange") ?? "sdr", ["audio"] = withAudio && o.Capabilities.Bool("microphone") == true });
            return $"{o.Name}: {(r.Ok ? CameraTile.Format(f) : $"unchanged, {CameraTile.Format(o.State.Obj("format"))}. {r.Message ?? r.Code}")}";
        }));
        return string.Join("\n", lines);
    }

    async void Send(string action, JsonObject? args = null, Action? then = null)
    {
        if (filling) return;
        var o = await Core.CommandAsync(camera, action, args);
        note.Text = o.Ok ? "" : o.Message ?? o.Code ?? "The camera refused";
        if (o.Ok) then?.Invoke(); else known = null; // show the phone's real values again
    }

    void Focus(object sender, TappedRoutedEventArgs e)
    {
        if (camera.Capabilities.Obj("controls").Bool("focusPoint") != true) { note.Text = "This lens has fixed focus."; return; }
        var p = e.GetPosition(framing);
        focusLock.IsOn = false;
        Send("SET_FOCUS", new() { ["mode"] = "point", ["x"] = Math.Clamp(p.X / framing.ActualWidth, 0, 1), ["y"] = Math.Clamp(p.Y / framing.ActualHeight, 0, 1) });
    }

    void Fill()
    {
        var caps = camera.Capabilities;
        if (caps == null || camera.State == null || known != null && JsonNode.DeepEquals(known, caps)) return;
        known = (JsonObject)caps.DeepClone();
        filling = true;
        lens.Items.Clear();
        formats.Clear();
        format.Items.Clear();
        balance.Items.Clear();
        JsonObject? active = null;
        foreach (var l in caps.Arr("lenses").OfType<JsonObject>())
        {
            var item = new ComboBoxItem { Content = l.Str("name"), Tag = l.Str("id") };
            lens.Items.Add(item);
            if (l.Str("id") == camera.State.Str("lensId")) { lens.SelectedItem = item; active = l; }
        }
        var current = camera.State.Obj("format");
        foreach (var f in (active.Arr("formats")).OfType<JsonObject>())
            foreach (var fps in f.Arr("fps").Select(v => (int)v!))
                foreach (var (codec, range) in f.Arr("codecs").Strings().SelectMany(c => f.Arr("dynamicRanges").Strings().DefaultIfEmpty("sdr").Where(r => r == "sdr" || c == "hevc").Select(r => (c, r))))
                {
                    long w = f.Int("width") ?? 0, h = f.Int("height") ?? 0;
                    var option = new JsonObject { ["width"] = w, ["height"] = h, ["fps"] = fps, ["codec"] = codec, ["bitrate"] = (long)(w * h * fps * (codec == "hevc" ? 0.18 : 0.257)), ["dynamicRange"] = range };
                    if (formats.Any(k => k.Int("width") == w && CameraTile.Format(k) == CameraTile.Format(option))) continue;
                    formats.Add(option);
                    format.Items.Add($"{CameraTile.Format(option)}, about {option.Int("bitrate") / 1_000_000} Mb/s");
                    if (CameraTile.Format(option) == CameraTile.Format(current)) format.SelectedIndex = formats.Count - 1;
                }
        direct.Visibility = directHelp.Visibility = camera.Can("direct") ? Visibility.Visible : Visibility.Collapsed;
        direct.IsOn = camera.Direct;
        length.Items.Clear();
        length.Visibility = camera.Can("segment-length") ? Visibility.Visible : Visibility.Collapsed;
        if (camera.State.Int("segmentSeconds") is { } seconds)
            foreach (var s in new SortedSet<long> { 30, 60, 120, 300, seconds })
            {
                var item = new ComboBoxItem { Content = s < 60 ? $"{s} s" : $"{s / 60} min", Tag = s };
                length.Items.Add(item);
                if (s == seconds) length.SelectedItem = item;
            }
        zoom.Minimum = active.Num("minZoom") ?? 1;
        zoom.Maximum = active.Num("maxZoom") ?? 1;
        zoom.IsEnabled = zoom.Maximum > zoom.Minimum;
        zoom.Value = camera.State.Num("zoom") ?? 1;
        var controls = caps.Obj("controls");
        exposure.Minimum = controls.Num("evMin") ?? 0;
        exposure.Maximum = controls.Num("evMax") ?? 0;
        exposure.IsEnabled = exposure.Maximum > exposure.Minimum;
        exposureLock.IsEnabled = controls.Bool("exposureLock") == true;
        focusLock.IsEnabled = controls.Bool("focusLock") == true;
        foreach (var m in controls.Arr("whiteBalance").Strings()) balance.Items.Add(m);
        balance.IsEnabled = balance.Items.Count > 1;
        audio.IsEnabled = caps.Bool("microphone") == true;
        audio.IsOn = current.Bool("audio") == true;
        DispatcherQueue.TryEnqueue(() => filling = false);
    }

    public void Refresh()
    {
        Fill();
        var now = DenCam.Core.Studio.Now;
        var c = camera;
        var (text, color) = CameraTile.Describe(c, now);
        status.Text = text;
        status.Foreground = App.Brush(color);
        var recording = c.Busy;
        var online = c.Link(now) == LinkState.Online;
        foreach (Control locked in (Control[])[lens, format, everywhere, audio, turn, length, name]) { locked.IsEnabled = online && !recording && (locked != audio || c.Capabilities.Bool("microphone") == true); ToolTipService.SetToolTip(locked, recording ? "Locked while recording" : null); }
        direct.IsEnabled = online;
        length.IsEnabled &= !c.Direct;
        arm.Content = c.State.Bool("armed") == true ? "Turn camera off" : "Arm camera";
        arm.IsEnabled = online && !recording;
        record.Content = c.RecState == "RECORDING" ? "Stop this camera" : "Record this camera";
        record.IsEnabled = online && c.RecState is "RECORDING" or "READY" or "COMPLETE";
        caution.Text = Caution(c.State.Obj("format"));
        caution.Visibility = caution.Text == "" ? Visibility.Collapsed : Visibility.Visible;
        var h = c.Health;
        var clips = c.Manifests.Values.Sum(m => m.Arr("clips").Count);
        facts.Text = string.Join("\n", new[]
        {
            $"{c.Paired.Model} ({c.Paired.Platform})", $"Temperature: {h.Str("thermal") ?? "unknown"}", $"Battery: {(h.Obj("battery").Int("percent") is { } b ? b + " %" : "unknown")}",
            $"Writing: {(h.Int("writeBytesPerSec") is { } w ? $"{w * 8 / 1e6:0.0} Mb/s" : "idle")}", $"Clock uncertainty: {(c.Clock is { } k ? $"±{k.Uncertainty:0.0} ms" : "measuring")}",
            $"Wi-Fi signal: {(h.Obj("network").Int("rssi") is { } r ? r + " dBm" : "not reported")}", $"Clips on phone: {clips}", $"Dropped frames: {c.State.Obj("recording").Int("dropped") ?? 0}",
        });
        if (c.PreviewCount != shown && !decoding) _ = Draw();
    }

    async Task Draw()
    {
        decoding = true;
        shown = camera.PreviewCount;
        try { if (camera.Preview is { } jpeg) framing.Source = await CameraTile.Decode(jpeg, camera.PreviewRotation); }
        catch (Exception e) { Core.Log($"Framing view: {e.Message}"); }
        finally { decoding = false; }
    }
}
