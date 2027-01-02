namespace DenCam.Core;

/// <summary>What Audacity does for the running set.</summary>
public enum SoundStatus { Off, Starting, Recording, Problem }
public sealed record SoundState(SoundStatus Status, string Why = "")
{
    public static readonly SoundState Off = new(SoundStatus.Off), Starting = new(SoundStatus.Starting), Recording = new(SoundStatus.Recording);
}

/// <summary>Starts and stops Audacity together with the cameras. The cameras never wait for it, and whatever goes wrong here is an alert, not a stop.</summary>
public sealed partial class Studio
{
    public SoundState Sound { get; private set; } = SoundState.Off;
    public AudacityLink Audacity { get; set; } = new();
    /// <summary>What decodes recordings on this computer. Null where nothing can.</summary>
    public ISoundReader? Reader { get; set; }
    internal Task SoundWork = Task.CompletedTask;
    internal long SoundCheckedAt, SoundTriedAt = -1_000_000;
    /// <summary>Studio started the recording that runs in Audacity now.</summary>
    volatile bool soundOurs;
    readonly Lock soundGate = new();

    /// <summary>What Studio started it also ends, even if another source was chosen in between.</summary>
    bool Mine => Settings.SoundSource == "audacity" || soundOurs;

    void InTurn(Func<Task> work)
    {
        lock (soundGate)
        {
            var before = SoundWork;
            SoundWork = Task.Run(async () =>
            {
                await before;
                try { await work(); } catch (Exception e) { Log($"Audacity: {e.GetType().Name} {e.Message}"); }
            });
        }
    }

    /// <summary>Lists are replaced and never changed, because the screen reads them at the same time.</summary>
    void SetSounds(SessionRecord s, Func<List<SetSound>, IEnumerable<SetSound>> change) => Update(s, r => r.Sounds = [.. change(r.Sounds ?? [])]);
    /// <summary>Changes one recording of a set. Found by what it is, not by its place: the list can change while Audacity or the drive is busy.</summary>
    void SetSound(SessionRecord s, SetSound like, Func<SetSound, SetSound> change) => SetSounds(s, all => all.Select(p => Same(p, like) ? change(p) : p));
    static bool Same(SetSound a, SetSound b) => a.Take == b.Take && a.Clip == b.Clip && a.Path == b.Path;

    internal void SoundStart(SessionRecord s)
    {
        if (!Mine) { Sound = SoundState.Off; return; }
        // One recording for the whole evening simply goes on.
        if (Settings.SoundThroughBreaks && FindEvent(s.Event)?.Take is { } t && Sound.Status == SoundStatus.Recording) { SetSounds(s, all => [.. all, new() { Take = t }]); return; }
        Sound = SoundState.Starting;
        InTurn(() => SoundBegin(s));
    }

    async Task SoundBegin(SessionRecord s)
    {
        if (!Mine || Sessions.Active == null && !(Settings.SoundThroughBreaks && OpenEvent != null)) return;
        var was = Sound;
        try
        {
            var mine = LastTake(s);
            if ((mine ?? (Settings.SoundThroughBreaks ? FindEvent(s.Event)?.Take : null)) is { } t)
            {
                // It had been started before, and then did not answer.
                await Audacity.KeepGoingAsync();
                (Sound, soundOurs, SoundCheckedAt) = (SoundState.Recording, true, Now);
                if (was.Status != SoundStatus.Recording) Log("Audacity answers again");
                if (mine == null) SetSounds(s, all => [.. all, new() { Take = t }]);
                return;
            }
            var fresh = await Audacity.BeginAsync();
            (Sound, soundOurs, SoundCheckedAt) = (SoundState.Recording, true, Now);
            Log("Audacity records");
            SetSounds(s, all => [.. all, new() { Take = fresh }]);
            if (Settings.SoundThroughBreaks && FindEvent(s.Event) is { } e) Update(e, x => x.Take = fresh);
        }
        catch (ProtocolException e)
        {
            if (Sound.Why != e.Message) Log($"Audacity did not start: {e.Message}");
            (Sound, SoundCheckedAt) = (new(SoundStatus.Problem, e.Message), Now);
        }
    }

    /// <summary>Called when a set has ended (<paramref name="s"/>) or the evening has.</summary>
    internal void SoundEnd(SessionRecord? s)
    {
        if (Sound.Status == SoundStatus.Off) return;
        if (Settings.SoundThroughBreaks && FindEvent(s?.Event) is { Closed: null }) return;
        InTurn(SoundHalt);
    }

    /// <summary>Runs in turn, so a set that begins right after a break starts Audacity again only when this is done.</summary>
    async Task SoundHalt()
    {
        try
        {
            if (!soundOurs) return;
            soundOurs = false;
            await Audacity.StopAsync();
            Log("Audacity stopped");
            foreach (var s in Sessions.All) await Resolve(s);
        }
        catch (ProtocolException e) { Log($"Audacity did not stop: {e.Message}. It is asked again before its recording is fetched."); }
        finally { if (Sound.Status != SoundStatus.Starting) Sound = SoundState.Off; }
    }

    /// <summary>Turns the finished recording of a set into the clips it consists of.</summary>
    async Task Resolve(SessionRecord s)
    {
        foreach (var part in s.Sounds ?? [])
        {
            if (part is not { Take: { } t, Clip: null, Path: null }) continue;
            List<SoundClip> clips;
            try { clips = await Audacity.RecordedAsync(t); } catch (ProtocolException) { continue; }
            if (clips.Count == 0) { SetSound(s, part, p => p with { Note = "Audacity recorded nothing during this set, or another project is open there." }); continue; }
            // Later clips exist only when Audacity was stopped in between. Nobody knows when exactly they began, so they are found by ear.
            SetSounds(s, all => [.. all.Select(p => Same(p, part) ? p with { Clip = clips[0], Note = null } : p), .. clips.Skip(1).Select(c => new SetSound { Clip = c })]);
        }
    }

    /// <summary>Studio was closed or crashed while Audacity recorded. Takes it over again; the next look decides whether it still runs.</summary>
    void ResumeSound()
    {
        if (!Mine || ((Sessions.Active is { } s ? LastTake(s) : null) ?? (Settings.SoundThroughBreaks ? OpenEvent?.Take : null)) is not { } t) return;
        (Sound, soundOurs) = (SoundState.Recording, true);
        Log($"Audacity goes on since {(int)((Now - t.Clock) / 60000)} min");
    }
    SoundTake? LastTake(SessionRecord s) => (GroupOf(s)?.Sessions ?? [s]).SelectMany(x => x.Sounds ?? []).Select(p => p.Take).LastOrDefault(t => t != null);

    /// <summary>Every ten seconds Audacity is told to record. It ignores that while it does, and starts again if somebody or something stopped it.</summary>
    internal void WatchSound(long now)
    {
        if (!Mine || Sound.Status is SoundStatus.Off or SoundStatus.Starting || now - SoundCheckedAt <= 10_000) return;
        if ((Sessions.Active ?? (Settings.SoundThroughBreaks && OpenEvent is { } e ? Sets(e).LastOrDefault()?.Sessions[^1] : null)) is not { } s) { Sound = SoundState.Off; return; }
        SoundCheckedAt = now;
        InTurn(async () =>
        {
            if (Sound.Status is SoundStatus.Off or SoundStatus.Starting || Sessions.Active == null && !(Settings.SoundThroughBreaks && OpenEvent != null)) return;
            await SoundBegin(s);
        });
    }

    /// <summary>For the line under the buttons. Null when no clean sound is wanted from Audacity.</summary>
    public (string Text, bool Good)? SoundText => !Mine ? null : Sound.Status switch
    {
        SoundStatus.Recording => ("Audacity records", true),
        SoundStatus.Starting => ("Starting Audacity", true),
        SoundStatus.Problem => (Sound.Why, false),
        _ => null,
    };

    internal IEnumerable<(string, string, Severity, string)> SoundConditions() => Mine && Sound.Status == SoundStatus.Problem && Sessions.Active != null
        ? [("audacity", "Clean sound", Severity.Critical, $"{Sound.Why}. The cameras go on and record their own sound. Studio keeps trying.")] : [];

    /// <summary>For the button in Settings and the check before a show: can Audacity be used right now?</summary>
    public async Task<(bool Ok, string Text)> TestSoundAsync()
    {
        if (!await Audacity.PresentAsync()) return (false, "Audacity is not open, or its remote control is off. Open Audacity 3, go to Preferences > Modules, set mod-script-pipe to Enabled, and restart Audacity. Audacity 4 cannot be controlled; use a folder instead.");
        if (RecordingNow || Sound.Status != SoundStatus.Off) return (true, "Audacity is in use for this recording.");
        var file = Path.Combine(Exchange(), $"dencam-test-{Guid.NewGuid().ToString("N")[..8]}.wav");
        try
        {
            var t = await Audacity.BeginAsync();
            await Task.Delay(1600);
            await Audacity.StopAsync();
            if ((await Audacity.RecordedAsync(t)).FirstOrDefault() is not { } c) return (false, "Audacity answers but records nothing. Choose the right recording device in Audacity.");
            await Audacity.ExportAsync(c, file);
            try { await Audacity.SendAsync("Undo:"); } catch (ProtocolException) { } // the test leaves nothing behind in the project
            float peak = 0;
            if (Reader is { } r) await Task.Run(() => r.Read(file, null, (s, _, _, _) => { foreach (var v in s) peak = Math.Max(peak, Math.Abs(v)); return true; }));
            if (peak <= 0.001) return (false, "Audacity records, but hears nothing. Play some music and check its recording device and level.");
            return (true, $"Audacity records and hears sound, {(int)Math.Round(20 * Math.Log10(peak))} dB at the loudest.{(peak > 0.99 ? " That is too loud; turn the level down." : "")}");
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return (false, e.Message.TrimEnd('.') + "."); }
        finally { TryDelete(file); }
    }

    static void TryDelete(string file) { try { File.Delete(file); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }

    /// <summary>A place Audacity and Studio can both use.</summary>
    static string Exchange() => Path.GetTempPath();

    // ---- fetching ----

    /// <summary>Brings what Audacity recorded for these sets onto the drive. False when there is nothing to do or it has to wait.</summary>
    async Task<bool> FetchSound(SetGroup g)
    {
        foreach (var s in g.Sessions)
            foreach (var part in s.Sounds ?? [])
            {
                if (part.Path != null || part.Take == null && part.Clip == null || Sound.Status != SoundStatus.Off || Now - SoundTriedAt <= 15_000) continue;
                if (Settings.SoundThroughBreaks && g.Event.Closed == null && g.Event.Take != null && g.Event.Take.Equals(part.Take)) continue; // it still runs, on purpose
                var evening = Sets(g.Event).SelectMany(x => x.Sessions).SelectMany(x => x.Sounds ?? []).ToList();
                if (part.Clip != null && evening.FirstOrDefault(p => p.Path != null && p.Clip == part.Clip) is { } known) // another set of the evening brought it already
                {
                    SetSound(s, part, p => p with { Path = known.Path });
                    return true;
                }
                void Note(string t) { if (s.Sounds?.Find(p => Same(p, part))?.Note != t) { SetSound(s, part, p => p with { Note = t }); Log(t); } }
                string? temp = null;
                try
                {
                    if (!await Audacity.PresentAsync()) { SoundTriedAt = Now; Note("The clean sound is still in Audacity. Open Audacity with the same project, and Studio fetches it."); continue; }
                    if (part.Clip is not { } wanted)
                    {
                        SoundTriedAt = Now;
                        await Audacity.StopAsync(); // it had not answered when the set ended
                        await Resolve(s);
                        return s.Sounds?.Any(p => p.Take == part.Take && p.Clip != null) == true;
                    }
                    if (await Audacity.FindAsync(wanted) is not { } a) { SoundTriedAt = Now; Note("The project that is open in Audacity does not contain the recording of this set. Open that project, or add the recording as a file."); continue; }
                    Making = "Fetching the sound from Audacity";
                    temp = Directory.CreateDirectory(Path.Combine(Exchange(), "dencam-" + Guid.NewGuid().ToString("N")[..12])).FullName;
                    var file = Path.Combine(temp, "audacity.wav");
                    await Audacity.ExportAsync(a, file);
                    var shared = Sets(g.Event).SelectMany(x => x.Sessions).Count(x => x.Sounds?.Any(p => p.Clip == wanted) == true) > 1;
                    var path = await Task.Run(() => Bring(file, g.Event, shared ? g.Event.Name : Title(g)));
                    SetSound(s, part, p => p with { Path = path, Note = null });
                    Log($"Fetched the sound of {Title(g)} from Audacity");
                    return true;
                }
                catch (Exception e) when (e is ProtocolException or IOException or UnauthorizedAccessException or InvalidOperationException)
                {
                    SoundTriedAt = Now;
                    Note($"The sound could not be fetched from Audacity yet. {e.Message.TrimEnd('.')}.");
                }
                finally
                {
                    Making = null;
                    if (temp != null) try { Directory.Delete(temp, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
                }
            }
        return false;
    }

    /// <summary>Copies a recording into the evening's folder, next to the other originals. Returns its place, seen from the DenCam folder.</summary>
    string Bring(string source, EventRecord e, string name)
    {
        var size = new FileInfo(source).Length;
        if (Destination.Check(size).Status != DestinationStatus.Ready) throw new ProtocolException("There is not enough room on the drive, or it is not connected", "DESTINATION");
        var folder = $"{e.Folder}/Original files/Sound";
        var dir = Directory.CreateDirectory(Destination.Resolve(folder)).FullName;
        var hash = HashFile(source);
        // The same recording is not stored twice.
        var file = FileNames.Free(FileNames.Clean(name, "Sound"), Path.GetExtension(source).ToLowerInvariant(), f => new FileInfo(Path.Combine(dir, f)) is { Exists: true } x && !(x.Length == size && HashFile(x.FullName) == hash));
        var target = Path.Combine(dir, file);
        if (!File.Exists(target))
        {
            var temp = target + ".part";
            File.Copy(source, temp, true);
            using (var f = new FileStream(temp, FileMode.Open, FileAccess.ReadWrite)) f.Flush(true);
            if (HashFile(temp) != hash) { File.Delete(temp); throw new ProtocolException("The copy of the sound was damaged", "FILE_HASH"); }
            File.Move(temp, target, false);
        }
        return $"{folder}/{file}";
    }

    /// <summary>Adds a recording by hand. It is offered to every set of the evening; the sound decides where it belongs.</summary>
    public async Task<string> AddSoundAsync(string source, EventRecord e)
    {
        if (Reader is not { } r || await Task.Run(() => r.Seconds(source)) == null) return "This file cannot be read as sound.";
        try
        {
            var path = await Task.Run(() => Bring(source, e, Path.GetFileNameWithoutExtension(source)));
            List<string> found = [], not = [];
            foreach (var g in Sets(e).Where(g => !g.Active))
            {
                if (g.Sessions.Any(s => s.Sounds?.Any(p => p.Path == path) == true)) { found.Add(Title(g)); continue; }
                if (await Task.Run(() => Place(Destination.Resolve(path), g, null)) is { } hit)
                {
                    SetSounds(g.First, all => [.. all.Where(p => p.Path != null), new() { Path = path, StartMs = hit.StartMs, Drift = hit.Drift, Heard = true }]);
                    found.Add(Title(g));
                }
                else not.Add(Title(g));
            }
            if (found.Count == 0 && Sets(e) is [var only])
            {
                SetSounds(only.First, all => [.. all, new() { Path = path, StartMs = 0, Heard = false, Note = "The phones did not hear this recording, so it lies at the start. Move it by hand." }]);
                return "Added, but the phones did not hear the same sound. It lies at the start of the set; move it by hand in your editor.";
            }
            return (found.Count == 0 ? "The phones did not hear this recording in any set." : $"It belongs to {string.Join(", ", found)}.") + (not.Count == 0 || found.Count == 0 ? "" : $" Not heard in {string.Join(", ", not)}.");
        }
        catch (Exception x) when (x is ProtocolException or IOException or UnauthorizedAccessException or InvalidOperationException) { return $"The recording was not added: {x.Message}"; }
    }

    /// <summary>Looks in the chosen folder for a recording of this set. The sound decides, not the time: an export can be written long after the show.</summary>
    bool SearchSound(SetGroup g)
    {
        if (Settings.SoundSource != "folder" || Settings.DjFolder == "" || Reader is not { } reader || g.Sessions.Any(s => s.Sounds is { Count: > 0 }) || g.Sessions.Max(s => s.Stopped) is not { } end) return false;
        var length = (end - g.First.Started).TotalSeconds;
        List<FileInfo> files;
        try
        {
            // Something that changed in the last seconds is still being written.
            files = [.. new DirectoryInfo(Settings.DjFolder).EnumerateFiles("*", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true })
                .Where(f => SoundFile.Extensions.Contains(f.Extension.ToLowerInvariant()) && f.LastWriteTimeUtc > g.First.Started.UtcDateTime && DateTime.UtcNow - f.LastWriteTimeUtc > TimeSpan.FromSeconds(10)).OrderBy(f => f.LastWriteTimeUtc)];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { return false; }
        foreach (var f in files)
        {
            var key = $"{g.Id}|{f.FullName}|{f.Length}|{f.LastWriteTimeUtc.Ticks}";
            if (RecordingNow) return false;
            if (!givenUp.Add(key) || reader.Seconds(f.FullName) is not { } seconds || seconds <= Math.Min(length / 2, 60)) continue;
            Making = $"Listening to {f.Name}";
            try
            {
                if (Place(f.FullName, g, null) is not { } hit) continue;
                var path = Bring(f.FullName, g.Event, Path.GetFileNameWithoutExtension(f.Name));
                Update(g.First, r => r.Sounds = [new() { Path = path, StartMs = hit.StartMs, Drift = hit.Drift, Heard = true }]);
                Log($"{f.Name} is the clean sound of {Title(g)}");
                return true;
            }
            catch (Exception e) when (e is ProtocolException or IOException or UnauthorizedAccessException or InvalidOperationException) { Log($"The recording was not copied: {e.Message}"); }
            finally { Making = null; }
        }
        return false;
    }
}
