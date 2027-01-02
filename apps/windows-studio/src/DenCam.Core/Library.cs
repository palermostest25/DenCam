using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace DenCam.Core;

public sealed class SessionCamera
{
    public string DeviceId { get; set; } = "";
    public string Name { get; set; } = "";
    public string Folder { get; set; } = "";
    public string Model { get; set; } = "";
    public bool Started { get; set; }
    public string StartMessage { get; set; } = "";
    public bool StopRequested { get; set; }
    public bool StopConfirmed { get; set; }
    public string StopMessage { get; set; } = "";
    /// <summary>First frame relative to the common requested start, in studio time.</summary>
    public double? StartOffsetMs { get; set; }
    public double? ClockUncertaintyMs { get; set; }
    public double ManualOffsetMs { get; set; }
    public double? AudioOffsetMs { get; set; }
    public double? AudioConfidence { get; set; }
    public double? AudioDriftPpm { get; set; }
    /// <summary>The same start, corrected by what the phones heard together. Better than the clocks when the Wi-Fi was slow.</summary>
    public double? HeardOffsetMs { get; set; }
    public JsonObject? Manifest { get; set { field = value; clips = null; } }
    IReadOnlyList<ClipInfo>? clips;
    /// <summary>Asked for all the time, so the manifest is read only once.</summary>
    [System.Text.Json.Serialization.JsonIgnore] public IReadOnlyList<ClipInfo> Clips => clips ??= ClipInfo.From(Manifest);

    /// <summary>Clips that already left the phone stay in the record, which is the only place that knows their timing.</summary>
    internal static JsonObject Merged(JsonObject? old, JsonObject now)
    {
        var listed = now.Arr("clips").Select(c => (c as JsonObject).Str("clipId")).ToHashSet();
        var gone = old.Arr("clips").OfType<JsonObject>().Where(c => c.Str("clipId") is { } id && !listed.Contains(id)).ToList();
        if (gone.Count == 0) return now;
        var all = (JsonObject)now.DeepClone();
        all["clips"] = new JsonArray([.. gone.Concat(now.Arr("clips").OfType<JsonObject>()).OrderBy(c => c.Int("seq")).Select(c => c.DeepClone())]);
        return all;
    }
}

public sealed class SessionRecord
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Folder { get; set; } = "";
    public DateTimeOffset Started { get; set; }
    public DateTimeOffset? Stopped { get; set; }
    public bool Active { get; set; }
    public int PlannedMinutes { get; set; }
    public string? MasterAudio { get; set; }
    /// <summary>Sync flashes in milliseconds after the common start.</summary>
    public List<double>? Cues { get; set; }
    /// <summary>Which evening and which of its sets this is. Older recordings have neither.</summary>
    public string? Event { get; set; }
    public int? Set { get; set; }
    public string? Title { get; set; }
    /// <summary>The common start on Studio's clock, shared by every recording of the set.</summary>
    public double? StartClock { get; set; }
    /// <summary>Where the finished files begin, in milliseconds from the common start.</summary>
    public double? ZeroMs { get; set; }
    /// <summary>How many cameras had been compared by ear when that was done last.</summary>
    public int? Listened { get; set; }
    /// <summary>Finished files and clean sound of the set. Kept in the first recording of the set. Lists are replaced, never changed, because several threads read them.</summary>
    public List<MadeFile>? Made { get; set; }
    public List<SetSound>? Sounds { get; set; }
    public List<SessionCamera> Cameras { get; set; } = [];
}

public sealed record ClipInfo(string ClipId, int Seq, string File, long Bytes, string Sha256, long StartPtsUs, long DurationMs, bool Recovered)
{
    public int Width { get; init; }
    public int Height { get; init; }
    public int Fps { get; init; }
    public string? Codec { get; init; }
    public int Rotation { get; init; }
    public long GapBeforeUs { get; init; }
    public string? AudioCodec { get; init; }
    public string? DynamicRange { get; init; }

    /// <summary>Null when a phone sends something that does not follow the protocol.</summary>
    public static ClipInfo? Parse(JsonObject? o)
    {
        if (o.Str("clipId") is not { } id || !Protocol.Uuid().IsMatch(id) || o.Str("file") is not { } file || !Protocol.ClipFile().IsMatch(file) ||
            o.Str("sha256") is not { } sha || !Protocol.Hex64().IsMatch(sha) || o.Int("bytes") is not > 0 || o.Int("seq") is not > 0) return null;
        return new(id, (int)o.Int("seq")!.Value, file, o.Int("bytes")!.Value, sha, o.Int("startPtsUs") ?? 0, o.Int("durationMs") ?? 0, o.Bool("recovered") ?? false)
        {
            Width = Small(o, "width"), Height = Small(o, "height"), Fps = Small(o, "fps"), Rotation = Small(o, "rotation"), GapBeforeUs = o.Int("gapBeforeUs") ?? 0,
            AudioCodec = o.Str("audioCodec"), Codec = o.Str("codec"), DynamicRange = o.Str("dynamicRange") is "sdr" ? null : o.Str("dynamicRange"),
        };
    }
    static int Small(JsonObject? o, string key) => (int)Math.Clamp(o.Int(key) ?? 0, 0, 100_000);
    public static List<ClipInfo> From(JsonObject? manifest) => [.. manifest.Arr("clips").Select(c => Parse(c as JsonObject)).OfType<ClipInfo>().OrderBy(c => c.Seq)];
}

/// <summary>Studio's own record of sessions, kept apart from the media drive so an unplugged SSD loses nothing.</summary>
public sealed class SessionLibrary
{
    readonly string directory;
    readonly Dictionary<string, SessionRecord> sessions = [];
    readonly Lock gate = new();

    public SessionLibrary(string directory)
    {
        this.directory = directory;
        Directory.CreateDirectory(directory);
        foreach (var f in Directory.EnumerateFiles(directory, "*.json"))
            if (Files.ReadJson<SessionRecord>(f) is { Id.Length: > 0 } s) sessions[s.Id] = s;
    }

    public IReadOnlyList<SessionRecord> All { get { lock (gate) return [.. sessions.Values.OrderByDescending(s => s.Started)]; } }
    public SessionRecord? Find(string? id) { lock (gate) return id == null ? null : sessions.GetValueOrDefault(id); }
    public SessionRecord? Active { get { lock (gate) return sessions.Values.Where(s => s.Active).MinBy(s => s.Started); } }
    /// <summary>Usually one. A camera that had to start again during a set has a second one.</summary>
    public IReadOnlyList<SessionRecord> AllActive { get { lock (gate) return [.. sessions.Values.Where(s => s.Active).OrderBy(s => s.Started)]; } }
    public void Save(SessionRecord s) { lock (gate) { sessions[s.Id] = s; Files.WriteJson(Path.Combine(directory, s.Id + ".json"), s); } }

    /// <summary>For a recording that was found on a phone and belongs to no evening of this Studio.</summary>
    public static string FolderName(string name, DateTimeOffset at, string id) => $"{at.LocalDateTime:yyyy-MM-dd_HHmm}_{Protocol.Sanitise(name)}_{id[..8]}";
}

public enum DestinationStatus { NotChosen, Missing, WrongDrive, NotWritable, LowSpace, Ready }

/// <summary>
/// The chosen media folder. Identity is a marker file inside the folder, not the path or volume label, so another drive
/// that happens to mount at the same place is never written to.
/// </summary>
public sealed class Destination(string settingsPath)
{
    public sealed record Saved(string Path, string MarkerId);
    sealed record Marker(string Id);
    const string MarkerName = ".dencam-destination.json";
    public const long Reserve = 1_000_000_000;

    public Saved? Current { get; private set; } = Files.ReadJson<Saved>(settingsPath);
    public string? Root => Current is { } c ? Path.Combine(c.Path, "DenCam") : null;

    public void Choose(string folder)
    {
        var marker = Path.Combine(folder, "DenCam", MarkerName);
        var id = Files.ReadJson<Marker>(marker)?.Id;
        if (id == null) Files.WriteJson(marker, new Marker(id = Guid.NewGuid().ToString())); // also proves the folder is writable
        Current = new(folder, id);
        Files.WriteJson(settingsPath, Current);
    }

    public (DestinationStatus Status, long Free) Check(long needed = 0)
    {
        if (Current is not { } c) return (DestinationStatus.NotChosen, 0);
        try
        {
            if (!Matches(c.Path) && Relocate(c) is { } moved) { Current = c with { Path = moved }; Files.WriteJson(settingsPath, Current); c = Current; }
            if (!Directory.Exists(c.Path)) return (DestinationStatus.Missing, 0);
            if (!Matches(c.Path)) return (DestinationStatus.WrongDrive, 0);
            var free = new DriveInfo(Path.GetFullPath(c.Path)).AvailableFreeSpace;
            return (free - Reserve < needed ? DestinationStatus.LowSpace : DestinationStatus.Ready, free);
        }
        catch (UnauthorizedAccessException) { return (DestinationStatus.NotWritable, 0); }
        catch (IOException) { return (DestinationStatus.Missing, 0); }

        bool Matches(string path) => Files.ReadJson<Marker>(Path.Combine(path, "DenCam", MarkerName))?.Id == c.MarkerId;
        // Windows may hand the same SSD another letter.
        string? Relocate(Saved s) => !OperatingSystem.IsWindows() || Path.GetPathRoot(s.Path) is not { Length: > 0 } root ? null
            : DriveInfo.GetDrives().Where(d => d.IsReady).Select(d => Path.Combine(d.Name, s.Path[root.Length..])).FirstOrDefault(Matches);
    }

    public string? FileSystem => Current is { } c ? Try(() => new DriveInfo(Path.GetFullPath(c.Path)).DriveFormat) : null;
    static string? Try(Func<string> f) { try { return f(); } catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { return null; } }

    /// <summary>Joins sanitised components and refuses anything that would leave the DenCam folder.</summary>
    public string Resolve(params string[] parts)
    {
        var root = Path.GetFullPath(Root ?? throw new InvalidOperationException("No destination"));
        var full = Path.GetFullPath(Path.Combine([root, .. parts]));
        return full.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.Ordinal) ? full : throw new ProtocolException("Path leaves the destination");
    }
}

/// <summary>Receives one clip into a .part file with a per-chunk hash checkpoint, then publishes it atomically.</summary>
public sealed class PartialFile : IDisposable
{
    sealed record Checkpoint(long Bytes, string Sha256, List<Piece> Chunks);
    sealed record Piece(int Length, string Sha256);

    readonly string final, part, checkpoint;
    readonly ClipInfo clip;
    readonly List<Piece> chunks = [];
    readonly FileStream file;
    public long Offset { get; private set; }

    public PartialFile(string finalPath, ClipInfo clip)
    {
        (final, part, checkpoint, this.clip) = (finalPath, finalPath + ".part", finalPath + ".part.json", clip);
        Directory.CreateDirectory(Path.GetDirectoryName(final)!);
        file = new FileStream(part, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read, 1 << 16);
        // Never trust staged bytes after a crash: re-hash each chunk and stop at the first one that does not match.
        if (Files.ReadJson<Checkpoint>(checkpoint) is { } saved && saved.Bytes == clip.Bytes && saved.Sha256 == clip.Sha256)
        {
            var buffer = new byte[Protocol.MaxChunk];
            foreach (var p in saved.Chunks)
            {
                if (p.Length is <= 0 or > Protocol.MaxChunk || Offset + p.Length > file.Length) break;
                file.ReadExactly(buffer, 0, p.Length);
                if (Protocol.Sha256(buffer.AsSpan(0, p.Length)) != p.Sha256) break;
                chunks.Add(p);
                Offset += p.Length;
            }
        }
        file.SetLength(Offset);
        file.Position = Offset;
    }

    public void Append(long offset, ReadOnlySpan<byte> data, string sha256)
    {
        if (offset != Offset) throw new ProtocolException($"Expected offset {Offset}", "BAD_OFFSET");
        if (data.Length is 0 or > Protocol.MaxChunk || offset + data.Length > clip.Bytes) throw new ProtocolException("Chunk size", "BAD_CHUNK");
        if (Protocol.Sha256(data) != sha256) throw new ProtocolException("Chunk was damaged on the way", "CHUNK_HASH");
        file.Position = Offset;
        file.Write(data);
        file.Flush(true);
        chunks.Add(new(data.Length, sha256));
        Files.WriteJson(checkpoint, new Checkpoint(clip.Bytes, clip.Sha256, chunks));
        Offset += data.Length;
    }

    /// <summary>Whole-file hash and container check, then rename. Only after this may VERIFIED be sent.</summary>
    public void Finish()
    {
        if (Offset != clip.Bytes) throw new ProtocolException("File is incomplete", "INCOMPLETE");
        file.Position = 0;
        var hash = Convert.ToHexStringLower(SHA256.HashData(file));
        file.Dispose();
        if (hash != clip.Sha256 || !Mp4.IsComplete(part))
        {
            File.Delete(part);
            File.Delete(checkpoint);
            throw new ProtocolException(hash != clip.Sha256 ? "File hash does not match" : "File is not a complete MP4", "FILE_HASH");
        }
        File.Move(part, final, overwrite: false);
        File.Delete(checkpoint);
    }

    public void Dispose() => file.Dispose();
}
