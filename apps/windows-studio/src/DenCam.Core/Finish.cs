namespace DenCam.Core;

/// <summary>What the core needs from the platform's audio decoder.</summary>
public interface IAudioTools
{
    /// <summary>Path and length in milliseconds of the imported DJ recording, or null when there is none within reach.</summary>
    (string Path, double Length)? Measure(SessionRecord s);
    /// <summary>Length in milliseconds, or null when the file cannot be read.</summary>
    double? LengthOf(string file);
    Task<string> ImportAsync(SessionRecord s, string source);
    Task<string> AlignAsync(SessionRecord s);
    /// <summary>Copies one piece, in milliseconds, into a new WAV file. The recording itself is never changed.</summary>
    void Cut(string source, double from, double length, string to);
}

/// <summary>What is left to do after a session, so that nobody has to wait or click before leaving: once the last clip is verified on the
/// drive, the DJ recording is fetched, lined up and cut to the footage, and the edit files are written. Never during a recording.</summary>
public sealed partial class Studio
{
    public static readonly string[] AudioExtensions = [".wav", ".flac", ".aiff", ".aif", ".mp3", ".m4a"];

    public IAudioTools? Audio { get; set; }
    /// <summary>The DJ recording or the edit files of a finished session are being prepared.</summary>
    public bool Finishing { get; private set; }
    /// <summary>Told once when a session is complete on the drive: title and text.</summary>
    public event Action<string, string>? Finished;
    string finishLog = "";

    static bool Ended(SessionCamera c) => c.Manifest.Str("state") is "COMPLETE" or "INTERRUPTED";

    /// <summary>Everything the phones recorded is on the drive. A phone that never reported its end keeps this false.</summary>
    public bool Complete(SessionRecord s)
    {
        var used = s.Cameras.Where(c => c.Started || ClipInfo.From(c.Manifest).Any()).ToList();
        if (s.Active || used.Count == 0) return false;
        var safe = Transfers.Where(t => t.SessionId == s.Id && t.State == TransferState.Verified).Select(t => t.Clip.ClipId).ToHashSet();
        return used.All(c => Ended(c) && ClipInfo.From(c.Manifest).All(k => safe.Contains(k.ClipId)));
    }

    static string FinishKey(SessionRecord s) => $"{s.Cameras.Sum(c => ClipInfo.From(c.Manifest).Count())}|{s.MasterAudio}";
    List<SessionRecord> Recent => [.. Sessions.All.Where(s => !s.Active && s.Stopped is { } t && DateTimeOffset.UtcNow - t < TimeSpan.FromDays(1)).OrderByDescending(s => s.Started)];

    async Task FinishLoop()
    {
        try
        {
            while (true)
            {
                await Task.Delay(5000, stopping.Token);
                try { if (Settings.FinishAutomatically) await Task.Run(FinishOnceAsync); }
                catch (Exception e) when (e is not OperationCanceledException) { Finishing = false; Log($"Preparing the edit files failed: {e.Message}"); }
            }
        }
        catch (OperationCanceledException) { }
    }

    /// <summary>Prepares the next complete session. True when one was prepared.</summary>
    public async Task<bool> FinishOnceAsync()
    {
        if (Audio == null || Finishing || RecordingNow || Destination.Check().Status != DestinationStatus.Ready) return false;
        foreach (var s in Recent.Where(Complete))
        {
            if (s.MasterAudio == null && Settings.DjFolder.Length > 0 && FindRecording(Settings.DjFolder, s.Started, s.Stopped!.Value) is { } found)
            {
                Finishing = true;
                string r;
                try { r = await Audio.ImportAsync(s, found); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { r = e.Message; }
                finally { Finishing = false; }
                if (finishLog != r) { finishLog = r; Log($"DJ recording {Path.GetFileName(found)}: {r}"); }
            }
            if (RecordingNow || s.Finished == FinishKey(s)) continue;
            Finishing = true;
            try
            {
                if (s.MasterAudio != null) Log($"Audio alignment: {await Audio.AlignAsync(s)}");
                var (message, folder) = await PrepareAsync(s);
                if (folder == null && Destination.Check().Status != DestinationStatus.Ready) return false; // the drive went away; again when it is back
                var hint = s.MasterAudio == null ? " Import it on the Sessions page, or choose the folder of your DJ recordings in Settings." : "";
                (s.Finished, s.FinishNote) = (FinishKey(s), $"All footage is on the drive and checked. {message}{hint}");
                Sessions.Save(s);
                WriteSessionFile(s);
                Log($"\"{s.Name}\" is ready for editing: {message}");
                Finished?.Invoke("You can pack up", $"\"{s.Name}\": all footage is on the drive and checked.");
                return true;
            }
            finally { Finishing = false; }
        }
        return false;
    }

    /// <summary>Writes the edit files with the DJ recording cut to the footage.</summary>
    public Task<(string Message, string? Folder)> PrepareAsync(SessionRecord s)
    {
        var master = Audio?.Measure(s);
        return ExportForEditorsAsync(s, master, master is { } m ? (from, length, to) => Audio!.Cut(m.Path, from, length, to) : null);
    }

    /// <summary>The recording in this folder that covers most of the session, and at least half of it. A file ends when it was last changed;
    /// one that changed in the last ten seconds may still be growing.</summary>
    public string? FindRecording(string folder, DateTimeOffset from, DateTimeOffset to)
    {
        (string Path, double Seconds)? best = null;
        try
        {
            foreach (var f in new DirectoryInfo(folder).EnumerateFiles("*", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true }))
            {
                DateTimeOffset end = f.LastWriteTimeUtc;
                if (!AudioExtensions.Contains(f.Extension.ToLowerInvariant()) || end <= from || DateTimeOffset.UtcNow - end < TimeSpan.FromSeconds(10) || Audio?.LengthOf(f.FullName) is not { } length) continue;
                var start = end.AddMilliseconds(-length);
                var common = ((end < to ? end : to) - (start > from ? start : from)).TotalSeconds;
                if (common >= (to - from).TotalSeconds / 2 && common > (best?.Seconds ?? 0)) best = (f.FullName, common);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { }
        return best?.Path;
    }

    /// <summary>Whether the phones can be packed away, in words, after the latest session. Null during a recording and a day later.</summary>
    public (string Text, bool Done)? PackUp
    {
        get
        {
            if (RecordingNow || Recent.FirstOrDefault() is not { } s || s.Id != Sessions.All.MaxBy(x => x.Started)?.Id || !s.Cameras.Any(c => c.Started)) return null;
            if (Complete(s)) return (Finishing ? "All footage is on the drive and checked. The edit files are being written." : s.FinishNote ?? "All footage is on the drive and checked.", !Finishing);
            var open = Transfers.Where(t => t.SessionId == s.Id && t.State != TransferState.Verified).ToList();
            var away = s.Cameras.Where(c => c.Started && Find(c.DeviceId) is not { Connected: true } && (!Ended(c) || open.Any(t => t.DeviceId == c.DeviceId))).Select(c => c.Name).ToList();
            if (away.Count > 0) return ($"Not everything is here yet. Bring back {string.Join(", ", away)} with DenCam open.", false);
            double left = open.Sum(t => t.Clip.Bytes - t.Received), rate = open.Sum(t => t.BytesPerSecond);
            return ($"Leave the phones on: {Math.Max(1, open.Count)} files still to copy." + (rate > 0 ? $" About {Math.Max(1, (int)Math.Ceiling(left / rate / 60))} min." : ""), false);
        }
    }
}
