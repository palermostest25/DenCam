namespace DenCam.Core;

/// <summary>What is left to do after a set, so that nobody has to wait or click: once its footage is verified on the drive, every camera's files
/// become one, the clean sound is fetched and cut to the same length, and after the evening the edit files are written.
/// Never while anything records.</summary>
public sealed partial class Studio
{
    /// <summary>Files that could not be made or read, so that they are not tried again every few seconds.</summary>
    sealed class Marks
    {
        readonly HashSet<string> all = [];
        public bool Add(string s) { lock (all) return all.Add(s); }
        public bool Contains(string s) { lock (all) return all.Contains(s); }
        public void Clear() { lock (all) all.Clear(); }
    }
    readonly Marks givenUp = new();
    int finishing;

    /// <summary>Something is being made from finished footage.</summary>
    public bool Finishing => Volatile.Read(ref finishing) != 0;
    /// <summary>What is being made right now, in words. Null when nothing is.</summary>
    public string? Making { get; private set; }
    /// <summary>Told once when an evening is complete on the drive: title and text.</summary>
    public event Action<string, string>? Finished;

    static bool Ended(SessionCamera c) => c.Manifest.Str("state") is "COMPLETE" or "INTERRUPTED";
    Transfer? TransferOf(ClipInfo k) { lock (gate) return transfers.GetValueOrDefault(k.ClipId); }
    bool Safe(ClipInfo k) => TransferOf(k)?.State == TransferState.Verified;

    /// <summary>Everything this phone recorded in the set is on the drive. One that never reported its end keeps this false.</summary>
    bool Arrived(SetGroup g, string deviceId) => g.Entries(deviceId) is { Count: > 0 } e && e.All(x => Ended(x.Camera) && x.Camera.Clips.All(Safe));
    public bool Complete(SetGroup g) => !g.Active && g.Cameras.All(c => Arrived(g, c.DeviceId));
    public bool Complete(EventRecord e) => Sets(e) is { Count: > 0 } s && s.All(Complete);

    async Task FinishLoop()
    {
        try
        {
            while (true)
            {
                await Task.Delay(3000, stopping.Token);
                try
                {
                    CloseForgotten();
                    if (Settings.FinishAutomatically) while (!stopping.IsCancellationRequested && await Task.Run(FinishOnceAsync)) { }
                }
                catch (Exception e) when (e is not OperationCanceledException) { Log($"Making the finished files failed: {e.GetType().Name} {e.Message}"); await Task.Delay(30_000, stopping.Token); }
            }
        }
        catch (OperationCanceledException) { }
    }

    /// <summary>Does the next thing there is to do. True when something was done.</summary>
    public async Task<bool> FinishOnceAsync()
    {
        if (RecordingNow || Destination.Check().Status != DestinationStatus.Ready || Interlocked.CompareExchange(ref finishing, 1, 0) != 0) return false;
        try
        {
            foreach (var e in Events.Take(20))
            {
                if (e.Closed is { } closed && DateTimeOffset.UtcNow - closed > TimeSpan.FromDays(7)) continue;
                var all = Sets(e);
                foreach (var g in all.Where(g => !g.Active))
                {
                    if (RecordingNow) return false;
                    if (await WorkOn(g)) return true;
                }
                if (e.Closed != null && all.Count > 0 && await Conclude(e)) return true;
            }
            return false;
        }
        finally { Making = null; Interlocked.Exchange(ref finishing, 0); }
    }

    async Task<bool> WorkOn(SetGroup g)
    {
        // Footage first: a phone that is still sending has the drive for itself.
        if (await FetchSound(g)) return true;
        if (g.Cameras.Any(c => !Arrived(g, c.DeviceId) && Find(c.DeviceId) is { Connected: true })) return false;
        var here = g.Cameras.Where(c => Arrived(g, c.DeviceId) && g.Entries(c.DeviceId).Any(e => e.Camera.Clips.Count > 0)).ToList();
        if (here.Count == 0) return false;
        if (g.First.Listened != here.Count)
        {
            Listen(g, here);
            Update(g.First, r => r.Listened = here.Count);
        }
        if (RecordingNow) return false;
        if (g.First.ZeroMs == null) { FreezeStart(g); return true; }
        if (Settings.JoinFiles) foreach (var c in here) if (JoinOne(g, c)) return true;
        if (RecordingNow) return false;
        return SearchSound(g) || CutSound(g);
    }

    // ---- where everything begins ----

    sealed record Part(string Path, ClipInfo Clip, double OffsetMs);

    /// <summary>When a camera's first picture was taken, from the common start of the set. What the phones heard goes before the clocks.</summary>
    static double OffsetOf(SessionCamera c) => (c.HeardOffsetMs ?? c.StartOffsetMs ?? 0) + c.ManualOffsetMs;

    List<Part> Parts(SetGroup g, string deviceId) =>
        [.. g.Entries(deviceId).SelectMany(e => e.Camera.Clips.Select(k => (Clip: k, Transfer: TransferOf(k), Start: OffsetOf(e.Camera))))
            .Where(x => x.Transfer is { State: TransferState.Verified, Path: not null }).OrderBy(x => x.Start + x.Clip.StartPtsUs / 1000.0).Select(x => new Part(x.Transfer!.Path!, x.Clip, x.Start))];

    /// <summary>The finished files begin a little before the first camera, so that none has to lose a picture. Fixed once, for files that are made later too.</summary>
    void FreezeStart(SetGroup g)
    {
        var starts = g.Cameras.Select(c => g.Entries(c.DeviceId)[0].Camera).Select(e => e.HeardOffsetMs != null || e.StartOffsetMs == null || Arrived(g, e.DeviceId) ? OffsetOf(e) : OffsetOf(e) - Math.Max(50, 2 * (e.ClockUncertaintyMs ?? 0)));
        Update(g.First, r => r.ZeroMs = Math.Round(starts.DefaultIfEmpty().Min(), MidpointRounding.AwayFromZero));
    }

    static bool Unreadable(Exception e) => e is ProtocolException or IOException or InvalidOperationException or UnauthorizedAccessException or System.Runtime.InteropServices.ExternalException or NotSupportedException or FormatException or ArgumentException;

    /// <summary>Compares what the phones heard. Their clocks are only as exact as the Wi-Fi was quick; the music in the room is the same for all.</summary>
    void Listen(SetGroup g, List<SessionCamera> here)
    {
        if (Reader is not { } reader) return;
        List<(SessionRecord Session, SessionCamera Camera, List<string> Files, List<double> Starts, double Lead, double Doubt)> ears = [];
        foreach (var s in g.Sessions)
            foreach (var c in s.Cameras.Where(c => here.Any(h => h.DeviceId == c.DeviceId)))
            {
                var heard = c.Clips.Where(k => k.AudioCodec != null).ToList();
                var files = heard.Select(k => TransferOf(k)?.Path).OfType<string>().ToList();
                if (files.Count > 0 && files.Count == heard.Count) ears.Add((s, c, files, [.. heard.Select(k => k.StartPtsUs / 1e6)], heard[0].StartPtsUs / 1e6, c.ClockUncertaintyMs ?? 500));
            }
        var first = ears.FirstOrDefault(e => e.Camera.HeardOffsetMs != null);
        if (first.Camera == null) first = ears.Where(e => e.Camera.StartOffsetMs != null).OrderBy(e => e.Doubt).FirstOrDefault();
        if (ears.Count < 2 || first.Camera == null) return;
        Making = $"Comparing what the phones heard in {Title(g)}";
        var start = first.Camera.HeardOffsetMs ?? first.Camera.StartOffsetMs!.Value;
        (float[] Sound, double After) master;
        try { master = SoundFile.HeadOf(reader, first.Files, first.Starts); } catch (Exception e) when (Unreadable(e)) { return; }
        void Store(SessionRecord s, SessionCamera c, double v) => Update(s, _ => c.HeardOffsetMs = Math.Round(v, 1));
        foreach (var e in ears.Where(e => e.Camera.HeardOffsetMs == null && e.Camera != first.Camera))
        {
            double? near = e.Camera.StartOffsetMs is { } clock ? (clock - start) / 1000 + e.Lead - first.Lead : null, found = null;
            if (near is null or < SoundFile.Head - 20)
                try
                {
                    var (sound, after) = SoundFile.HeadOf(reader, e.Files, e.Starts);
                    if (AudioAlign.Find(master.Sound, sound, near + after - master.After, 0.15 + 4 * (e.Doubt + first.Doubt) / 1000) is { } m && m.Confidence >= AudioAlign.MinimumConfidence)
                        found = start + (m.OffsetSeconds + first.Lead + master.After - e.Lead - after) * 1000;
                }
                catch (Exception x) when (Unreadable(x)) { }
            if (found is not { } v) { Log($"{e.Camera.Name} is placed by its clock; the sound did not match clearly"); continue; }
            if (first.Camera.HeardOffsetMs == null) Store(first.Session, first.Camera, start);
            Store(e.Session, e.Camera, v);
            Log($"{e.Camera.Name} heard the same sound{(e.Camera.StartOffsetMs is { } said ? string.Create(System.Globalization.CultureInfo.InvariantCulture, $", {v - said:+0;-0;+0} ms from what the clocks said") : "")}");
        }
    }

    // ---- one file per camera ----

    bool JoinOne(SetGroup g, SessionCamera c)
    {
        var (e, zero) = (g.Event, g.First.ZeroMs ?? 0);
        var done = (g.First.Made ?? []).SelectMany(m => m.Clips).ToHashSet();
        // A camera that changed its picture size or codec in the middle gets one file for each.
        foreach (var lot in Parts(g, c.DeviceId).Where(p => !done.Contains(p.Clip.ClipId)).GroupBy(p => (p.Clip.Width, p.Clip.Height, p.Clip.Rotation, p.Clip.Codec)).Select(x => x.ToList()).ToList())
        {
            var key = $"join|{g.Id}|{string.Concat(lot.Select(p => p.Clip.ClipId))}";
            if (givenUp.Contains(key)) continue;
            var pieces = lot.Select(p => new Joiner.Piece(p.Path, (long)Math.Round((p.OffsetMs - zero) * 1000) + p.Clip.StartPtsUs, p.Clip.DurationMs * 1000)).ToList();
            var name = FileNames.File(Settings.NamePattern, e.Name, Title(g), c.Name, g.First.Started);
            Making = $"Making {name}.mp4";
            try
            {
                if (Destination.Check(lot.Sum(p => p.Clip.Bytes) + 50_000_000).Status != DestinationStatus.Ready) throw new ProtocolException("There is not enough room on the drive, or it is not connected", "SPACE");
                var dir = Directory.CreateDirectory(Destination.Resolve(e.Folder)).FullName;
                var file = FileNames.Free(name, ".mp4", f => File.Exists(Path.Combine(dir, f)));
                var r = Joiner.Join(pieces, Path.Combine(dir, file), 0, g.First.Started, stopping.Token);
                var k = lot[0].Clip;
                var turned = k.Rotation % 180 != 0;
                Update(g.First, s => s.Made = [.. s.Made ?? [], new(c.DeviceId, c.Name, file, r.DurationUs / 1000.0) { Width = turned ? k.Height : k.Width, Height = turned ? k.Width : k.Height, Fps = k.Fps, Range = k.DynamicRange, Audio = lot.Any(p => p.Clip.AudioCodec != null), Clips = [.. lot.Select(p => p.Clip.ClipId)] }]);
                WriteSessionFile(g.First);
                Fits(e);
                Log($"Made {file} from {lot.Count} files, {r.Frames} pictures");
                if (!Settings.KeepPieces) Clear(lot, Path.Combine(dir, file));
                return true;
            }
            catch (ProtocolException x) when (x.Code == "STOPPED") { return false; }
            catch (Exception x) when (Unreadable(x))
            {
                if (Interrupted(x, e, name + ".mp4", lot.Sum(p => p.Clip.Bytes))) return false;
                givenUp.Add(key);
                Log($"{name}.mp4 was not made: {x.Message}. The separate files are complete.");
                Update(e, v => v.Note = $"{name}.mp4 could not be made: {x.Message.TrimEnd('.')}. The separate files in \"Original files\" are complete.");
            }
        }
        return false;
    }

    /// <summary>The drive was pulled out or is full. That is not the file's fault, so it is made later, and the screen says what is missing.</summary>
    bool Interrupted(Exception x, EventRecord e, string file, long bytes)
    {
        if (Destination.Check().Status != DestinationStatus.Ready) return true;
        if (x is not ProtocolException { Code: "SPACE" }) return false;
        var note = $"{file} {NoRoom} Free {bytes / 1_000_000_000 + 2} GB there, and it is made by itself. The separate files are complete.";
        if (e.Note != note) Update(e, v => v.Note = note);
        return true;
    }
    const string NoRoom = "does not fit on the drive.";
    void Fits(EventRecord e) { if (e.Note?.Contains(NoRoom) == true) Update(e, v => v.Note = null); }

    /// <summary>Removes the separate files of a finished one, only when asked for in Settings. The finished file was read back and holds every picture.</summary>
    void Clear(List<Part> lot, string whole)
    {
        foreach (var p in lot)
        {
            if (TransferOf(p.Clip) is not { } t || t.Path != p.Path || !File.Exists(whole)) continue;
            try { File.Delete(p.Path); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { continue; }
            t.Path = whole;
            Set(t, t.State, t.Detail);
        }
    }
    /// <summary>Whether this clip is part of a finished file that was read back and checked.</summary>
    bool Joined(Transfer t) => Sessions.All.Any(s => s.Made?.Any(m => m.Clips.Contains(t.Clip.ClipId)) == true);

    // ---- clean sound ----

    sealed record Hit(double StartMs, double? Drift);
    sealed record Ear(List<string> Head, List<double>? Starts, double Lead, double Offset, string? Tail, double Skip, double TailAt);

    /// <summary>Finds the set in a recording by what the phones heard. <paramref name="near"/> is the expected place of the common start, in milliseconds.</summary>
    Hit? Place(string path, SetGroup g, double? near)
    {
        if (Reader is not { } reader) return null;
        List<Ear> ears = [];
        foreach (var c in g.Sessions.SelectMany(s => s.Cameras))
        {
            var k = c.Clips.Where(x => x.AudioCodec != null && Safe(x)).ToList();
            var files = k.Select(x => TransferOf(x)?.Path).OfType<string>().ToList();
            if (k.Count == 0 || files.Count != k.Count) continue;
            var (a, z) = (k[0], k.LastOrDefault(x => x.DurationMs > 30_000) ?? k[^1]);
            // The separate files may have been removed after joining. Then the finished file says the same, counted from its own beginning.
            if (g.First.Made?.FirstOrDefault(m => m.Clips.Contains(a.ClipId)) is { } made && Path.GetFileName(files[0]) == made.File)
            {
                var skip = made.LengthMs / 1000 - SoundFile.Head;
                ears.Add(new([files[0]], null, 0, g.First.ZeroMs ?? 0, skip > 600 ? files[0] : null, skip, skip * 1000));
            }
            else ears.Add(new(files, [.. k.Select(x => x.StartPtsUs / 1e6)], a.StartPtsUs / 1000.0, OffsetOf(c), z.StartPtsUs - a.StartPtsUs > 600_000_000 ? TransferOf(z)?.Path : null, 0, z.StartPtsUs / 1000.0));
        }
        if (ears.Count == 0) return null;
        float[] master;
        try { master = SoundFile.Envelope(reader, path); } catch (Exception e) when (Unreadable(e)) { return null; }
        List<double> starts = [], drifts = [];
        foreach (var e in ears.Take(4))
            try
            {
                var (sound, after) = SoundFile.HeadOf(reader, e.Head, e.Starts);
                if (AudioAlign.Find(master, sound, (near + e.Offset + e.Lead) / 1000 + after, 4) is not { } m || m.Confidence < AudioAlign.MinimumConfidence) continue;
                var start = (m.OffsetSeconds - after) * 1000 - e.Offset - e.Lead;
                starts.Add(start);
                if (e.Tail is not { } tail) continue;
                var (end, later) = e.Skip > 0 ? (SoundFile.Envelope(reader, tail, e.Skip, SoundFile.Head), 0) : SoundFile.HeadOf(reader, [tail]);
                var guess = (start + e.Offset + e.TailAt) / 1000 + later;
                if (AudioAlign.Find(master, end, guess, 1) is { } y && y.Confidence >= AudioAlign.MinimumConfidence) drifts.Add((y.OffsetSeconds - guess) * 1000 / (e.TailAt - e.Lead));
            }
            catch (Exception x) when (Unreadable(x)) { }
        static double? Middle(List<double> v) => v.Count == 0 ? null : v.Order().ElementAt(v.Count / 2);
        return Middle(starts) is { } s0 ? new(Math.Round(s0, 1), Middle(drifts)) : null;
    }

    /// <summary>How long the finished files of a set are: as long as the camera that recorded longest.</summary>
    double LengthOf(SetGroup g) => g.Cameras.SelectMany(c => g.Entries(c.DeviceId)).SelectMany(e => e.Camera.Clips.Select(k => OffsetOf(e.Camera) - (g.First.ZeroMs ?? 0) + k.StartPtsUs / 1000.0 + k.DurationMs)).DefaultIfEmpty().Max();

    bool CutSound(SetGroup g)
    {
        if (Reader is not { } reader) return false;
        foreach (var s in g.Sessions)
            for (var i = 0; i < (s.Sounds?.Count ?? 0); i++)
            {
                if (s.Sounds?.ElementAtOrDefault(i) is not { } part) break;
                var (p, key) = (part, $"cut|{s.Id}|{i}");
                if (p.Made != null || p.Path == null || givenUp.Contains(key)) continue;
                var source = Destination.Resolve(p.Path);
                Making = $"Lining up the sound of {Title(g)}";
                if (p.StartMs == null)
                {
                    double? guess = p.Take is { } t && (g.First.StartClock ?? s.StartClock) is { } clock ? clock - t.Clock : null;
                    if (Place(source, g, guess) is { } hit) p = p with { StartMs = hit.StartMs, Drift = hit.Drift, Heard = true };
                    else if (p.Take == null && p.Clip != null)
                    {
                        givenUp.Add(key);
                        SetSound(s, part, x => x with { Note = "Audacity was stopped for a while during this set. A later part of its recording is in Original files, but the phones did not hear it clearly." });
                        continue;
                    }
                    else if (guess is { } v) p = p with { StartMs = Math.Round(v), Heard = false, Note = "The phones did not hear the clean sound clearly. It is placed by the clock; check it in your editor." };
                    else p = p with { StartMs = 0, Heard = false, Note = "The phones did not hear the clean sound, so it lies at the start. Move it by hand." };
                    SetSound(s, part, _ => p);
                }
                double total = LengthOf(g) / 1000, from = (p.StartMs!.Value + (g.First.ZeroMs ?? 0)) / 1000;
                // A part of the evening's recording that lies outside this set.
                if (p.Clip is { } c && (from > c.End - c.Start || from + total < 0)) { SetSounds(s, all => all.Where(x => !Same(x, part))); return true; }
                if (total <= 0) continue;
                var name = FileNames.File(Settings.NamePattern, g.Event.Name, Title(g), "Audio", g.First.Started);
                Making = $"Making {name}.wav";
                string? temp = null;
                try
                {
                    if (Destination.Check((long)(total * 600_000)).Status != DestinationStatus.Ready) throw new ProtocolException("There is not enough room on the drive, or it is not connected", "SPACE");
                    var dir = Directory.CreateDirectory(Destination.Resolve(g.Event.Folder)).FullName;
                    var file = FileNames.Free(name, ".wav", f => File.Exists(Path.Combine(dir, f)));
                    temp = Path.Combine(dir, $".{file}.part");
                    var r = SoundFile.Cut(reader, source, from, total, p.Drift ?? 0, temp);
                    File.Move(temp, Path.Combine(dir, file), false);
                    p = p with { Made = new(null, "Audio", file, total * 1000) };
                    if (r.Peak < 0.001) p = p with { Note = "The clean sound is silent. Check the recording device in Audacity. The phones' own sound is complete." };
                    else if (r.Covered < total - 5) p = p with { Note = (p.Note == null ? "" : p.Note + " ") + $"The clean sound covers {(int)(r.Covered / 60)} min {(int)r.Covered % 60} s of this set; the rest is silent." };
                    SetSound(s, part, _ => p);
                    WriteSessionFile(s);
                    Fits(g.Event);
                    Log($"Made {file}{(p.Heard == true ? ", lined up by ear" : "")}");
                    return true;
                }
                catch (Exception e) when (Unreadable(e))
                {
                    if (temp != null) TryDelete(temp);
                    if (Interrupted(e, g.Event, name + ".wav", (long)(total * 600_000))) return false;
                    givenUp.Add(key);
                    var why = $"{name}.wav could not be made: {e.Message.TrimEnd('.')}.";
                    Log(why);
                    SetSound(s, part, x => x with { Note = why });
                }
            }
        return false;
    }

    // ---- the evening as a whole ----

    static IEnumerable<SetSound> SoundsOf(SetGroup g) => g.Sessions.SelectMany(s => s.Sounds ?? []);

    async Task<bool> Conclude(EventRecord e)
    {
        var all = Sets(e);
        var mine = all.SelectMany(g => g.Sessions).Select(s => s.Id).ToHashSet();
        var key = $"{Transfers.Count(t => t.State == TransferState.Verified && mine.Contains(t.SessionId))}|{string.Join("|", all.SelectMany(g => g.Sessions).SelectMany(s => (s.Made ?? []).Select(m => m.File).Concat((s.Sounds ?? []).Select(p => p.Made?.File).OfType<string>())))}";
        if (Settings.EditFiles && e.Edited != key && all.Any(g => g.Cameras.Any(c => Arrived(g, c.DeviceId) && c.Clips.Count > 0)) && givenUp.Add($"edit|{e.Id}|{key}"))
        {
            Making = "Writing the files for your editor";
            if ((await WriteEditFilesAsync(e)).Folder != null) Update(e, x => (x.Edited, x.Note) = (key, null));
            return true;
        }
        if (e.Told || !Complete(e)) return false;
        Update(e, x => x.Told = true);
        Log($"\"{e.Name}\" is complete");
        Finished?.Invoke("You can pack up", $"\"{e.Name}\": {Status(e)}");
        return true;
    }

    /// <summary>Deletes from every connected phone what is verified here. The drive has to be connected, so that the copy can be seen.</summary>
    public async Task<string> FreePhonesAsync(EventRecord e)
    {
        List<string> lines = [];
        foreach (var c in Cameras.Where(c => c.Connected))
        {
            var mine = Sets(e).SelectMany(g => g.Sessions).Where(s => s.Cameras.Any(x => x.DeviceId == c.Id)).ToList();
            List<string> bad = [];
            foreach (var s in mine.Where(s => c.Manifests.GetValueOrDefault(s.Id) is not { } m || m.Arr("clips").Count > 0))
                if (await DeleteVerifiedAsync(c, s) is { Ok: false } r) bad.Add($"{c.Name}: {r.Message ?? "no answer"}");
            if (bad.Count > 0) lines.AddRange(bad); else if (mine.Count > 0) lines.Add($"{c.Name}: done");
        }
        return lines.Count == 0 ? "No phone of this event is connected." : string.Join("\n", lines);
    }

    /// <summary>Makes the finished files of an evening once more, for example with other names. The old ones stay until you delete them.</summary>
    public void MakeAgain(EventRecord e)
    {
        foreach (var s in Sets(e).SelectMany(g => g.Sessions)) Update(s, r => (r.Made, r.ZeroMs, r.Sounds) = (null, null, r.Sounds == null ? null : [.. r.Sounds.Select(p => p with { Made = null })]));
        givenUp.Clear();
        Update(e, x => (x.Edited, x.Note) = (null, null));
    }
    /// <summary>Possible as long as the separate files are still there.</summary>
    public bool CanMakeAgain(EventRecord e)
    {
        var s = Sets(e).SelectMany(g => g.Sessions).ToList();
        if (s.Count == 0 || s.Any(x => x.Active)) return false;
        var whole = s.SelectMany(x => x.Made ?? []).ToList();
        lock (gate) return whole.All(m => m.Clips.All(id => transfers.GetValueOrDefault(id)?.Path is { } p && Path.GetFileName(p) != m.File));
    }

    /// <summary>One or two sentences about the sound and the finished files.</summary>
    public string Status(EventRecord e)
    {
        var all = Sets(e);
        var parts = all.SelectMany(SoundsOf).ToList();
        var files = all.SelectMany(g => g.Sessions).Sum(s => s.Made?.Count ?? 0) + parts.Count(p => p.Made != null);
        List<string> text = [Complete(e) ? "All footage is on the drive and checked." : "Not all footage is here yet."];
        if (files > 0) text.Add($"{files} finished files are in the folder.");
        if (Settings.SoundSource != "off")
        {
            var silent = all.Where(g => !SoundsOf(g).Any(p => p.Made != null)).ToList();
            if (silent.Count == 0) text.Add("The clean sound is cut to every set.");
            else if (Settings.SoundSource == "audacity")
            {
                var without = silent.Where(g => !SoundsOf(g).Any()).Select(Title).ToList();
                if (without.Count > 0) text.Add($"Audacity did not record {string.Join(", ", without)}. The phones' own sound is complete.");
            }
            else text.Add($"No clean sound yet for {string.Join(", ", silent.Select(Title))}. Save or export it into the folder you chose, and it is added.");
        }
        text.AddRange(parts.Select(p => p.Note).OfType<string>().Distinct().Order(StringComparer.Ordinal));
        if (e.Note is { } n) text.Add(n);
        return string.Join(" ", text);
    }

    EventRecord? Latest => Events.FirstOrDefault(e => Sets(e).Count > 0);
    /// <summary>Everything of the latest evening is verified on the drive. The phones are no longer needed, even while files are still being made.</summary>
    public bool FootageHere => Latest is { } e && Complete(e);

    /// <summary>Whether the phones can be packed away, in words, during a break and after the evening. Null during a recording and a day later.</summary>
    public (string Text, bool Done)? PackUp
    {
        get
        {
            if (RecordingNow || Latest is not { } e || e.Closed is { } closed && DateTimeOffset.UtcNow - closed > TimeSpan.FromDays(1)) return null;
            if (Complete(e)) return Making is { } m ? ($"All footage is on the drive and checked. Keep this computer on and the drive connected: {char.ToLowerInvariant(m[0])}{m[1..]}.", false) : (Status(e), true);
            var (all, pause) = (Sets(e), e.Closed == null);
            var mine = all.SelectMany(g => g.Sessions).Select(s => s.Id).ToHashSet();
            var open = Transfers.Where(t => mine.Contains(t.SessionId) && t.State != TransferState.Verified).ToList();
            var away = all.SelectMany(g => g.Cameras.Where(c => !Arrived(g, c.DeviceId) && Find(c.DeviceId) is not { Connected: true })).Select(c => c.Name).Distinct().ToList();
            if (away.Count > 0) return ($"Not everything is here yet. {(pause ? "Not connected right now:" : "Bring back")} {string.Join(", ", away)}{(pause ? "." : " with DenCam open.")}", false);
            double left = open.Sum(t => t.Clip.Bytes - t.Received), rate = open.Sum(t => t.BytesPerSecond);
            return ($"{(pause ? "Copying" : "Leave the phones on")}: {Math.Max(1, open.Count)} files still to copy.{(rate > 0 ? $" About {Math.Max(1, (int)Math.Ceiling(left / rate / 60))} min." : "")}{(pause ? " You can go on at any time." : "")}", false);
        }
    }
}
