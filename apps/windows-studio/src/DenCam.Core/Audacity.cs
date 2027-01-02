using System.Globalization;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace DenCam.Core;

public sealed record SoundClip(int Track, double Start, double End)
{
    public bool Same(SoundClip o) => Track == o.Track && Math.Abs(Start - o.Start) < 0.01;
}

/// <summary>A recording in Audacity: what was in the project before it, and the Studio time of its first sample.</summary>
public sealed record SoundTake(List<SoundClip> Before, double Clock)
{
    public bool Equals(SoundTake? o) => o != null && Clock == o.Clock && Before.SequenceEqual(o.Before);
    public override int GetHashCode() => Clock.GetHashCode();
}

/// <summary>
/// Remote control of Audacity 3 through its own module "mod-script-pipe". Audacity 4 has no such module.
/// Every call has a time limit: an open window in Audacity keeps it from answering, and no camera ever waits for it.
/// </summary>
public sealed class AudacityLink(string suffix = "") : IDisposable
{
    public static ProtocolException Closed() => new("Audacity is not open, or its remote control is off", "AUDACITY_CLOSED");
    public static ProtocolException Silent() => new("Audacity does not answer. Look for an open window in Audacity and close it", "AUDACITY_BUSY");

    /// <summary>One open connection. It is read all the time, so the end of Audacity is noticed at once.</summary>
    sealed class Link : IDisposable
    {
        readonly NamedPipeClientStream to, from;
        readonly MemoryStream held = new();
        readonly SemaphoreSlim more = new(0);
        public volatile bool Dead;
        public bool Marked;

        Link(NamedPipeClientStream to, NamedPipeClientStream from) { (this.to, this.from) = (to, from); _ = ReadOn(); }

        public static async Task<Link> OpenAsync(string suffix)
        {
            // Audacity waits for the first before it looks at the second.
            NamedPipeClientStream to = new(".", "ToSrvPipe" + suffix, PipeDirection.Out, PipeOptions.Asynchronous), from = new(".", "FromSrvPipe" + suffix, PipeDirection.In, PipeOptions.Asynchronous);
            try { await to.ConnectAsync(200); await from.ConnectAsync(1000); return new(to, from); }
            catch (Exception e) when (e is TimeoutException or IOException or UnauthorizedAccessException) { to.Dispose(); from.Dispose(); throw Closed(); }
        }

        async Task ReadOn()
        {
            var chunk = new byte[65_536];
            try
            {
                while (await from.ReadAsync(chunk) is > 0 and var n) { lock (held) held.Write(chunk, 0, n); more.Release(); }
            }
            catch (Exception e) when (e is IOException or ObjectDisposedException or OperationCanceledException or InvalidOperationException) { }
            Dead = true;
            more.Release();
        }

        public async Task Put(string s, CancellationToken limit)
        {
            try { await to.WriteAsync(Encoding.UTF8.GetBytes(s), limit); }
            catch (Exception e) when (e is IOException or ObjectDisposedException or InvalidOperationException) { throw Closed(); }
        }

        /// <summary>One answer: everything up to the line "BatchCommand finished" and the empty line behind it.</summary>
        public async Task<string> Reply(CancellationToken limit)
        {
            while (true)
            {
                lock (held)
                {
                    var all = held.GetBuffer().AsSpan(0, (int)held.Length);
                    if (all.IndexOf("BatchCommand finished: "u8) is >= 0 and var at && all[at..].IndexOf("\n\n"u8) is >= 0 and var stop)
                    {
                        var text = Encoding.UTF8.GetString(all[..(at + stop)]);
                        var rest = all[(at + stop + 2)..].ToArray();
                        held.SetLength(0);
                        held.Write(rest);
                        return text;
                    }
                }
                if (Dead) throw Closed();
                await more.WaitAsync(limit);
            }
        }

        public void Dispose() { Dead = true; to.Dispose(); from.Dispose(); }
    }

    readonly SemaphoreSlim turn = new(1);
    Link? link;

    void Drop() { link?.Dispose(); link = null; }
    public void Dispose() => Drop();

    /// <summary>True while Audacity listens. Sends nothing. The connection stays open: Audacity handles one that only looks in and leaves badly.</summary>
    public async Task<bool> PresentAsync()
    {
        await turn.WaitAsync();
        try
        {
            if (link is { Dead: true }) Drop();
            link ??= await Link.OpenAsync(suffix);
            return true;
        }
        catch (ProtocolException) { return false; }
        finally { turn.Release(); }
    }

    public async Task<string> SendAsync(string line, double timeout = 3)
    {
        if (Encoding.UTF8.GetByteCount(line) >= 1000 || line.Contains('\n')) throw new ProtocolException("The command is too long", "AUDACITY");
        await turn.WaitAsync();
        try
        {
            using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(timeout));
            if (link is { Dead: true }) Drop();
            link ??= await Link.OpenAsync(suffix);
            if (!link.Marked)
            {
                // An answer to an earlier question may still be on its way; everything before this mark is old. Audacity repeats
                // the name of a command it does not know, and does nothing else: a recording goes on.
                var mark = "dencam-" + Guid.NewGuid().ToString("N")[..8];
                await link.Put(mark + ":\n", limit.Token);
                while (!(await link.Reply(limit.Token)).Contains(mark)) { }
                link.Marked = true;
            }
            await link.Put(line + "\n", limit.Token);
            var r = await link.Reply(limit.Token);
            return r.Contains("BatchCommand finished: OK") ? r : throw new ProtocolException($"Audacity refused: {line[..Math.Min(40, line.Length)]}", "AUDACITY");
        }
        catch (ProtocolException e) when (e.Code == "AUDACITY") { throw; }
        catch (OperationCanceledException) { if (link != null) link.Marked = false; throw Silent(); } // the connection is fine, and there is no second one while Audacity is busy
        catch { Drop(); throw; }
        finally { turn.Release(); }
    }
    async Task<bool> Try(string line) { try { await SendAsync(line); return true; } catch (ProtocolException) { return false; } }

    // ---- what Studio needs ----

    static List<JsonObject> List(string reply)
    {
        int a = reply.IndexOf('['), b = reply.LastIndexOf(']');
        try { return a < 0 || b < a || JsonNode.Parse(reply[a..(b + 1)]) is not JsonArray all ? [] : [.. all.OfType<JsonObject>()]; }
        catch (JsonException) { return []; }
    }

    public async Task<List<SoundClip>> ClipsAsync() =>
        [.. List(await SendAsync("GetInfo: Type=Clips")).Select(j => j.Int("track") is { } t && j.Num("start") is { } s && j.Num("end") is { } e ? new SoundClip((int)t, s, e) : null).OfType<SoundClip>()];

    // Measured on Audacity 3.7.9: nearly every question, also a harmless one such as GetInfo, ends a running recording.
    // Only these do not: a name it does not know, SelectNone, and Record1stChoice, which starts a recording when there is none and is ignored otherwise.

    /// <summary>Starts a new clip behind what is already in the project.</summary>
    public async Task<SoundTake> BeginAsync()
    {
        var before = await ClipsAsync();
        await SendAsync("SelectNone:");
        double asked = Studio.Now;
        await SendAsync("Record1stChoice:", 6);
        var clock = (asked + Studio.Now) / 2;
        // A missing recording device makes Audacity open a window, and then it does not answer this.
        await SendAsync("SelectNone:");
        return new(before, clock);
    }

    /// <summary>Makes sure that it records. Does nothing when it does.</summary>
    public async Task KeepGoingAsync() { await SendAsync("Record1stChoice:", 6); await SendAsync("SelectNone:"); }

    public Task StopAsync() => SendAsync("Stop:", 6);

    /// <summary>What was recorded since the take began. More than one clip when Audacity had to be started again. Ends a running recording.</summary>
    public async Task<List<SoundClip>> RecordedAsync(SoundTake t) => [.. (await ClipsAsync()).Where(c => !t.Before.Any(b => b.Same(c)) && c.End - c.Start > 0.5).OrderBy(c => c.Track).ThenBy(c => c.Start)];

    /// <summary>The clip as it is in the open project, or null when that is another project or the clip was changed there.</summary>
    public async Task<SoundClip?> FindAsync(SoundClip c) => (await ClipsAsync()).FirstOrDefault(x => x.Same(c) && Math.Abs(x.End - c.End) < 0.05);

    /// <summary>Writes a clip as a 24-bit WAV file.</summary>
    public async Task ExportAsync(SoundClip c, string path)
    {
        var tracks = List(await SendAsync("GetInfo: Type=Tracks")).Where(t => t.Str("kind") == "wave").ToList();
        var channels = Math.Clamp(c.Track >= 0 && c.Track < tracks.Count ? tracks[c.Track].Int("channels") ?? 2 : 2, 1, 2);
        const string key = "/FileFormats/ExportFormat_SF1_Type/WAV_10000";
        // Audacity exports with the depth used last, 16 bits at first. 3 means 24 bits. The setting is put back afterwards.
        var old = 2;
        try { old = (await SendAsync($"GetPreference: Name=\"{key}\"")).Split('\n').Select(l => int.TryParse(l.Trim(), out var v) ? v : (int?)null).FirstOrDefault(v => v != null) ?? 2; } catch (ProtocolException) { }
        await Try($"SetPreference: Name=\"{key}\" Value=\"3\" Reload=0");
        try
        {
            await SendAsync(string.Create(CultureInfo.InvariantCulture, $"Select: Start={c.Start:0.000000} End={c.End:0.000000} Track={c.Track} TrackCount=1 RelativeTo=ProjectStart"));
            // In Audacity's commands \n is a line break, also inside C:\Users\nina. Forward slashes mean the same to Windows.
            // A notice that is open in Audacity, such as the one at its first start, makes this fail while everything else works.
            try { await SendAsync($"Export2: Filename=\"{(OperatingSystem.IsWindows() ? path.Replace('\\', '/') : path)}\" NumChannels={channels}", 60 + (c.End - c.Start) / 5); }
            catch (ProtocolException e) when (e.Code == "AUDACITY") { throw new ProtocolException("Audacity could not save the sound. Close any window that is open in Audacity", "AUDACITY"); }
        }
        finally { await Try($"SetPreference: Name=\"{key}\" Value=\"{old}\" Reload=0"); }
        await Try("SelectNone:");
        if (new FileInfo(path) is not { Exists: true } f || f.Length <= (c.End - c.Start) * 8000) throw new ProtocolException("Audacity exported an empty file", "AUDACITY");
    }
}
