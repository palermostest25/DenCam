using System.Text;

namespace DenCam.Core;

/// <summary>The session as an editor sees it: one track per camera, the DJ recording, and markers. All times are milliseconds from the start of the timeline.</summary>
public sealed class EditTimeline
{
    public sealed record Item(string Path, string Name, double Start, double Length, int Width, int Height, int Fps, string? Range, bool Audio);
    public sealed record Track(string Name, List<Item> Items);
    public sealed record Placed(Item Item, int Start, int Length);

    public string Name { get; private init; } = "";
    public int Fps { get; private init; }
    public int Width { get; private init; }
    public int Height { get; private init; }
    public List<Track> Tracks { get; private set; } = [];
    public Item? Master { get; private set; }
    public List<(double At, string Text)> Markers { get; private set; } = [];

    /// <summary><paramref name="files"/> maps clip IDs to verified copies. Null when there is nothing to put on a timeline.</summary>
    public static EditTimeline? Create(SessionRecord s, IReadOnlyDictionary<string, string> files, (string Path, double Length)? master)
    {
        var used = s.Cameras.Select(c => (Camera: c, Clips: ClipInfo.From(c.Manifest).Where(k => files.ContainsKey(k.ClipId) && k.DurationMs > 0 && k.Fps > 0).ToList())).Where(u => u.Clips.Count > 0).ToList();
        if (used.Count == 0) return null;
        var main = used[0].Clips[0];
        // With the DJ recording aligned, its start is zero. Cameras without a match are placed by their measured start.
        var aligned = used.Where(u => u.Camera.AudioOffsetMs != null).Select(u => u.Camera.AudioOffsetMs!.Value - (u.Camera.StartOffsetMs ?? 0)).ToList();
        var zero = master != null && aligned.Count > 0 ? aligned.Average() : 0;
        var upright = main.Rotation % 180 != 0;
        var line = new EditTimeline
        {
            Name = s.Name, Fps = used.SelectMany(u => u.Clips).GroupBy(k => k.Fps).OrderByDescending(g => g.Count()).ThenByDescending(g => g.Key).First().Key,
            Width = upright ? main.Height : main.Width, Height = upright ? main.Width : main.Height,
        };
        foreach (var (c, clips) in used)
        {
            var origin = (master != null ? c.AudioOffsetMs : null) ?? zero + (c.StartOffsetMs ?? 0);
            var speed = 1 + (master != null ? c.AudioDriftPpm ?? 0 : 0) / 1e6;
            double At(ClipInfo k) => origin + c.ManualOffsetMs + k.StartPtsUs / 1000.0 * speed;
            line.Tracks.Add(new(c.Name, [.. clips.Select(k =>
            {
                var turned = k.Rotation % 180 != 0;
                return new Item(files[k.ClipId], $"{c.Name} {k.Seq}", At(k), k.DurationMs, turned ? k.Height : k.Width, turned ? k.Width : k.Height, k.Fps, k.DynamicRange, k.AudioCodec != null);
            })]));
            foreach (var k in clips.Where(k => k.GapBeforeUs > 1e6 / k.Fps)) line.Markers.Add((At(k), $"{c.Name}: {k.GapBeforeUs / 1000} ms missing before this file"));
        }
        foreach (var q in s.Cues ?? []) line.Markers.Add((zero + q, "Sync flash"));
        if (master is { } m) line.Master = new(m.Path, "DJ recording", 0, m.Length, 0, 0, line.Fps, null, true);
        line.FromZero();
        return line;
    }

    /// <summary>The part of the DJ recording that lies under the footage, in milliseconds from its beginning. Null when they do not meet.</summary>
    public (double From, double Length)? Overlap()
    {
        if (Master is not { } m) return null;
        var items = Tracks.SelectMany(t => t.Items).ToList();
        double from = Math.Max(items.Min(i => i.Start), m.Start), to = Math.Min(items.Max(i => i.Start + i.Length), m.Start + m.Length);
        return to - from < 1000 ? null : (from - m.Start, to - from);
    }

    /// <summary>Puts the cut piece where the whole recording was. The timeline then begins with the footage.</summary>
    public void Use(string cut, (double From, double Length) part)
    {
        Master = Master! with { Path = cut, Start = Master.Start + part.From, Length = part.Length };
        FromZero();
    }

    /// <summary>An editor's timeline cannot begin before zero.</summary>
    void FromZero()
    {
        var line = this;
        var first = Math.Min(line.Tracks.SelectMany(t => t.Items).Min(i => i.Start), line.Master?.Start ?? double.PositiveInfinity);
        line.Tracks = [.. line.Tracks.Select(t => new Track(t.Name, [.. t.Items.Select(i => i with { Start = i.Start - first })]))];
        if (line.Master is { } d) line.Master = d with { Start = d.Start - first };
        line.Markers = [.. line.Markers.Select(k => (Math.Max(0, k.At - first), k.Text)).OrderBy(k => k.Item1)];
    }

    static int Length(double ms, int fps) => Math.Max(1, (int)(ms * fps / 1000 + 0.01));

    /// <summary>Whole frames. Neighbouring files stay joined: rounding never leaves a one-frame hole or an overlap.</summary>
    public List<Placed> Place(Track t)
    {
        List<Placed> list = [];
        foreach (var i in t.Items.OrderBy(i => i.Start))
        {
            var start = (int)Math.Round(i.Start * Fps / 1000, MidpointRounding.AwayFromZero);
            if (list.Count > 0)
            {
                var p = list[^1];
                var end = p.Start + p.Length;
                if (Math.Abs(start - end) == 1) start = end;
                else if (start < end) list[^1] = p with { Length = Math.Max(1, start - p.Start) };
            }
            list.Add(new(i, start, Length(i.Length, Fps)));
        }
        return list;
    }
    IEnumerable<Track> MasterTrack(string name) => Master is { } m ? [new(name, [m])] : [];
    public int Frames => Tracks.Concat(MasterTrack("")).SelectMany(Place).Max(p => p.Start + p.Length);

    static string Escape(string s) => s.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;").Replace("\"", "&quot;");

    /// <summary>File URL of a local path (C:\Footage\…) or a network share (\\server\share\…).</summary>
    public static string Url(string path)
    {
        var parts = path.Replace('\\', '/').Split('/');
        var tail = string.Join('/', parts.Select((p, i) => i == 0 && p.EndsWith(':') ? p : Uri.EscapeDataString(p)));
        return tail.StartsWith("//") ? "file:" + tail : "file:///" + tail.TrimStart('/');
    }

    // ---- FCPXML ----

    /// <summary><paramref name="multicam"/> makes one Final Cut multicam clip. Otherwise each camera gets its own lane, which DaVinci Resolve reads too.</summary>
    public string Fcpxml(bool multicam)
    {
        string T(int frames) => $"{frames}/{Fps}s";
        List<(string Id, string Body)> formats = [];
        List<string> resources = [];
        Dictionary<string, (string Asset, string Format)> refs = [];
        var next = 1;
        string Id() => $"r{next++}";
        string Format(int w, int h, int f, string? range)
        {
            var body = $"frameDuration=\"100/{f * 100}s\" width=\"{w}\" height=\"{h}\" colorSpace=\"{(range == "hlg" ? "9-18-9 (Rec. 2020 HLG)" : "1-1-1 (Rec. 709)")}\"/>";
            if (formats.FirstOrDefault(x => x.Body == body).Id is { } known) return known;
            var id = Id();
            formats.Add((id, body));
            return id;
        }
        var sequence = Format(Width, Height, Fps, null);
        foreach (var i in Tracks.SelectMany(t => t.Items))
        {
            string f = Format(i.Width, i.Height, i.Fps, i.Range), a = Id();
            refs[i.Path] = (a, f);
            resources.Add($"<asset id=\"{a}\" name=\"{Escape(i.Name)}\" start=\"0s\" duration=\"{Length(i.Length, i.Fps)}/{i.Fps}s\" hasVideo=\"1\" format=\"{f}\"{(i.Audio ? " hasAudio=\"1\" audioSources=\"1\" audioChannels=\"1\" audioRate=\"48000\"" : "")}><media-rep kind=\"original-media\" src=\"{Url(i.Path)}\"/></asset>");
        }
        if (Master is { } m)
        {
            var a = Id();
            refs[m.Path] = (a, "");
            resources.Add($"<asset id=\"{a}\" name=\"{m.Name}\" start=\"0s\" duration=\"{(long)m.Length}/1000s\" hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\"><media-rep kind=\"original-media\" src=\"{Url(m.Path)}\"/></asset>");
        }
        string Clip(Placed p, int? lane, bool sound)
        {
            var (asset, format) = refs[p.Item.Path];
            return $"<asset-clip ref=\"{asset}\"{(lane == null ? "" : $" lane=\"{lane}\"")} offset=\"{T(p.Start)}\" name=\"{Escape(p.Item.Name)}\" start=\"0s\" duration=\"{T(p.Length)}\"{(format == "" ? "" : $" format=\"{format}\"")} tcFormat=\"NDF\" audioRole=\"{(sound ? "music" : "dialogue")}\"/>";
        }
        var total = Frames;
        var marks = string.Join("\n", Markers.Select(k => $"<marker start=\"{T(Math.Min(total - 1, (int)(k.At * Fps / 1000)))}\" duration=\"{T(1)}\" value=\"{Escape(k.Text)}\"/>"));
        string story;
        if (multicam)
        {
            List<string> angles = [];
            foreach (var (n, track) in MasterTrack("DJ recording").Concat(Tracks).Index())
            {
                var at = 0;
                List<string> parts = [];
                foreach (var p in Place(track))
                {
                    if (p.Start > at) parts.Add($"<gap name=\"Gap\" offset=\"{T(at)}\" start=\"0s\" duration=\"{T(p.Start - at)}\"/>");
                    parts.Add(Clip(p, null, p.Item == Master));
                    at = p.Start + p.Length;
                }
                angles.Add($"<mc-angle name=\"{Escape(track.Name)}\" angleID=\"A{n}\">\n{string.Join("\n", parts)}\n</mc-angle>");
            }
            var media = Id();
            resources.Add($"<media id=\"{media}\" name=\"{Escape(Name)}\"><multicam format=\"{sequence}\" tcStart=\"0s\" tcFormat=\"NDF\">\n{string.Join("\n", angles)}\n</multicam></media>");
            var sources = Master == null ? "<mc-source angleID=\"A0\" srcEnable=\"all\"/>" : "<mc-source angleID=\"A0\" srcEnable=\"audio\"/><mc-source angleID=\"A1\" srcEnable=\"video\"/>";
            story = $"<mc-clip ref=\"{media}\" offset=\"0s\" name=\"{Escape(Name)}\" start=\"0s\" duration=\"{T(total)}\">{sources}\n{marks}</mc-clip>";
        }
        else
        {
            var parts = Tracks.SelectMany((t, n) => Place(t).Select(p => Clip(p, n + 1, false))).Concat(MasterTrack("").SelectMany(Place).Select(p => Clip(p, -1, true)));
            story = $"<gap name=\"Gap\" offset=\"0s\" start=\"0s\" duration=\"{T(total)}\">\n{string.Join("\n", parts)}\n{marks}</gap>";
        }
        return $"""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE fcpxml>
            <fcpxml version="1.10">
            <resources>
            {string.Join("\n", formats.Select(f => $"<format id=\"{f.Id}\" {f.Body}").Concat(resources))}
            </resources>
            <library><event name="{Escape(Name)}"><project name="{Escape(Name)}"><sequence format="{sequence}" duration="{T(total)}" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k"><spine>
            {story}
            </spine></sequence></project></event></library>
            </fcpxml>

            """;
    }

    // ---- Final Cut Pro 7 XML, the format Premiere Pro imports ----

    public string Premiere()
    {
        HashSet<string> known = [];
        var n = 0;
        static string Rate(int f) => $"<rate><timebase>{f}</timebase><ntsc>FALSE</ntsc></rate>";
        string FileOf(Item i)
        {
            var id = "file-" + Protocol.Sha256(Encoding.UTF8.GetBytes(i.Path))[..12];
            if (!known.Add(id)) return $"<file id=\"{id}\"/>";
            var url = Url(i.Path);
            // Premiere writes local paths as file://localhost/C%3a/…
            if (url.StartsWith("file:///")) { url = "file://localhost/" + url[8..]; if (url.Length > 18 && url[18] == ':') url = url[..18] + "%3a" + url[19..]; }
            return $"<file id=\"{id}\"><name>{Escape(i.Path[(i.Path.LastIndexOfAny(['/', '\\']) + 1)..])}</name><pathurl>{url}</pathurl>{Rate(i.Fps)}<duration>{Length(i.Length, i.Fps)}</duration><media>"
                + (i.Width > 0 ? $"<video><samplecharacteristics><width>{i.Width}</width><height>{i.Height}</height></samplecharacteristics></video>" : "") + (i.Audio ? $"<audio><channelcount>{(i.Width > 0 ? 1 : 2)}</channelcount></audio>" : "") + "</media></file>";
        }
        string Items(Track t, string kind) => string.Join("\n", Place(t).Select(p =>
            $"<clipitem id=\"clip-{++n}\"><name>{Escape(p.Item.Name)}</name><duration>{p.Length}</duration>{Rate(Fps)}<start>{p.Start}</start><end>{p.Start + p.Length}</end><in>0</in><out>{p.Length}</out>{FileOf(p.Item)}<sourcetrack><mediatype>{kind}</mediatype><trackindex>1</trackindex></sourcetrack></clipitem>"));
        var video = string.Join("\n", Tracks.Select(t => $"<track>\n{Items(t, "video")}\n</track>"));
        var sound = MasterTrack("").Concat(Tracks.Select(t => new Track(t.Name, [.. t.Items.Where(i => i.Audio)])).Where(t => t.Items.Count > 0)).ToList();
        // The microphones are there for reference; only the DJ recording is heard.
        var audio = string.Join("\n", sound.Select((t, i) => $"<track>{(Master != null && i > 0 ? "<enabled>FALSE</enabled>" : "")}\n{Items(t, "audio")}\n</track>"));
        var marks = string.Join("\n", Markers.Select(k => $"<marker><name>{Escape(k.Text)}</name><in>{(int)(k.At * Fps / 1000)}</in><out>-1</out></marker>"));
        return $"""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE xmeml>
            <xmeml version="5">
            <sequence id="sequence-1"><name>{Escape(Name)}</name><duration>{Frames}</duration>{Rate(Fps)}
            <media><video><format><samplecharacteristics>{Rate(Fps)}<width>{Width}</width><height>{Height}</height><pixelaspectratio>square</pixelaspectratio></samplecharacteristics></format>
            {video}
            </video><audio>
            {audio}
            </audio></media>
            {marks}
            </sequence>
            </xmeml>

            """;
    }
}

public sealed partial class Studio
{
    /// <summary>Writes timeline files that point at the verified copies. The footage itself is not touched and older exports are kept.
    /// <paramref name="cut"/> writes a piece of the DJ recording (start and length in milliseconds) to a new file; it is used once an angle is lined up.</summary>
    public async Task<(string Message, string? Folder)> ExportForEditorsAsync(SessionRecord s, (string Path, double Length)? master, Action<double, double, string>? cut = null)
    {
        var mine = Transfers.Where(t => t.SessionId == s.Id).ToList();
        try
        {
            var files = mine.Where(t => t.State == TransferState.Verified && File.Exists(t.Path)).ToDictionary(t => t.Clip.ClipId, t => t.Path!);
            if (EditTimeline.Create(s, files, master) is not { } line) return ("No copied footage can be reached. Copy the clips first and connect the drive.", null);
            var folder = Destination.Resolve(s.Folder, "exports", $"{DateTime.Now:yyyy-MM-dd_HHmmss}");
            Directory.CreateDirectory(folder);
            var matched = s.Cameras.Any(c => c.AudioOffsetMs != null && ClipInfo.From(c.Manifest).Any(k => files.ContainsKey(k.ClipId)));
            var isCut = false;
            if (cut != null && matched && line.Overlap() is { } part)
            {
                var piece = Path.Combine(folder, "dj-recording-cut.wav");
                try { await Task.Run(() => cut(part.From, part.Length, piece)); line.Use(piece, part); isCut = true; }
                catch (Exception e) when (e is not OutOfMemoryException) { Log($"The DJ recording was not cut: {e.Message}"); File.Delete(piece); }
            }
            foreach (var (name, text) in new[] { ("resolve-timeline.fcpxml", line.Fcpxml(false)), ("final-cut-multicam.fcpxml", line.Fcpxml(true)), ("premiere.xml", line.Premiere()) })
                await File.WriteAllTextAsync(Path.Combine(folder, name), text);
            var left = mine.Count - files.Count;
            return ("Files for DaVinci Resolve, Final Cut Pro and Premiere Pro are ready." + (left > 0 ? $" {left} clips are not copied yet and are missing from them." : "") + (master == null ? " There is no DJ recording in them." : isCut ? " The DJ recording is lined up and cut to the footage." : !matched ? " The DJ recording could not be lined up with any camera, so it lies at the start, uncut." : " The DJ recording is not cut."), folder);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException) { return ($"The files could not be written: {e.Message}", null); }
    }
}
