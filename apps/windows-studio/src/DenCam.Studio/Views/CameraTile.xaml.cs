using DenCam.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;

namespace DenCam.Studio.Views;

public sealed partial class CameraTile : UserControl
{
    public Camera Camera { get; }
    public CameraTile(Camera c)
    {
        Camera = c;
        InitializeComponent();
        Refresh(false);
        // Pictures are drawn as they arrive; everything else follows the timer of the page.
        var picture = new PreviewPicture(Picture, c, () => Empty.Visibility = Visibility.Collapsed);
        void Arrived() => DispatcherQueue.TryEnqueue(picture.Draw);
        Loaded += (_, _) => { c.PreviewArrived -= Arrived; c.PreviewArrived += Arrived; picture.Open(); picture.Draw(); };
        Unloaded += (_, _) => { c.PreviewArrived -= Arrived; picture.Close(); };
    }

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
        if (c.Direct) facts.Insert(0, App.Core.WaitingSeconds(c) is > 0 and var s ? $"Straight here, {s} s waiting" : "Sends straight here");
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
    }
}
