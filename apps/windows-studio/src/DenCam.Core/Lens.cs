using System.Globalization;
using System.Text.Json.Nodes;

namespace DenCam.Core;

/// <summary>A zoom button such as 0.5× or 1×: the lens and the zoom that show it. OtherLens needs another lens, which a phone changes only while it is not recording.</summary>
public sealed record ZoomStop(double Shown, string LensId, double Zoom, bool Selected, bool OtherLens)
{
    public string Label => Text(Shown);
    public static string Text(double v) => (Math.Abs(v - Math.Round(v)) < 0.05 ? Math.Round(v).ToString(CultureInfo.InvariantCulture) : v.ToString("0.0", CultureInfo.InvariantCulture)) + "×";
}

/// <summary>Size of the recorded files compared with the standard for a format.</summary>
public static class VideoQuality
{
    public static readonly (string Label, double Factor)[] All = [("Smaller files", 0.6), ("Standard", 1), ("High", 1.6), ("Best", 2.5)];

    public static long Standard(long width, long height, long fps, string? codec) => (long)(width * height * fps * (codec == "hevc" ? 0.18 : 0.257));
    static long Standard(JsonObject? f) => Math.Max(1, Standard(f.Int("width") ?? 0, f.Int("height") ?? 0, f.Int("fps") ?? 0, f.Str("codec")));
    public static int Of(JsonObject? f)
    {
        var r = (f.Int("bitrate") ?? 0) / (double)Standard(f);
        return Enumerable.Range(0, All.Length).MinBy(i => Math.Abs(All[i].Factor - r));
    }
    public static long Bitrate(JsonObject? f, int quality) => Math.Min(120_000_000, (long)(Standard(f) * All[quality].Factor));
}

public static class Lenses
{
    public static JsonObject? Lens(this Camera c) => c.Capabilities.Arr("lenses").OfType<JsonObject>().FirstOrDefault(l => l.Str("id") == c.State.Str("lensId"));
    /// <summary>Zoom 1 of this lens compared with the main camera.</summary>
    public static double Factor(this JsonObject? lens) => lens.Num("factor") ?? 1;

    static double? ZoomFor(JsonObject lens, double v)
    {
        double z = v / lens.Factor(), low = lens.Num("minZoom") ?? 1, high = lens.Num("maxZoom") ?? 1;
        return z >= low * 0.96 && z <= high * 1.02 ? Math.Clamp(z, low, high) : null;
    }

    public static List<ZoomStop> ZoomStops(this Camera c)
    {
        if (c.Lens() is not { } active || active.Str("id") is not { } id) return [];
        var zoom = c.State.Num("zoom") ?? 1;
        var near = c.Capabilities.Arr("lenses").OfType<JsonObject>().Where(l => l.Str("facing") == active.Str("facing")).ToList();
        static double Round(double v) => Math.Round(v * 10, MidpointRounding.AwayFromZero) / 10;
        var widest = Round(near.Min(l => l.Factor() * (l.Num("minZoom") ?? 1)));
        List<ZoomStop> stops = [];
        foreach (var v in new SortedSet<double>(near.Select(l => Round(l.Factor())).Concat([widest, 1, 2])).Where(v => v >= widest).Take(6))
        {
            var optical = near.FirstOrDefault(l => l.Bool("combined") != true && Math.Abs(l.Factor() - v) < 0.05);
            var target = ZoomFor(active, v) != null && (active.Bool("combined") == true || c.Busy || optical == null) ? active
                : optical ?? near.Where(l => ZoomFor(l, v) != null).MaxBy(l => l.Factor()); // otherwise the lens that has to magnify least
            if (target?.Str("id") is not { } t || ZoomFor(target, v) is not { } z) continue;
            stops.Add(new(v, t, z, Math.Abs(zoom * active.Factor() - v) < 0.05, t != id));
        }
        return stops;
    }
}
