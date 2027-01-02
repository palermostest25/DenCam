using System.Globalization;
using System.Text.Json.Nodes;

namespace DenCam.Core;

/// <summary>Sync cue, saved setups and preview quality.</summary>
public sealed partial class Studio
{
    long cueAt;
    /// <summary>Studio time of the running sync cue; the screen counts down to it and flashes too.</summary>
    public long? CueAt => Interlocked.Read(ref cueAt) is var a && a > 0 ? a : null;
    /// <summary>What only the app can see: laptop power and similar.</summary>
    public Func<IEnumerable<(string, string, Severity, string)>>? HostConditions { get; set; }

    public IReadOnlyList<Camera> CueCameras => [.. Cameras.Where(c => c.Can("cue") && c.Armed && c.Link(Now) == LinkState.Online && c.Clock != null)];

    /// <summary>All screens count down and flash at one moment, so every angle and microphone catches the same event.</summary>
    public async Task<string> SyncCueAsync(bool sound)
    {
        var group = CueCameras;
        var at = Now + 4000;
        if (group.Count == 0 || Interlocked.CompareExchange(ref cueAt, at, 0) != 0) return "No armed camera can show the cue.";
        try
        {
            var results = await Task.WhenAll(group.Select(async c =>
            {
                var offset = c.Clock?.Offset ?? 0;
                return (Camera: c, Offset: offset, Outcome: await CommandAsync(c, "SYNC_CUE", new() { ["atMonoMs"] = (long)(at + offset), ["sound"] = sound }));
            }));
            if (Sessions.Active is { } s && results.Any(r => r.Outcome.Ok) && SetClock(s) is { } start)
            {
                lock (gate) { s.Cues = [.. s.Cues ?? [], Math.Round(at - start)]; Sessions.Save(s); }
                WriteSessionFile(s);
            }
            var lines = results.Select(r => !r.Outcome.Ok ? $"{r.Camera.Name}: {r.Outcome.Message ?? r.Outcome.Code ?? "no answer"}"
                : $"{r.Camera.Name}: flashed" + (r.Outcome.Data.Num("flashMonoMs") is { } f ? string.Create(CultureInfo.InvariantCulture, $" {f - r.Offset - at:+0;-0;+0} ms from target") : "")).ToList();
            foreach (var l in lines) Log($"Sync cue, {l}");
            return string.Join("\n", lines);
        }
        finally { Interlocked.Exchange(ref cueAt, 0); }
    }

    /// <summary>Studio time of the requested start, worked out from any phone that is still recording this session.</summary>
    double? CommonStart(SessionRecord s)
    {
        foreach (var e in s.Cameras)
            if (e.StartOffsetMs is { } offset && Find(e.DeviceId) is { } c && c.SessionId == s.Id && c.Clock is { } clock && c.State.Obj("recording").Num("firstSampleMonoMs") is { } first)
                return first - clock.Offset - offset;
        return null;
    }

    public void SaveSetup(string name)
    {
        var setup = new SavedSetup { Name = name };
        foreach (var c in Cameras)
            if (c.State.Obj("format") is { } f) setup.Cameras[c.Id] = new(c.Name, c.State.Str("lensId"), c.State.Num("zoom") ?? 1, (JsonObject)f.DeepClone());
        Settings.Setups.RemoveAll(s => s.Name == name);
        Settings.Setups.Add(setup);
        SaveSettings();
    }

    /// <summary>Applies each camera's own saved values and says what every one of them did.</summary>
    public async Task<string> ApplySetupAsync(SavedSetup setup) => string.Join("\n", await Task.WhenAll(Cameras.Select(async c =>
    {
        if (!setup.Cameras.TryGetValue(c.Id, out var e)) return $"{c.Name}: not in this setup, unchanged";
        Task<Outcome> Lens() => CommandAsync(c, "SET_CAMERA", new() { ["lensId"] = e.LensId });
        // A lens may not offer the current format, so the format can have to come first.
        var switched = e.LensId != null && e.LensId != c.State.Str("lensId") ? await Lens() : new Outcome(true, null, null);
        var format = await CommandAsync(c, "SET_FORMAT", (JsonObject)e.Format.DeepClone());
        if (!switched.Ok) switched = await Lens();
        if (!format.Ok || !switched.Ok) return $"{c.Name}: not fully applied. {(format.Ok ? switched : format).Message ?? "No answer"}";
        var zoom = await CommandAsync(c, "SET_CAMERA", new() { ["zoom"] = e.Zoom });
        return $"{c.Name}: " + (zoom.Ok ? string.Create(CultureInfo.InvariantCulture, $"{FormatLabel(e.Format)}, zoom {e.Zoom:0.0}×") : $"zoom not applied. {zoom.Message}");
    })));

    public static string FormatLabel(JsonObject? f) => f == null ? "" : $"{(f.Int("height") == 2160 ? "4K" : f.Int("height") + "p")}{f.Int("fps")} {(f.Str("codec") == "hevc" ? "HEVC" : "H.264")}{f.Str("dynamicRange") switch { "hlg" => " HDR", "log" => " Log", _ => "" }}";

    /// <summary>The best picture someone is looking at decides; repeated when a phone reconnects.</summary>
    void AdjustPreviews(long now)
    {
        foreach (var c in Cameras.Where(c => c.Connected))
        {
            var want = Interlocked.Read(ref c.LiveUntil) > now ? c.Can("live-preview") ? "live" : "focus" : Volatile.Read(ref c.Viewers) > 0 ? "focus" : "grid";
            var quality = c.Can("preview-quality") ? Settings.PreviewQuality : null;
            if (c.State.Obj("preview") is not { } p || p.Str("mode") is not { } mode || mode == want && (quality == null || p.Str("quality") == quality)) continue;
            var asked = Interlocked.Read(ref c.PreviewAskedAt);
            if (now - asked <= 3000 || Interlocked.CompareExchange(ref c.PreviewAskedAt, now, asked) != asked) continue;
            _ = CommandAsync(c, "PREVIEW_MODE", quality == null ? new() { ["mode"] = want } : new() { ["mode"] = want, ["quality"] = quality });
        }
    }
    public void Watch(Camera c, bool on) { if (on) Interlocked.Increment(ref c.Viewers); else Interlocked.Decrement(ref c.Viewers); Interlocked.Exchange(ref c.PreviewAskedAt, -10_000); AdjustPreviews(Now); }
    internal void Streamed(Camera c) { var now = Now; if (Interlocked.Exchange(ref c.LiveUntil, now + 5000) >= now) return; Interlocked.Exchange(ref c.PreviewAskedAt, -10_000); AdjustPreviews(now); }

    public string ObsPassword
    {
        get
        {
            if (Settings.Obs.Secret == "") return "";
            try { return System.Text.Encoding.UTF8.GetString(protector.Unprotect(Convert.FromBase64String(Settings.Obs.Secret))); }
            catch (Exception e) when (e is FormatException or System.Security.Cryptography.CryptographicException) { return ""; }
        }
        set { Settings.Obs.Secret = value == "" ? "" : Convert.ToBase64String(protector.Protect(System.Text.Encoding.UTF8.GetBytes(value))); SaveSettings(); }
    }
}
