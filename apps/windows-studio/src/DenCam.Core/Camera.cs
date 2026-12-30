using System.Net.Security;
using System.Text.Json.Nodes;

namespace DenCam.Core;

public enum LinkState { Offline, Stale, Online }

public sealed record Outcome(bool Ok, string? Code, string? Message, JsonObject? Data = null)
{
    public static readonly Outcome Offline = new(false, "OFFLINE", "Camera is not connected");
    public static readonly Outcome NoAnswer = new(false, "NO_ANSWER", "The camera did not confirm in time");
}

/// <summary>One authenticated connection. Writes are serialised and time-limited so a dead peer cannot hold a caller.</summary>
public sealed class Channel(SslStream stream) : IDisposable
{
    readonly SemaphoreSlim writing = new(1);
    readonly CancellationTokenSource closed = new();
    public FrameLimits Limits = FrameLimits.PreAuth;
    public CancellationToken Closed => closed.Token;

    public async Task SendAsync(JsonObject header, ReadOnlyMemory<byte> body = default)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(closed.Token);
        limit.CancelAfter(TimeSpan.FromSeconds(10));
        await writing.WaitAsync(limit.Token);
        try { await stream.WriteAsync(Frames.Encode(header, body.Span), limit.Token); await stream.FlushAsync(limit.Token); }
        catch { Dispose(); throw; }
        finally { writing.Release(); }
    }

    public async Task<Frame> ReceiveAsync(TimeSpan? timeout = null)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(closed.Token);
        if (timeout is { } t) limit.CancelAfter(t);
        return await Frames.ReadAsync(stream, Limits, limit.Token);
    }

    public void Dispose()
    {
        if (closed.IsCancellationRequested) return;
        closed.Cancel();
        stream.Dispose();
    }
}

/// <summary>Everything Studio knows about one phone. The last report survives a disconnect and is shown with its age.</summary>
public sealed class Camera(PairedCamera paired)
{
    readonly Dictionary<long, long> pings = [];
    readonly List<(double Rtt, double Offset)> clock = [];
    internal readonly Dictionary<string, (TaskCompletionSource<JsonObject> Ack, TaskCompletionSource<JsonObject> Result)> Waiting = [];
    internal readonly Lock Gate = new();
    internal Channel? Control;
    long lastSeq;

    public PairedCamera Paired { get; internal set; } = paired;
    public string Id => Paired.DeviceId;
    public string Name { get; set; } = paired.Name;
    public bool Simulated { get; internal set; }
    public JsonObject? State { get; private set; }
    public JsonObject? Health { get; internal set; }
    public JsonObject? Capabilities { get; internal set; }
    public Dictionary<string, JsonObject> Manifests { get; } = [];
    public long LastHeard { get; internal set; }
    public byte[]? Preview { get; private set; }
    public long PreviewAt { get; private set; }
    public int PreviewRotation { get; private set; }
    public long PreviewCount { get; private set; }
    /// <summary>Open framing views of this camera; each asks the phone for the better picture.</summary>
    internal int Viewers;
    /// <summary>OBS is reading this picture until then.</summary>
    internal long LiveUntil, PreviewAskedAt;

    public bool Connected => Control != null;
    public string RecState => State.Str("state") ?? "OFFLINE";
    public bool Busy => RecState is "START_PENDING" or "RECORDING" or "STOP_PENDING" or "FINALISING";
    public bool Armed => State.Bool("armed") == true;
    /// <summary>Functions newer than protocol 1.0 are used only when the phone lists them.</summary>
    public bool Can(string feature) => Capabilities.Arr("features").Strings().Contains(feature);
    /// <summary>Sends every file straight here and deletes it from the phone once it is verified. The phone keeps this setting.</summary>
    public bool Direct => State.Bool("direct") == true;
    /// <summary>The latest recording made this way; its files should all leave the phone.</summary>
    internal string? DirectSession;
    public string? SessionId => State.Str("sessionId");

    public LinkState Link(long now) => !Connected || now - LastHeard > 12_000 ? LinkState.Offline : now - LastHeard > 5_000 ? LinkState.Stale : LinkState.Online;

    internal bool Accept(JsonObject state)
    {
        var seq = state.Int("seq") ?? 0;
        if (seq <= lastSeq) return false;
        lastSeq = seq;
        State = state;
        return true;
    }

    internal void Attach(Channel c)
    {
        lock (Gate) { Control?.Dispose(); Control = c; lastSeq = 0; pings.Clear(); clock.Clear(); }
    }

    internal bool Detach(Channel c)
    {
        lock (Gate)
        {
            if (Control != c) return false;
            Control = null;
            foreach (var w in Waiting.Values) { w.Ack.TrySetCanceled(); w.Result.TrySetCanceled(); }
            Waiting.Clear();
            return true;
        }
    }

    readonly Queue<long> arrivals = [];
    /// <summary>How old the newest picture was when it arrived. Null until the clocks are compared.</summary>
    public double? PreviewDelayMs { get; private set; }
    /// <summary>Pictures per second that really arrived, over the last two seconds.</summary>
    public double PreviewRate { get { var now = Studio.Now; lock (arrivals) return arrivals.Count(t => now - t <= 2000) / 2.0; } }

    /// <summary>A new picture has arrived. Raised on a network thread.</summary>
    public event Action? PreviewArrived;

    internal void SetPreview(byte[] jpeg, int rotation, long now, long? takenAt = null)
    {
        Preview = jpeg;
        PreviewRotation = rotation;
        PreviewAt = now;
        PreviewCount++;
        lock (arrivals) { arrivals.Enqueue(now); while (arrivals.Count > 80) arrivals.Dequeue(); }
        PreviewDelayMs = takenAt is { } t && Clock is { } k ? Math.Max(0, now - (t - k.Offset)) : null;
        PreviewArrived?.Invoke();
    }

    internal void Ping(long id, long now) { lock (Gate) { pings[id] = now; if (pings.Count > 32) pings.Remove(pings.Keys.Min()); } }
    internal void Pong(long id, long mono, long now)
    {
        lock (Gate)
        {
            if (!pings.Remove(id, out var sent)) return;
            clock.Add((now - sent, mono - (sent + now) / 2.0));
            if (clock.Count > 16) clock.RemoveAt(0);
        }
    }

    /// <summary>phoneMono - studioMono from the fastest recent round trip, and its uncertainty.</summary>
    public (double Offset, double Uncertainty)? Clock
    {
        get { lock (Gate) { if (clock.Count == 0) return null; var best = clock.MinBy(c => c.Rtt); return (best.Offset, best.Rtt / 2); } }
    }
}
