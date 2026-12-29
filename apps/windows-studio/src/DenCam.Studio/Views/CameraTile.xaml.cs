using DenCam.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace DenCam.Studio.Views;

public sealed partial class CameraTile : UserControl
{
    public Camera Camera { get; }
    public CameraTile(Camera c) { Camera = c; InitializeComponent(); Refresh(false); }

    long shown;
    bool decoding;

    public static (string Text, string Color) Describe(Camera c, long now)
    {
        var link = c.Link(now);
        if (link == LinkState.Offline) return ("Offline", "Muted");
        return c.RecState switch
        {
            "RECORDING" => ("REC " + Ui.Clock(c.State.Obj("recording").Int("elapsedMs") ?? 0), "Rec"),
            "READY" => ("Ready", "Ok"),
            "COMPLETE" => ("Saved", "Ok"),
            "START_PENDING" => ("Starting", "Warn"),
            "STOP_PENDING" or "FINALISING" => ("Saving", "Warn"),
            "NOT_ARMED" => ("Not armed", "Muted"),
            "PREVIEW" => ("Starting camera", "Muted"),
            "PREFLIGHT_BLOCKED" => ("Needs attention", "Warn"),
            "INTERRUPTED" => ("Interrupted", "Rec"),
            "ERROR" => ("Camera problem", "Rec"),
            _ => ("Connecting", "Muted"),
        };
    }

    public static string Format(System.Text.Json.Nodes.JsonObject? f) => DenCam.Core.Studio.FormatLabel(f);

    public void Refresh(bool selected)
    {
        var now = Core.Studio.Now;
        var c = Camera;
        var (text, color) = Describe(c, now);
        var link = c.Link(now);
        StateText.Text = text;
        StateText.Foreground = App.Brush(color == "Muted" ? "Ink" : color);
        Lamp.Fill = App.Brush(color);
        NameText.Text = c.Name;
        FormatText.Text = Format(c.State.Obj("format"));
        SimTag.Visibility = c.Simulated ? Visibility.Visible : Visibility.Collapsed;
        var h = c.Health;
        List<string> facts = [c.Paired.Model];
        if (h.Obj("battery").Int("percent") is { } b) facts.Add($"{b} %{(h.Obj("battery").Bool("charging") == true ? " charging" : "")}");
        if (h.Obj("storage").Int("freeBytes") is { } free) facts.Add($"{Ui.Size(free)}{(h.Int("estimatedMinutesRemaining") is { } m ? $", ~{(m > 120 ? m / 60 + " h" : m + " min")}{(c.Direct ? " spare" : "")}" : "")}");
        if (c.Direct) facts.Add(App.Core.WaitingSeconds(c) is > 0 and var s ? $"sending straight here, {s} s waiting" : "sends straight here");
        if (h.Str("thermal") is "serious" or "critical") facts.Add("hot");
        HealthText.Text = string.Join("   ", facts);
        ToolTipService.SetToolTip(HealthText, HealthText.Text);

        var alert = App.Core.Alerts.Active.FirstOrDefault(a => a.Key.StartsWith(c.Id));
        ProblemText.Visibility = alert == null ? Visibility.Collapsed : Visibility.Visible;
        if (alert != null) { ProblemText.Text = alert.Message; ProblemText.Foreground = App.Brush(alert.Severity == Severity.Critical ? "Rec" : "Warn"); }

        Veil.Visibility = link == LinkState.Online ? Visibility.Collapsed : Visibility.Visible;
        var seen = c.LastHeard == 0 ? "Open DenCam on this phone" : $"Last heard {(now - c.LastHeard) / 1000} s ago";
        VeilText.Text = link == LinkState.Offline ? $"{seen}{(c.Busy ? "\nIt was recording and keeps recording on its own" : "")}" : seen;
        var age = c.PreviewAt == 0 ? 0 : now - c.PreviewAt;
        AgeText.Text = age > 2000 && link != LinkState.Offline ? $"Picture is {age / 1000} s old" : "";
        Frame.BorderBrush = selected ? App.Brush("Ink") : c.RecState == "RECORDING" && link == LinkState.Online ? App.Brush("Rec") : App.Brush("Line");
        AutomationProperties.SetName(this, $"{c.Name}, {text}{(alert == null ? "" : ", " + alert.Message)}");
        if (c.PreviewCount != shown && !decoding) _ = Show(Picture, c, () => shown = c.PreviewCount);
    }

    async Task Show(Image target, Camera c, Action done)
    {
        decoding = true;
        try
        {
            if (c.Preview is not { } jpeg) return;
            target.Source = await Decode(jpeg, c.PreviewRotation);
            Empty.Visibility = Visibility.Collapsed;
        }
        catch (Exception e) { App.Core.Log($"Preview could not be drawn: {e.Message}"); }
        finally { decoding = false; done(); }
    }

    public static async Task<ImageSource> Decode(byte[] jpeg, int rotation)
    {
        using var stream = new InMemoryRandomAccessStream();
        await stream.WriteAsync(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(jpeg));
        stream.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(stream);
        var turn = new BitmapTransform { Rotation = rotation switch { 90 => BitmapRotation.Clockwise90Degrees, 180 => BitmapRotation.Clockwise180Degrees, 270 => BitmapRotation.Clockwise270Degrees, _ => BitmapRotation.None } };
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, turn, ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
        var source = new SoftwareBitmapSource();
        await source.SetBitmapAsync(bitmap);
        return source;
    }
}
