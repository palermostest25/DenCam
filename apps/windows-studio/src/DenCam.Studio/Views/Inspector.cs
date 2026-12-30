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
    readonly Slider zoom = Slide(0.05), exposure = Slide(0.1), shutter = Slide(0.05), iso = Slide(0.05), distance = Slide(0.01), kelvin = Slide(50);
    readonly StackPanel stops = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    readonly Microsoft.UI.Xaml.Controls.Primitives.ToggleButton torch = new() { Content = "Light" };
    readonly ComboBox expose = Box("Exposure"), focus = Box("Focus"), quality = Box("Video quality"), pictures = Box("Preview pictures, all phones");
    readonly ToggleSwitch stabilise = new() { Header = "Stabilise the picture" };
    readonly TextBlock measured = Text(""), flicker = Text("Lights that flicker or show bands: try 1/50 or 1/100 with 50 Hz mains, 1/60 or 1/120 with 60 Hz."), limited = Text("", "Warn");
    readonly Canvas thirds = new() { IsHitTestVisible = false, Visibility = Visibility.Collapsed };
    readonly DispatcherTimer drawing = new() { Interval = TimeSpan.FromMilliseconds(30) };
    static readonly (string Tag, string Label)[] Pictures = [("auto", "Automatic"), ("smooth", "Smoothest"), ("saver", "Save power")];
    static Slider Slide(double step) => new() { StepFrequency = step, IsThumbToolTipEnabled = false };
    static ComboBox Box(string header) => new() { Header = header, HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly ToggleSwitch audio = new() { Header = "Scratch audio" }, direct = new() { Header = "Send footage straight to this computer" };
    readonly TextBlock directHelp = Text("For a phone with little storage. Full quality in files of 15 seconds. Each one is sent at once and deleted from the phone when this computer has checked its copy. If the connection stops, the phone stores the footage until it is back. It comes first: other phones pause their copying when it falls behind.");
    readonly TextBox name = new() { Header = "Name", MaxLength = 40 };
    readonly Button arm = new() { HorizontalAlignment = HorizontalAlignment.Stretch }, record = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly List<JsonObject> formats = [];
    readonly Button everywhere = new() { Content = "Use this format on all cameras", HorizontalAlignment = HorizontalAlignment.Stretch };
    bool filling;
    readonly PreviewPicture live;
    JsonObject? known;
    string? knownLens;

    static TextBlock Text(string t, string brush = "Muted") => new() { Text = t, TextWrapping = TextWrapping.Wrap, Foreground = App.Brush(brush) };

    public Inspector(Camera c, Action close)
    {
        camera = c;
        live = new(framing, c);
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

        var view = new Grid { Children = { framing, thirds } };
        view.SizeChanged += (_, e) => FramingWindow.Lines(thirds, e.NewSize.Width, e.NewSize.Height);
        var lines = new CheckBox { Content = "Grid", MinWidth = 0 };
        lines.Click += (_, _) => thirds.Visibility = lines.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        var under = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { open, lines, torch } };
        AutomationProperties.SetAutomationId(torch, "Torch");
        AutomationProperties.SetAutomationId(expose, "Exposure");
        AutomationProperties.SetAutomationId(quality, "VideoQuality");
        AutomationProperties.SetAutomationId(pictures, "PreviewQuality");
        ToolTipService.SetToolTip(stabilise, "For a phone in the hand or on something that shakes. Leave it off on a stand: it crops the picture a little and uses power.");
        foreach (var p in Pictures) pictures.Items.Add(p.Label);
        pictures.SelectedIndex = Math.Max(0, Array.FindIndex(Pictures, p => p.Tag == Core.Settings.PreviewQuality));
        pictures.SelectionChanged += (_, _) => { Core.Settings.PreviewQuality = Pictures[pictures.SelectedIndex].Tag; Core.SaveSettings(); };

        var stack = new StackPanel { Spacing = 12, Padding = new(0, 0, 14, 0) };
        foreach (var e in (UIElement[])[top, view, stops, Text("Click the picture to focus there."), under, status, note, zoom, expose, shutter, iso, flicker, exposure, measured, focus, distance, balance, kelvin, pictures, limited, arm, record, lens, format, quality, caution, everywhere, stabilise, audio, length, turn, name, direct, directHelp, facts, remove]) stack.Children.Add(e);
        Content = new Border { Style = (Style)Application.Current.Resources["PanelStyle"], Child = new ScrollViewer { Content = stack } };

        framing.Tapped += Focus;
        name.LostFocus += (_, _) => { if (name.Text.Trim() is { Length: > 0 } n && n != c.Name) Send("SET_NAME", new() { ["name"] = n }, () => c.Name = n); };
        lens.SelectionChanged += (_, _) => { if (lens.SelectedItem is ComboBoxItem { Tag: string id }) Send("SET_CAMERA", new() { ["lensId"] = id }); };
        format.SelectionChanged += (_, _) => { if (format.SelectedIndex >= 0) SendFormat(formats[format.SelectedIndex]); };
        audio.Toggled += (_, _) => { if (c.State.Obj("format") is { } f) SendFormat(f); };
        Follow(zoom, () => ("SET_CAMERA", new() { ["zoom"] = Math.Round(zoom.Value, 2) }));
        Follow(exposure, () => ("SET_EXPOSURE", Exposure(Look.Str("exposure") ?? "auto")));
        Follow(shutter, () => ("SET_EXPOSURE", Exposure("manual")));
        Follow(iso, () => ("SET_EXPOSURE", Exposure("manual")));
        Follow(distance, () => ("SET_FOCUS", new() { ["mode"] = "manual", ["distance"] = Math.Round(distance.Value, 2) }));
        Follow(kelvin, () => ("SET_WHITE_BALANCE", new() { ["mode"] = "manual", ["temperature"] = kelvin.Value }));
        expose.SelectionChanged += (_, _) => { if (Tag(expose) is { } m) Send("SET_EXPOSURE", Exposure(m)); };
        focus.SelectionChanged += (_, _) => { if (Tag(focus) is { } m) Send("SET_FOCUS", new() { ["mode"] = m }); };
        balance.SelectionChanged += (_, _) => { if (Tag(balance) is { } m) Send("SET_WHITE_BALANCE", m == "manual" ? new() { ["mode"] = m, ["temperature"] = Math.Clamp(kelvin.Value, 2500, 8000) } : new() { ["mode"] = m }); };
        torch.Click += (_, _) => Send("SET_TORCH", new() { ["on"] = torch.IsChecked == true });
        stabilise.Toggled += (_, _) => Send("SET_STABILISATION", new() { ["on"] = stabilise.IsOn });
        quality.SelectionChanged += (_, _) => { if (quality.SelectedIndex >= 0 && c.State.Obj("format") is { } f) { var n = (JsonObject)f.DeepClone(); n["bitrate"] = VideoQuality.Bitrate(f, quality.SelectedIndex); SendFormat(n); } };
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
        drawing.Tick += (_, _) => live.Draw();
        drawing.Start();
        Refresh();
    }

    bool closed;
    public void Close() { if (closed) return; closed = true; drawing.Stop(); live.Close(); Core.Watch(camera, false); }

    static string Caution(JsonObject? f)
    {
        List<string> parts = [];
        if (f.Int("height") >= 2160 && f.Int("fps") > 30) parts.Add($"4K60 heats the phone and needs about {f.Int("bitrate") / 8 * 3600 / 1_000_000_000} GB per hour. Test it for a full set length before a show.");
        if (f.Str("dynamicRange") == "hlg") parts.Add("HDR needs an editor set to HLG; on ordinary screens it looks flat or too bright otherwise.");
        if (f.Str("dynamicRange") == "log") parts.Add("Log looks grey until you grade it.");
        return string.Join(" ", parts);
    }

    /// <summary>What the phone says it is set to; the controls show this and not what was last clicked here.</summary>
    JsonObject? Look => camera.State.Obj("controls");
    static new string? Tag(ComboBox b) => (b.SelectedItem as ComboBoxItem)?.Tag as string;

    /// <summary>Shutter speeds and ISO are felt in steps of doubling, so their sliders hold logarithms.</summary>
    JsonObject Exposure(string mode)
    {
        JsonObject a = new() { ["mode"] = mode, ["ev"] = Math.Round(exposure.Value, 1) };
        // Changing to manual keeps the values the camera uses now.
        if (mode == "manual" && Look.Str("exposure") == "manual") (a["iso"], a["shutterUs"]) = (Math.Round(Math.Pow(2, iso.Value)), Math.Round(1e6 / Math.Pow(2, shutter.Value)));
        return a;
    }

    long touched = -10_000;
    int sending;
    /// <summary>The picture follows the slider: the next value goes out as soon as the phone has answered the last one, and the final one always.</summary>
    void Follow(Slider s, Func<(string, JsonObject)> command)
    {
        var waiting = false;
        s.ValueChanged += async (_, _) =>
        {
            Titles();
            if (filling) return;
            touched = DenCam.Core.Studio.Now;
            if (waiting) return;
            waiting = true;
            while (sending > 0) await Task.Delay(20);
            waiting = false;
            var (action, args) = command();
            Send(action, args);
        };
    }

    void Titles()
    {
        zoom.Header = $"Zoom {zoom.Value * camera.Lens().Factor():0.0}×";
        exposure.Header = $"Brightness {exposure.Value:+0.0;-0.0;0.0}";
        shutter.Header = $"Shutter 1/{Math.Pow(2, shutter.Value):0} s";
        iso.Header = $"ISO {Math.Pow(2, iso.Value):0}";
        distance.Header = "Focus distance, near to far";
        kelvin.Header = $"Colour {kelvin.Value:0} K";
    }

    static void Choices(ComboBox box, IEnumerable<(string Tag, string Label)> items, string? selected)
    {
        var list = items.ToList();
        if (!list.Select(i => i.Tag).SequenceEqual(box.Items.OfType<ComboBoxItem>().Select(i => (string)i.Tag)))
        {
            box.Items.Clear();
            foreach (var (tag, label) in list) box.Items.Add(new ComboBoxItem { Content = label, Tag = tag });
        }
        if (Tag(box) != selected) box.SelectedItem = box.Items.OfType<ComboBoxItem>().FirstOrDefault(i => (string)i.Tag == selected);
    }

    static void Range(Slider s, double? low, double? high, double? value)
    {
        if (low is not { } a || high is not { } b || b <= a) return;
        if (a > s.Maximum) { s.Maximum = b; s.Minimum = a; } else { s.Minimum = a; s.Maximum = b; }
        if (value is { } v) s.Value = Math.Clamp(v, a, b);
    }
    static Visibility Seen(bool on) => on ? Visibility.Visible : Visibility.Collapsed;

    /// <summary>Takes over what the phone reports, except while someone is changing it.</summary>
    void ShowLook(bool online)
    {
        var caps = camera.Capabilities.Obj("controls");
        var lens = camera.Lens();
        if (caps == null || filling || sending > 0 || DenCam.Core.Studio.Now - touched < 700 || expose.IsDropDownOpen || focus.IsDropDownOpen || balance.IsDropDownOpen || quality.IsDropDownOpen) return;
        filling = true;
        var mode = Look.Str("exposure") ?? "auto";
        double? Log(double? v) => v is > 0 and var x ? Math.Log2(x) : null;
        Range(zoom, lens.Num("minZoom"), lens.Num("maxZoom"), camera.State.Num("zoom"));
        Range(exposure, caps.Num("evMin"), caps.Num("evMax"), Look.Num("ev"));
        Range(shutter, Log(1e6 / caps.Num("shutterMaxUs")), Log(1e6 / caps.Num("shutterMinUs")), Log(1e6 / Look.Num("shutterUs")));
        Range(iso, Log(caps.Num("isoMin")), Log(caps.Num("isoMax")), Log(Look.Num("iso")));
        Range(distance, 0, 1, Look.Num("focusDistance"));
        Range(kelvin, caps.Num("temperatureMin"), caps.Num("temperatureMax"), Look.Num("temperature"));
        List<(string, string)> ways = [("auto", "Automatic")];
        if (caps.Bool("exposureLock") == true) ways.Add(("locked", "Locked"));
        if (caps.Num("isoMax") > 0) ways.Add(("manual", "Manual"));
        Choices(expose, ways, mode);
        List<(string, string)> focusing = [("auto", "Automatic")];
        if (Look.Str("focus") == "point") focusing.Add(("point", "On the point you clicked"));
        if (caps.Bool("focusLock") == true) focusing.Add(("locked", "Locked"));
        if (caps.Bool("manualFocus") == true) focusing.Add(("manual", "Manual"));
        Choices(focus, focusing, Look.Str("focus") ?? "auto");
        var whites = caps.Arr("whiteBalance").Strings().Select(m => (m, m == "auto" ? "Automatic" : char.ToUpperInvariant(m[0]) + m[1..].Replace('-', ' '))).ToList();
        if (caps.Num("temperatureMax") > 0) whites.Add(("manual", "Manual"));
        Choices(balance, whites, Look.Str("whiteBalance") ?? "auto");
        zoom.Visibility = Seen(lens.Num("maxZoom") > lens.Num("minZoom"));
        exposure.Visibility = Seen(mode != "manual" && caps.Num("evMax") > caps.Num("evMin"));
        shutter.Visibility = iso.Visibility = flicker.Visibility = Seen(mode == "manual");
        distance.Visibility = Seen(Look.Str("focus") == "manual");
        balance.Visibility = Seen(whites.Count > 1);
        kelvin.Visibility = Seen(Look.Str("whiteBalance") == "manual");
        measured.Text = Look.Num("iso") is { } i && Look.Num("shutterUs") is > 0 and var us ? $"Now 1/{1e6 / us:0} s, ISO {i:0}" : "";
        measured.Visibility = Seen(measured.Text != "" && mode != "manual");
        torch.Visibility = Seen(caps.Bool("torch") == true);
        torch.IsChecked = Look.Bool("torch") == true;
        torch.IsEnabled = online && camera.Armed;
        stabilise.Visibility = Seen(caps.Bool("stabilisation") == true);
        stabilise.IsOn = Look.Bool("stabilised") == true;
        if (camera.State.Obj("format") is { } f)
        {
            Choices(quality, VideoQuality.All.Select((q, n) => (n.ToString(), $"{q.Label}, {VideoQuality.Bitrate(f, n) * 3600 / 8e9:0.0} GB per hour")), VideoQuality.Of(f).ToString());
            for (var n = 0; n < quality.Items.Count; n++)
                if ($"{VideoQuality.All[n].Label}, {VideoQuality.Bitrate(f, n) * 3600 / 8e9:0.0} GB per hour" is var text && quality.Items[n] is ComboBoxItem item && (string)item.Content != text) item.Content = text;
        }
        foreach (var c in (Control[])[zoom, exposure, shutter, iso, distance, kelvin, expose, focus, balance]) c.IsEnabled = online;
        ShowStops(online);
        Titles();
        DispatcherQueue.TryEnqueue(() => filling = false);
    }

    string stopKey = "";
    void ShowStops(bool online)
    {
        var list = camera.ZoomStops();
        var key = string.Join('|', list) + online + camera.Busy;
        if (key == stopKey) return;
        stopKey = key;
        stops.Children.Clear();
        foreach (var s in list)
        {
            var b = new Button { Content = s.Label, MinWidth = 48, IsEnabled = online && !(s.OtherLens && camera.Busy), Foreground = App.Brush(s.Selected ? "Ok" : "Ink") };
            AutomationProperties.SetAutomationId(b, "Zoom" + s.Label);
            if (s.OtherLens && camera.Busy) ToolTipService.SetToolTip(b, "This phone cannot change lens while recording. Choose the lens that joins all cameras before the take, if the list has one.");
            b.Click += (_, _) => Send("SET_CAMERA", s.OtherLens ? new() { ["lensId"] = s.LensId, ["zoom"] = s.Zoom } : new() { ["zoom"] = s.Zoom });
            stops.Children.Add(b);
        }
    }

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
        sending++;
        Outcome o;
        try { o = await Core.CommandAsync(camera, action, args); } finally { sending--; }
        note.Text = o.Ok ? "" : o.Message ?? o.Code ?? "The camera refused";
        if (o.Ok) then?.Invoke(); else known = null; // show the phone's real values again
    }

    void Focus(object sender, TappedRoutedEventArgs e)
    {
        if (camera.Capabilities.Obj("controls").Bool("focusPoint") != true) { note.Text = "This lens has fixed focus."; return; }
        var p = e.GetPosition(framing);
        Send("SET_FOCUS", new() { ["mode"] = "point", ["x"] = Math.Clamp(p.X / framing.ActualWidth, 0, 1), ["y"] = Math.Clamp(p.Y / framing.ActualHeight, 0, 1) });
    }

    void Fill()
    {
        var caps = camera.Capabilities;
        if (caps == null || camera.State == null || known != null && knownLens == camera.State.Str("lensId") && JsonNode.DeepEquals(known, caps)) return;
        knownLens = camera.State.Str("lensId");
        known = (JsonObject)caps.DeepClone();
        filling = true;
        lens.Items.Clear();
        formats.Clear();
        format.Items.Clear();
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
                    var option = new JsonObject { ["width"] = w, ["height"] = h, ["fps"] = fps, ["codec"] = codec, ["bitrate"] = VideoQuality.Standard(w, h, fps, codec), ["dynamicRange"] = range };
                    if (formats.Any(k => k.Int("width") == w && CameraTile.Format(k) == CameraTile.Format(option))) continue;
                    option["bitrate"] = VideoQuality.Bitrate(option, VideoQuality.Of(current));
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
        foreach (Control locked in (Control[])[lens, format, quality, stabilise, everywhere, audio, turn, length, name]) { locked.IsEnabled = online && !recording && (locked != audio || c.Capabilities.Bool("microphone") == true); ToolTipService.SetToolTip(locked, recording ? "Locked while recording" : null); }
        direct.IsEnabled = online;
        length.IsEnabled &= !c.Direct;
        arm.Content = c.State.Bool("armed") == true ? "Turn camera off" : "Arm camera";
        arm.IsEnabled = online && !recording;
        record.Content = c.RecState == "RECORDING" ? "Stop this camera" : "Record this camera";
        record.IsEnabled = online && c.RecState is "RECORDING" or "READY" or "COMPLETE";
        ShowLook(online);
        limited.Text = c.State.Obj("preview").Str("limited") is { Length: > 0 } why ? $"Slower at the moment: {char.ToLowerInvariant(why[0])}{why[1..]}." : "";
        limited.Visibility = Seen(limited.Text != "");
        caution.Text = Caution(c.State.Obj("format"));
        caution.Visibility = caution.Text == "" ? Visibility.Collapsed : Visibility.Visible;
        var h = c.Health;
        var clips = c.Manifests.Values.Sum(m => m.Arr("clips").Count);
        facts.Text = string.Join("\n", new[]
        {
            $"{c.Paired.Model} ({c.Paired.Platform})", $"Temperature: {h.Str("thermal") ?? "unknown"}", $"Battery: {(h.Obj("battery").Int("percent") is { } b ? b + " %" : "unknown")}",
            $"Writing: {(h.Int("writeBytesPerSec") is { } w ? $"{w * 8 / 1e6:0.0} Mb/s" : "idle")}", $"Clock uncertainty: {(c.Clock is { } k ? $"±{k.Uncertainty:0.0} ms" : "measuring")}",
            $"Wi-Fi signal: {(h.Obj("network").Int("rssi") is { } r ? r + " dBm" : "not reported")}", $"Preview: {(c.PreviewRate < 0.5 ? "no pictures" : $"{c.PreviewRate:0} per second{(c.PreviewDelayMs is { } late ? $", {late / 1000:0.0} s behind" : "")}")}", $"Clips on phone: {clips}", $"Dropped frames: {c.State.Obj("recording").Int("dropped") ?? 0}",
        });
    }
}
