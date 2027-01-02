using System.Text;

namespace DenCam.Core;

/// <summary>The evening as an editor sees it: one track per camera, the clean sound, and markers. All times are milliseconds from the start of the timeline.</summary>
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
    public List<Item> Masters { get; private set; } = [];
    public List<(double At, string Text)> Markers { get; private set; } = [];

    public sealed record SetPlan(string Title, double Length, List<Track> Tracks, List<Item> Sounds, List<(double At, string Text)> Markers);

    /// <summary>A whole evening: its sets one after another, each on a full second. Finished files all begin with their set; separate files lie where they were recorded.</summary>
    public static EditTimeline? Create(string name, IReadOnlyList<SetPlan> sets)
    {
        var all = sets.SelectMany(s => s.Tracks).SelectMany(t => t.Items).ToList();
        if (all.Count == 0) return null;
        var line = new EditTimeline { Name = name, Fps = all.GroupBy(i => i.Fps).OrderByDescending(g => g.Count()).ThenByDescending(g => g.Key).First().Key, Width = all[0].Width, Height = all[0].Height };
        double at = 0;
        foreach (var s in sets)
        {
            Item Move(Item i) => i with { Start = i.Start + at };
            foreach (var t in s.Tracks.Where(t => t.Items.Count > 0))
                if (line.Tracks.FirstOrDefault(x => x.Name == t.Name) is { } known) known.Items.AddRange(t.Items.Select(Move)); else line.Tracks.Add(new(t.Name, [.. t.Items.Select(Move)]));
            line.Masters.AddRange(s.Sounds.Select(Move));
            if (sets.Count > 1) line.Markers.Add((at, s.Title));
            line.Markers.AddRange(s.Markers.Select(m => (m.At + at, m.Text)));
            at += Math.Ceiling(Math.Max(s.Length, 1000) / 1000) * 1000;
        }
        line.FromZero();
        return line;
    }

    /// <summary>An editor's timeline cannot begin before zero.</summary>
    void FromZero()
    {
        var first = Tracks.SelectMany(t => t.Items).Concat(Masters).Min(i => i.Start);
        Tracks = [.. Tracks.Select(t => new Track(t.Name, [.. t.Items.Select(i => i with { Start = i.Start - first })]))];
        Masters = [.. Masters.Select(i => i with { Start = i.Start - first })];
        Markers = [.. Markers.Select(k => (Math.Max(0, k.At - first), k.Text)).OrderBy(k => k.Item1)];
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
    IEnumerable<Track> MasterTrack(string name) => Masters.Count > 0 ? [new(name, Masters)] : [];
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
        foreach (var m in Masters)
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
            foreach (var (n, track) in MasterTrack("Clean sound").Concat(Tracks).Index())
            {
                var at = 0;
                List<string> parts = [];
                foreach (var p in Place(track))
                {
                    if (p.Start > at) parts.Add($"<gap name=\"Gap\" offset=\"{T(at)}\" start=\"0s\" duration=\"{T(p.Start - at)}\"/>");
                    parts.Add(Clip(p, null, p.Item.Width == 0));
                    at = p.Start + p.Length;
                }
                angles.Add($"<mc-angle name=\"{Escape(track.Name)}\" angleID=\"A{n}\">\n{string.Join("\n", parts)}\n</mc-angle>");
            }
            var media = Id();
            resources.Add($"<media id=\"{media}\" name=\"{Escape(Name)}\"><multicam format=\"{sequence}\" tcStart=\"0s\" tcFormat=\"NDF\">\n{string.Join("\n", angles)}\n</multicam></media>");
            var sources = Masters.Count == 0 ? "<mc-source angleID=\"A0\" srcEnable=\"all\"/>" : "<mc-source angleID=\"A0\" srcEnable=\"audio\"/><mc-source angleID=\"A1\" srcEnable=\"video\"/>";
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
        var audio = string.Join("\n", sound.Select((t, i) => $"<track>{(Masters.Count > 0 && i > 0 ? "<enabled>FALSE</enabled>" : "")}\n{Items(t, "audio")}\n</track>"));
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
    /// <summary>What the evening contains, set by set: the finished files where there are any, otherwise the separate ones.</summary>
    List<EditTimeline.SetPlan> Plans(EventRecord e)
    {
        List<EditTimeline.SetPlan> plans = [];
        string? There(string f) => Destination.Resolve(e.Folder, f) is var p && File.Exists(p) ? p : null;
        foreach (var g in Sets(e))
        {
            var zero = g.First.ZeroMs ?? 0;
            List<EditTimeline.Track> tracks = [];
            List<(double, string)> marks = [];
            foreach (var c in g.Cameras)
            {
                List<EditTimeline.Item> items = [];
                HashSet<string> used = [];
                foreach (var m in (g.First.Made ?? []).Where(m => m.DeviceId == c.DeviceId))
                {
                    if (There(m.File) is not { } path) continue;
                    used.UnionWith(m.Clips);
                    items.Add(new(path, c.Name, 0, m.LengthMs, m.Width, m.Height, m.Fps, m.Range, m.Audio));
                }
                foreach (var p in Parts(g, c.DeviceId))
                {
                    var (k, at, turned) = (p.Clip, p.OffsetMs - zero + p.Clip.StartPtsUs / 1000.0, p.Clip.Rotation % 180 != 0);
                    if (k.DurationMs <= 0 || k.Fps <= 0) continue;
                    if (k.GapBeforeUs > 1e6 / k.Fps) marks.Add((at, $"{c.Name}: {k.GapBeforeUs / 1000} ms missing here"));
                    if (!used.Contains(k.ClipId) && File.Exists(p.Path)) items.Add(new(p.Path, $"{c.Name} {k.Seq}", at, k.DurationMs, turned ? k.Height : k.Width, turned ? k.Width : k.Height, k.Fps, k.DynamicRange, k.AudioCodec != null));
                }
                // Two files that begin together, after a change of picture size, each need a track.
                var own = items.Where(i => i.Start == 0).ToList();
                tracks.Add(new(c.Name, [.. own.Take(1), .. items.Where(i => i.Start != 0)]));
                tracks.AddRange(own.Skip(1).Select((i, n) => new EditTimeline.Track($"{c.Name} ({n + 2})", [i])));
            }
            List<EditTimeline.Item> sounds = [.. SoundsOf(g).Select(p => p.Made).OfType<MadeFile>().Take(1).Where(m => There(m.File) != null).Select(m => new EditTimeline.Item(There(m.File)!, "Clean sound", 0, m.LengthMs, 0, 0, 30, null, true))];
            marks.AddRange(g.Sessions.SelectMany(s => s.Cues ?? []).Select(q => (q - zero, "Sync flash")));
            if (tracks.Any(t => t.Items.Count > 0)) plans.Add(new(Title(g), Math.Max(LengthOf(g), tracks.SelectMany(t => t.Items).Max(i => i.Start + i.Length)), tracks, sounds, marks));
        }
        return plans;
    }

    /// <summary>Writes timeline files that point at the finished files. The footage is not touched and older edit files are kept.</summary>
    public async Task<(string Message, string? Folder)> WriteEditFilesAsync(EventRecord e)
    {
        try
        {
            var all = Plans(e);
            if (EditTimeline.Create(e.Name, all) is not { } line) return ("No copied footage can be reached. Copy it first and connect the drive.", null);
            var folder = $"{e.Folder}/Edit files/{FileNames.Date(DateTimeOffset.Now, "yyyy-MM-dd HH.mm.ss")}";
            var path = Directory.CreateDirectory(Destination.Resolve(folder)).FullName;
            foreach (var (name, text) in new[] { ("DaVinci Resolve.fcpxml", line.Fcpxml(false)), ("Final Cut Pro.fcpxml", line.Fcpxml(true)), ("Premiere Pro.xml", line.Premiere()) })
                await File.WriteAllTextAsync(Path.Combine(path, name), text);
            Update(e, x => x.EditFolder = folder);
            var mine = Sets(e).SelectMany(g => g.Sessions).Select(s => s.Id).ToHashSet();
            var left = Transfers.Count(t => t.State != TransferState.Verified && mine.Contains(t.SessionId));
            var silent = all.Where(p => p.Sounds.Count == 0).Select(p => p.Title).ToList();
            return ("The files for DaVinci Resolve, Final Cut Pro and Premiere Pro are ready." + (left > 0 ? $" {left} clips are not copied yet and are missing from them." : "") + (silent.Count == 0 ? "" : $" Without clean sound: {string.Join(", ", silent)}."), path);
        }
        catch (Exception x) when (x is IOException or UnauthorizedAccessException or InvalidOperationException or ProtocolException) { return ($"The files could not be written: {x.Message}", null); }
    }
}
