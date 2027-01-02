using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace DenCam.Core;

public enum TransferState { Queued, Active, Paused, Waiting, Failed, Verified }

public sealed class Transfer
{
    public required string SessionId { get; init; }
    public required string DeviceId { get; init; }
    public required ClipInfo Clip { get; init; }
    public TransferState State { get; internal set; }
    public string Detail { get; internal set; } = "";
    public long Received { get; internal set; }
    public double BytesPerSecond { get; internal set; }
    public string? Path { get; internal set; }
    internal long NotBefore, Deadline, SampleAt, SampleBytes, SlowSince, VerifiedAt = -1_000_000;
    internal int Failures;
}

/// <summary>Lens, zoom and format of every camera, saved under a name for the next gig in the same room.</summary>
public sealed class SavedSetup
{
    public sealed record Entry(string Name, string? LensId, double Zoom, JsonObject Format);
    public string Name { get; set; } = "";
    public Dictionary<string, Entry> Cameras { get; set; } = [];
}

public sealed class ObsSettings
{
    public bool Enabled { get; set; }
    public string Host { get; set; } = "127.0.0.1";
    public int Port { get; set; } = 4455;
    public bool FollowRecording { get; set; }
    /// <summary>Encrypted for the signed-in user, never plain text.</summary>
    public string Secret { get; set; } = "";
}

public sealed class StudioSettings
{
    public string Name { get; set; } = Environment.MachineName;
    public int Port { get; set; } = Protocol.DefaultPort;
    public bool AutoTransfer { get; set; } = true;
    public int ParallelTransfers { get; set; } = 4;
    public int PlannedMinutes { get; set; } = 120;
    public bool AlertSound { get; set; } = true;
    public string LastSessionName { get; set; } = "";
    public bool CheckForUpdates { get; set; } = true;
    public bool CopyWhileRecording { get; set; } = true;
    /// <summary>0 follows the bitrate of each phone.</summary>
    public int CopyLimitMBps { get; set; }
    public bool FinishAutomatically { get; set; } = true;
    /// <summary>Where recordings of the clean sound are saved by another program; empty when none was chosen.</summary>
    public string DjFolder { get; set; } = "";
    /// <summary>Where the clean sound comes from: off, audacity (Studio runs Audacity 3) or folder (any program that saves recordings there).</summary>
    public string SoundSource { get; set; } = "";
    public bool SoundThroughBreaks { get; set; }
    public bool JoinFiles { get; set; } = true;
    public bool KeepPieces { get; set; } = true;
    public bool EditFiles { get; set; } = true;
    public string NamePattern { get; set; } = FileNames.Standard;
    public string SetWord { get; set; } = "Set";
    public bool AskBeforePause { get; set; } = true;
    public bool ArmAutomatically { get; set; } = true;
    /// <summary>0 lets the window decide.</summary>
    public int TileColumns { get; set; }
    /// <summary>auto, smooth or saver; how good the preview pictures are.</summary>
    public string PreviewQuality { get; set; } = "auto";
    public int Revision { get; set; }
    public int BatteryWarning { get; set; } = 20;
    public int BatteryCritical { get; set; } = 10;
    public int StorageMargin { get; set; } = 15;
    public bool MuteWarnings { get; set; }
    public bool Shortcuts { get; set; }
    public List<SavedSetup> Setups { get; set; } = [];
    public ObsSettings Obs { get; set; } = new();
    public bool CueSound { get; set; }
    public bool PictureFeed { get; set; }
    public int FeedPort { get; set; } = 47810;
    public string FeedToken { get; set; } = "";
}

/// <summary>The session coordinator: TLS server, camera state, group start/stop, verified transfers and alerts.</summary>
public sealed partial class Studio : IAsyncDisposable
{
    sealed record TransferMemo(string State, string? Path);

    readonly string data;
    readonly CancellationTokenSource stopping = new();
    readonly Lock gate = new();
    readonly Dictionary<string, Camera> cameras = [];
    readonly Dictionary<string, Transfer> transfers = [];
    readonly Dictionary<string, TransferMemo> memory;
    readonly Dictionary<string, Severity> batteryLatch = [];
    readonly HashSet<string> weak = [];
    readonly ISecretProtector protector;
    readonly Queue<string> log = new();
    TcpListener? listener;
    int preAuth;

    public StudioIdentity Identity { get; }
    public PairingBook Pairing { get; }
    public SessionLibrary Sessions { get; }
    public Destination Destination { get; }
    public AlertBoard Alerts { get; } = new();
    public StudioSettings Settings { get; }
    public int Port { get; private set; }
    public bool TransfersPaused { get; private set; }
    /// <summary>Milliseconds on a clock that never jumps. The tick count of Windows moves in steps of 16 ms, which is too coarse to start cameras together.</summary>
    public static long Now => System.Diagnostics.Stopwatch.GetTimestamp() / (System.Diagnostics.Stopwatch.Frequency / 1000);

    public Studio(string dataDirectory, ISecretProtector protector)
    {
        data = dataDirectory;
        this.protector = protector;
        Directory.CreateDirectory(data);
        Settings = Files.ReadJson<StudioSettings>(P("settings.json")) ?? new();
        if (Settings.Revision < 2)
        {
            // Until 1.1 copying waited for the end of the session unless it was turned on. Now it is the normal way; turning it off again stays off.
            (Settings.Revision, Settings.CopyWhileRecording, Settings.CopyLimitMBps) = (2, true, 0);
            if (Settings.ParallelTransfers == 2) Settings.ParallelTransfers = 4;
        }
        if (Settings.SoundSource == "") Settings.SoundSource = Settings.DjFolder == "" ? "off" : "folder"; // it was looked for before there was a choice
        Identity = StudioIdentity.Load(P("identity.bin"), protector);
        Pairing = new(P("cameras.json"));
        Sessions = new(P("sessions"));
        Destination = new(P("destination.json"));
        memory = Files.ReadJson<Dictionary<string, TransferMemo>>(P("transfers.json")) ?? [];
        foreach (var c in Pairing.All) cameras[c.DeviceId] = new(c);
        LoadEvents();
        foreach (var s in Sessions.All) foreach (var c in s.Cameras) Reconcile(s, c.DeviceId, c.Manifest);
    }

    string P(string name) => Path.Combine(data, name);
    public void SaveSettings() => Files.WriteJson(P("settings.json"), Settings);
    public IReadOnlyList<Camera> Cameras { get { lock (gate) return [.. cameras.Values.OrderBy(c => c.Paired.PairedAt)]; } }
    public Camera? Find(string id) { lock (gate) return cameras.GetValueOrDefault(id); }
    public IReadOnlyList<Transfer> Transfers { get { lock (gate) return [.. transfers.Values]; } }
    /// <summary>Cameras that should be recording, each in its latest recording.</summary>
    public IReadOnlyList<SessionCamera> Expected => [.. Sessions.AllActive.Reverse().SelectMany(s => s.Cameras).Where(c => c.Started).DistinctBy(c => c.DeviceId)];
    /// <summary>The laptop must not fall asleep now. That includes a break, when the phones stay connected.</summary>
    public bool Awake => Working || Paused != null;
    public bool Working => Sessions.Active != null || Finishing || Transfers.Any(t => t.State == TransferState.Active);

    /// <summary>Kept in memory for the Diagnostics page and in studio.log, so the reason for a crash survives it.</summary>
    public void Log(string line)
    {
        lock (log)
        {
            log.Enqueue($"{DateTime.Now:HH:mm:ss} {line}");
            while (log.Count > 1000) log.Dequeue();
            try
            {
                var file = P("studio.log");
                if (new FileInfo(file) is { Exists: true, Length: > 2_000_000 }) File.Move(file, P("studio.old.log"), true);
                File.AppendAllText(file, $"{DateTime.Now:s} {line}{Environment.NewLine}");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }
    public IReadOnlyList<string> LogLines { get { lock (log) return [.. log]; } }

    // ---- server ----------------------------------------------------------------------

    public void Start()
    {
        listener = new TcpListener(IPAddress.IPv6Any, Settings.Port);
        listener.Server.DualMode = true;
        try { listener.Start(); }
        catch (SocketException) when (Settings.Port != 0)
        {
            Log($"Port {Settings.Port} is in use; choosing another");
            listener = new TcpListener(IPAddress.IPv6Any, 0);
            listener.Server.DualMode = true;
            listener.Start();
        }
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        _ = AcceptLoop();
        ResumeSound();
        _ = TickLoop();
        _ = FinishLoop();
    }

    public async ValueTask DisposeAsync()
    {
        await stopping.CancelAsync();
        listener?.Stop();
        foreach (var c in Cameras) c.Control?.Dispose();
        Audacity.Dispose();
    }

    async Task AcceptLoop()
    {
        while (!stopping.IsCancellationRequested)
        {
            TcpClient client;
            try { client = await listener!.AcceptTcpClientAsync(stopping.Token); }
            catch (OperationCanceledException) { return; }
            catch (SocketException) { continue; }
            catch (ObjectDisposedException) { return; }
            if (Volatile.Read(ref preAuth) > 64) { client.Dispose(); continue; }
            _ = Serve(client);
        }
    }

    async Task Serve(TcpClient client)
    {
        Channel? channel = null;
        Interlocked.Increment(ref preAuth);
        var counted = true;
        try
        {
            client.NoDelay = true;
            var tls = new SslStream(client.GetStream());
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(stopping.Token);
            limit.CancelAfter(TimeSpan.FromSeconds(10));
            await tls.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
            {
                ServerCertificate = Identity.Certificate,
                EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
            }, limit.Token);
            channel = new(tls);
            var hello = await Handshake(channel);
            Interlocked.Decrement(ref preAuth);
            counted = false;
            if (hello == null) return;
            var camera = Find(hello.Str("deviceId")!)!;
            switch (hello.Str("channel"))
            {
                case "control": await ServeControl(channel, camera, hello); break;
                case "preview": await ServePreview(channel, camera); break;
                case "transfer": await ServeTransfer(channel, camera); break;
            }
        }
        catch (Exception e) when (e is IOException or OperationCanceledException or AuthenticationException or ProtocolException or ObjectDisposedException or SocketException) { }
        catch (Exception e) { Log($"Connection failed: {e.GetType().Name} {e.Message}"); }
        finally
        {
            if (counted) Interlocked.Decrement(ref preAuth);
            channel?.Dispose();
            client.Dispose();
        }
    }

    async Task<JsonObject?> Handshake(Channel c)
    {
        var nonce = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));
        await c.SendAsync(new()
        {
            ["type"] = "CHALLENGE", ["protocol"] = new JsonObject { ["major"] = Protocol.Major, ["minor"] = Protocol.Minor },
            ["studioId"] = Identity.StudioId, ["studioName"] = Settings.Name, ["nonce"] = nonce,
        });
        var frame = await c.ReceiveAsync(TimeSpan.FromSeconds(10));
        var h = frame.Header;
        async Task<JsonObject?> Refuse(string code, string message)
        {
            Log($"Connection refused: {code}");
            await c.SendAsync(new() { ["type"] = "ERROR", ["code"] = code, ["message"] = message });
            return null;
        }
        if (frame.Type != "HELLO" || h.Str("deviceId") is not { } id || !Protocol.Hex32().IsMatch(id) || h.Str("channel") is not ("control" or "preview" or "transfer"))
            return await Refuse("BAD_REQUEST", "Unexpected message");
        if (h.Obj("protocol").Int("major") != Protocol.Major) return await Refuse("PROTOCOL_VERSION", "Studio and camera need the same major version. Update both apps.");
        if (!Protocol.VerifyHello(h.Str("channel")!, id, h.Str("publicKey") ?? "", h.Str("signature") ?? "", nonce, Identity.Fingerprint))
            return await Refuse("BAD_SIGNATURE", "The camera could not prove its identity");
        if (h.Obj("pairing") is { } p && h.Str("channel") == "control")
        {
            if (!Pairing.Redeem(p.Str("token"), p.Str("code"))) return await Refuse("PAIRING_REJECTED", "The pairing code is wrong or has expired");
            var paired = new PairedCamera(id, h.Str("publicKey")!, Clip(h.Str("name"), 40), Clip(h.Str("model"), 60), Clip(h.Str("platform"), 20), DateTimeOffset.UtcNow);
            Pairing.Enrol(paired);
            lock (gate) { if (cameras.TryGetValue(id, out var known)) known.Paired = paired; else cameras[id] = new(paired); }
            Log($"Paired {paired.Name}");
        }
        if (Pairing.Find(id) == null) return await Refuse("NOT_PAIRED", "This phone is not paired with this Studio");
        c.Limits = FrameLimits.PostAuth;
        await c.SendAsync(new() { ["type"] = "WELCOME", ["studioId"] = Identity.StudioId, ["studioName"] = Settings.Name, ["paired"] = true, ["heartbeatMs"] = 1500 });
        return h;
    }

    static string Clip(string? s, int max) => (s ?? "Camera") is var t && t.Length > max ? t[..max] : t;

    async Task ServeControl(Channel c, Camera camera, JsonObject hello)
    {
        camera.Attach(c);
        camera.Name = Clip(hello.Str("name"), 40);
        camera.Simulated = hello.Bool("simulated") == true;
        camera.LastHeard = Now;
        Log($"{camera.Name} connected");
        var pinger = Task.Run(async () =>
        {
            for (long n = 1; ; n++)
            {
                camera.Ping(n, Now);
                await c.SendAsync(new() { ["type"] = "PING", ["id"] = n });
                await Task.Delay(n < 8 ? 100 : 1500, c.Closed);
            }
        });
        try
        {
            while (true)
            {
                var f = await c.ReceiveAsync(TimeSpan.FromSeconds(15));
                camera.LastHeard = Now;
                var h = f.Header;
                switch (f.Type)
                {
                    case "PONG": camera.Pong(h.Int("id") ?? 0, h.Int("monoMs") ?? 0, Now); break;
                    case "STATE": if (camera.Accept(h)) OnState(camera); break;
                    case "HEALTH": camera.Health = h; break;
                    case "CAPABILITIES": camera.Capabilities = h; break;
                    case "MANIFEST": OnManifest(camera, h); break;
                    case "EVENT": Log($"{camera.Name}: {h.Str("severity")} {h.Str("code")} {h.Str("message")}"); break;
                    case "ACK" or "RESULT" when h.Str("commandId") is { } id:
                        lock (camera.Gate)
                            if (camera.Waiting.TryGetValue(id, out var w)) (f.Type == "ACK" ? w.Ack : w.Result).TrySetResult(h);
                        break;
                }
            }
        }
        finally
        {
            if (camera.Detach(c)) Log($"{camera.Name} disconnected");
            c.Dispose();
            try { await pinger; } catch (Exception e) when (e is OperationCanceledException or IOException or ObjectDisposedException) { }
        }
    }

    static async Task ServePreview(Channel c, Camera camera)
    {
        while (true)
        {
            var f = await c.ReceiveAsync();
            if (f.Type != "PREVIEW") continue;
            if (f.Body is [0xFF, 0xD8, ..]) camera.SetPreview(f.Body, (int)(f.Header.Int("rotation") ?? 0), Now, f.Header.Int("monoMs"));
            await c.SendAsync(new() { ["type"] = "PREVIEW_ACK", ["seq"] = f.Header.Int("seq") });
        }
    }

    // ---- commands -----------------------------------------------------------------------

    public async Task<Outcome> CommandAsync(Camera camera, string action, JsonObject? args = null, string? session = null, int timeoutMs = 15_000, long? expires = null)
    {
        if (camera.Control is not { } control) return Outcome.Offline;
        var id = Guid.NewGuid().ToString();
        var message = new JsonObject { ["type"] = "COMMAND", ["id"] = id, ["action"] = action, ["sessionId"] = session, ["args"] = args ?? [], ["expiresAtMonoMs"] = expires };
        var ack = new TaskCompletionSource<JsonObject>(TaskCreationOptions.RunContinuationsAsynchronously);
        var result = new TaskCompletionSource<JsonObject>(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (camera.Gate) camera.Waiting[id] = (ack, result);
        try
        {
            await control.SendAsync(message);
            JsonObject a;
            try { a = await ack.Task.WaitAsync(TimeSpan.FromSeconds(3)); }
            catch (TimeoutException)
            {
                await control.SendAsync(message); // same id, so a duplicate delivery is harmless
                a = await ack.Task.WaitAsync(TimeSpan.FromMilliseconds(timeoutMs));
            }
            if (a.Bool("accepted") != true) return new(false, a.Str("code"), a.Str("message"));
            var r = await result.Task.WaitAsync(TimeSpan.FromMilliseconds(timeoutMs));
            return new(r.Bool("ok") == true, r.Str("code"), r.Str("message"), r.Obj("data"));
        }
        catch (Exception e) when (e is TimeoutException) { return Outcome.NoAnswer; }
        catch (Exception e) when (e is OperationCanceledException or IOException or ObjectDisposedException) { return new(false, "OFFLINE", "The connection dropped before the camera confirmed"); }
        finally { lock (camera.Gate) camera.Waiting.Remove(id); }
    }

    public Task<(Camera Camera, Outcome Outcome)[]> PreflightAsync(IEnumerable<Camera> group) =>
        Task.WhenAll(group.Select(async c => (c, await CommandAsync(c, "PREPARE", new() { ["plannedMinutes"] = Settings.PlannedMinutes }))));

    /// <summary>Starts every given camera at one common moment and reports each real outcome. Never claims success for the group.
    /// Without a running set this begins the next one, in the open evening or in a new one. During a set the camera joins it.</summary>
    public async Task<SessionRecord> RecordAsync(string name, IReadOnlyList<Camera> group, string title = "")
    {
        SessionRecord main;
        var begun = false;
        List<Camera> again = [];
        lock (gate)
        {
            if (Sessions.Active is { } running)
            {
                main = running;
                // The phone closed the recording it stopped. Going on in the same set needs a new one, which shares everything else.
                again = [.. group.Where(c => !c.Busy && Sessions.AllActive.Any(s => s.Cameras.Any(x => x.DeviceId == c.Id && x.Started)))];
            }
            else
            {
                var extra = FileNames.Clean(title, "");
                (main, begun) = (Open(OpenEvent ?? BeginEvent(name.Trim()), extra == "" ? null : extra, null), true);
            }
        }
        if (begun) SoundStart(main);
        var fresh = group.Except(again).ToList();
        if (fresh.Count > 0 || begun) await StartAsync(main, fresh);
        if (again.Count == 0) return main;
        SessionRecord second;
        lock (gate)
        {
            foreach (var s in Sessions.AllActive)
            {
                foreach (var x in s.Cameras.Where(x => again.Any(c => c.Id == x.DeviceId))) (x.StopRequested, x.StopConfirmed) = (true, true);
                Sessions.Save(s);
            }
            second = Open(FindEvent(main.Event) ?? BeginEvent(main.Name), main.Title, main);
        }
        await StartAsync(second, again);
        CloseIfDone(main);
        return fresh.Count == 0 ? second : main;
    }

    SessionRecord Open(EventRecord e, string? title, SessionRecord? main)
    {
        var n = main == null ? NextSet(e) : main.Set ?? 1;
        var taken = Sessions.All.Select(x => x.Folder.ToLowerInvariant()).ToHashSet();
        var s = new SessionRecord
        {
            Id = Guid.NewGuid().ToString(), Name = e.Name, Started = DateTimeOffset.UtcNow, Active = true, PlannedMinutes = Settings.PlannedMinutes,
            Event = e.Id, Set = n, Title = title, StartClock = main == null ? null : SetClock(main),
            Folder = FileNames.Free($"{e.Folder}/Original files/{FileNames.Clean(Title(n, title))}", "", f => taken.Contains(f.ToLowerInvariant())),
        };
        Sessions.Save(s);
        return s;
    }

    /// <summary>The common start of a set on Studio's clock. Unknown after the computer restarted, unless a phone that still records knows it.</summary>
    double? SetClock(SessionRecord s)
    {
        if (s.StartClock is { } c && Math.Abs((Now - c) / 1000 - (DateTimeOffset.UtcNow - (GroupOf(s)?.First ?? s).Started).TotalSeconds) < 60) return c;
        return CommonStart(s);
    }

    async Task StartAsync(SessionRecord s, IReadOnlyList<Camera> group)
    {
        double? common;
        long start;
        lock (gate)
        {
            foreach (var c in group.Where(c => s.Cameras.All(x => x.DeviceId != c.Id)))
                s.Cameras = [.. s.Cameras, new() { DeviceId = c.Id, Name = c.Name, Model = c.Paired.Model, Folder = $"{s.Cameras.Count + 1:00}-{Protocol.Sanitise(c.Name)}" }];
            var slowest = group.Select(c => c.Clock?.Uncertainty ?? 0).DefaultIfEmpty().Max();
            start = Now + 1500 + (long)Math.Min(1500, slowest * 4);
            var known = s.StartClock != null || s.Cameras.Any(c => c.Started) || GroupOf(s)?.Sessions.Count > 1;
            common = known ? SetClock(s) : start;
            s.StartClock ??= common;
            Sessions.Save(s);
        }
        var title = s.Set > 1 || s.Title != null ? $"{s.Name}, {Title(s.Set ?? 1, s.Title)}" : s.Name;
        await Task.WhenAll(group.Select(async c =>
        {
            var clock = c.Clock;
            var at = clock is { } k ? (long)(start + k.Offset) : (long?)null;
            var o = await CommandAsync(c, "START_AT", new() { ["sessionName"] = title, ["startAtMonoMs"] = at }, s.Id, 15_000, at + 5000);
            var entry = s.Cameras.First(x => x.DeviceId == c.Id);
            double? late = null;
            lock (gate)
            {
                entry.Started = o.Ok || entry.Started;
                entry.StartMessage = o.Ok ? "" : o.Message ?? o.Code ?? "Did not start";
                if (o.Ok) (entry.StopRequested, entry.StopConfirmed) = (false, false);
                if (o.Ok && o.Data.Int("firstSampleMonoMs") is { } first && clock is { } k2)
                {
                    late = Math.Round(first - k2.Offset - start, 1);
                    (entry.StartOffsetMs, entry.ClockUncertaintyMs) = (common is { } zero ? Math.Round(first - k2.Offset - zero, 1) : null, Math.Round(k2.Uncertainty, 1));
                }
                Sessions.Save(s);
            }
            Log($"Start {c.Name}: {(o.Ok ? $"recording, {late} ms from target" : o.Code + " " + o.Message)}");
        }));
        // No camera confirmed and none might still be running: there is no session to keep open.
        bool over;
        lock (gate) over = s.Active && s.Cameras.All(c => !c.Started) && !s.Cameras.Any(c => Find(c.DeviceId) is { } cam && (cam.SessionId == s.Id && cam.Busy || cam.Link(Now) == LinkState.Offline));
        if (over) End(s);
    }

    /// <summary>The only way a recording ends in the records. When it was the last of its set, the clean sound ends too.</summary>
    void End(SessionRecord s)
    {
        lock (gate) { if (!s.Active) return; (s.Active, s.Stopped) = (false, DateTimeOffset.UtcNow); Sessions.Save(s); }
        if (Sessions.Active == null) SoundEnd(s);
    }

    /// <summary>What every camera said when it was told to stop, and whether something still records.</summary>
    public sealed record StopReport(bool Active, IReadOnlyList<SessionCamera> Cameras);

    /// <summary>Stops the given cameras, or all. An unreachable camera stays listed as unconfirmed and is stopped when it returns.
    /// The evening stays open, so this is also how a break begins.</summary>
    public async Task<StopReport?> StopAsync(IReadOnlyList<Camera>? only = null)
    {
        var running = Sessions.AllActive;
        if (running.Count == 0) return null;
        List<(SessionRecord Session, SessionCamera Camera)> work = [];
        lock (gate)
            foreach (var s in running)
            {
                foreach (var t in s.Cameras.Where(c => (c.Started || Find(c.DeviceId)?.SessionId == s.Id) && !c.StopConfirmed && (only == null || only.Any(o => o.Id == c.DeviceId)))) { t.StopRequested = true; work.Add((s, t)); }
                Sessions.Save(s);
            }
        await Task.WhenAll(work.Select(w => StopOne(w.Session, w.Camera)));
        foreach (var s in running) CloseIfDone(s);
        return new(running.Any(s => s.Active), [.. running.SelectMany(s => s.Cameras)]);
    }

    /// <summary>Stops everything and ends the evening.</summary>
    public async Task<StopReport?> StopAllAsync()
    {
        if (FindEvent(Sessions.Active?.Event) is { } e) Update(e, x => x.Closed = DateTimeOffset.Now);
        return await StopAsync();
    }

    async Task StopOne(SessionRecord s, SessionCamera t)
    {
        if (Find(t.DeviceId) is not { } camera) return;
        var o = await CommandAsync(camera, "STOP", null, s.Id, 45_000);
        lock (gate)
        {
            // INTERRUPTED and similar are definitive: the camera is not recording any more, but it was not a clean take.
            t.StopConfirmed = o.Ok || o.Code is not ("OFFLINE" or "NO_ANSWER");
            t.StopMessage = o.Ok ? "" : o.Message ?? o.Code ?? "";
            Sessions.Save(s);
        }
        Log($"Stop {t.Name}: {(o.Ok ? "complete" : o.Code + " " + o.Message)}");
    }

    void CloseIfDone(SessionRecord s)
    {
        lock (gate)
        {
            if (!s.Active || s.Cameras.Any(c => c.Started && !c.StopConfirmed)) return;
            foreach (var t in transfers.Values.Where(t => t.State == TransferState.Waiting)) t.NotBefore = 0; // what gave way to the recorder can go now
        }
        End(s);
        WriteSessionFile(s);
    }

    /// <summary>Lets the operator close a session whose missing camera will not return.</summary>
    public void ForceClose() { foreach (var s in Sessions.AllActive) End(s); }

    public async Task UnpairAsync(Camera c)
    {
        Pairing.Remove(c.Id);
        if (c.Control is { } control)
        {
            try { await control.SendAsync(new() { ["type"] = "ERROR", ["code"] = "REVOKED", ["message"] = "Studio removed this camera" }); } catch (Exception e) when (e is IOException or OperationCanceledException or ObjectDisposedException) { }
            control.Dispose();
        }
        lock (gate) cameras.Remove(c.Id);
    }

    // ---- reports from cameras ---------------------------------------------------------------

    void OnState(Camera c)
    {
        if (c.Busy && c.Direct) c.DirectSession = c.SessionId;
        if (!c.Busy || c.SessionId is not { } sid || Sessions.Find(sid) is not { } s) return;
        SessionCamera? entry;
        lock (gate)
        {
            entry = s.Cameras.FirstOrDefault(x => x.DeviceId == c.Id);
            if (entry == null) return;
            if (!entry.Started && c.RecState == "RECORDING") { entry.Started = true; entry.StartMessage = ""; Sessions.Save(s); }
            // The operator already stopped this take while the phone was out of reach.
            if (!entry.StopRequested || entry.StopConfirmed || c.RecState != "RECORDING" || stops.Contains(c.Id)) return;
            stops.Add(c.Id);
        }
        _ = Task.Run(async () => { try { await StopOne(s, entry); CloseIfDone(s); } finally { lock (gate) stops.Remove(c.Id); } });
    }
    readonly HashSet<string> stops = [];

    void OnManifest(Camera c, JsonObject m)
    {
        if (m.Str("sessionId") is not { } sid || !Protocol.Uuid().IsMatch(sid) || m.Str("studioId") != Identity.StudioId) return;
        c.Manifests[sid] = m;
        SessionRecord s;
        lock (gate)
        {
            // A session this Studio started but lost (new laptop profile, deleted library) is adopted from the phone's own record.
            s = Sessions.Find(sid) ?? new()
            {
                Id = sid, Name = Clip(m.Str("sessionName"), 120), Started = DateTimeOffset.FromUnixTimeMilliseconds(Math.Clamp(m.Int("startedUtcMs") ?? 0, 0, 4102444800000)),
                Folder = SessionLibrary.FolderName(m.Str("sessionName") ?? "", DateTimeOffset.FromUnixTimeMilliseconds(Math.Clamp(m.Int("startedUtcMs") ?? 0, 0, 4102444800000)), sid),
            };
            var entry = s.Cameras.FirstOrDefault(x => x.DeviceId == c.Id);
            if (entry == null) s.Cameras = [.. s.Cameras, entry = new() { DeviceId = c.Id, Name = c.Name, Model = c.Paired.Model, Started = true, Folder = $"{s.Cameras.Count + 1:00}-{Protocol.Sanitise(c.Name)}" }];
            entry.Manifest = SessionCamera.Merged(entry.Manifest, m);
            if (s.Active && entry.StopRequested && m.Str("state") is ("COMPLETE" or "INTERRUPTED")) entry.StopConfirmed = true;
            Sessions.Save(s);
        }
        Reconcile(s, c.Id, m);
        if (s.Active && s.Cameras.Any(x => x.StopRequested)) CloseIfDone(s);
    }

    // ---- transfers -----------------------------------------------------------------------------

    void Reconcile(SessionRecord s, string deviceId, JsonObject? manifest)
    {
        lock (gate)
            foreach (var clip in ClipInfo.From(manifest))
            {
                if (transfers.ContainsKey(clip.ClipId)) continue;
                var memo = memory.GetValueOrDefault(clip.ClipId);
                var t = new Transfer { SessionId = s.Id, DeviceId = deviceId, Clip = clip, Path = memo?.Path };
                t.State = memo?.State switch { "verified" => TransferState.Verified, "queued" => TransferState.Queued, "paused" => TransferState.Paused, _ => Settings.AutoTransfer || cameras.GetValueOrDefault(deviceId) is { Direct: true } ? TransferState.Queued : TransferState.Paused };
                if (t.State == TransferState.Verified) t.Received = clip.Bytes;
                transfers[clip.ClipId] = t;
            }
    }

    void Remember(Transfer t)
    {
        lock (gate)
        {
            memory[t.Clip.ClipId] = new(t.State switch { TransferState.Verified => "verified", TransferState.Paused => "paused", _ => "queued" }, t.Path);
            Files.WriteJson(P("transfers.json"), memory);
        }
    }

    public void Enqueue(IEnumerable<Transfer> items)
    {
        foreach (var t in items.Where(t => t.State is TransferState.Paused or TransferState.Failed or TransferState.Waiting)) { t.Failures = 0; t.NotBefore = 0; Set(t, TransferState.Queued); }
    }
    public void Pause(IEnumerable<Transfer> items)
    {
        foreach (var t in items.Where(t => t.State != TransferState.Verified)) { var active = t.State == TransferState.Active; Set(t, TransferState.Paused); if (active) Cancel(t); }
    }
    public void PauseAll(bool paused) { TransfersPaused = paused; if (paused) foreach (var t in Transfers.Where(t => t.State == TransferState.Active)) { Set(t, TransferState.Queued, "Paused"); Cancel(t); } }

    void Set(Transfer t, TransferState state, string detail = "") { t.State = state; t.Detail = detail; if (state != TransferState.Active) t.BytesPerSecond = 0; Remember(t); }
    void Cancel(Transfer t) { if (Find(t.DeviceId) is { } c) _ = CommandAsync(c, "CANCEL_TRANSFER", new() { ["clipId"] = t.Clip.ClipId }, t.SessionId); }

    /// <summary>For a phone with little storage: its footage goes first and leaves the phone once it is verified here.</summary>
    public async Task<Outcome> SetDirectAsync(Camera c, bool on)
    {
        var o = await CommandAsync(c, "SET_DIRECT", new() { ["on"] = on });
        if (o.Ok && on && c.Busy) Enqueue(Transfers.Where(t => t.DeviceId == c.Id && t.SessionId == c.SessionId));
        return o;
    }

    /// <summary>A direct phone still lists a file that is verified here: its receipt got lost. Asking again makes Studio check its own copy and repeat the receipt.</summary>
    void RepeatLostReceipts(long now)
    {
        foreach (var c in Cameras.Where(c => c.Direct && c.Connected && c.DirectSession != null))
        {
            var listed = c.Manifests.GetValueOrDefault(c.DirectSession!).Arr("clips").Select(k => (k as JsonObject).Str("clipId")).ToHashSet();
            foreach (var t in Transfers.Where(t => t.State == TransferState.Verified && listed.Contains(t.Clip.ClipId) && now - t.VerifiedAt > 20_000)) Set(t, TransferState.Queued);
        }
    }

    /// <summary>Footage of the latest recording that a direct phone still holds.</summary>
    public long WaitingSeconds(Camera c) => c.DirectSession is { } sid ? Transfers.Where(t => t.DeviceId == c.Id && t.SessionId == sid && t.State != TransferState.Verified).Sum(t => t.Clip.DurationMs) / 1000 : 0;

    string? yielding;
    /// <summary>From this much waiting footage on, a phone with little storage gets the network for itself.</summary>
    public int LagSeconds { get; set; } = 30;

    void Schedule(long now)
    {
        RepeatLostReceipts(now);
        var direct = Cameras.Where(c => c.Direct && c.Connected).ToDictionary(c => c.Id);
        var all = Transfers;
        foreach (var t in all.Where(t => t.State == TransferState.Active && now > t.Deadline)) Retry(t, "No data arrived", now);
        var pending = all.Where(t => t.State is TransferState.Queued or TransferState.Waiting).OrderBy(t => !direct.ContainsKey(t.DeviceId)).ThenBy(t => t.Clip.Seq).ToList();
        // Every phone copies at once, but one with little storage must not fall behind: the others step aside until it has caught up.
        var behind = TransfersPaused || Destination.Check().Status != DestinationStatus.Ready ? null
            : Cameras.FirstOrDefault(c => direct.ContainsKey(c.Id) && c.State.Obj("transfers").Str("held") == null && WaitingSeconds(c) > (yielding == c.Id ? LagSeconds / 2 : LagSeconds));
        yielding = behind?.Id;
        var yield = behind == null ? null : $"Waits for {behind.Name}, which has little storage";
        if (yield != null) foreach (var t in all.Where(t => t.State == TransferState.Active && !direct.ContainsKey(t.DeviceId))) { Set(t, TransferState.Waiting, yield); Cancel(t); }
        if (pending.Count == 0) return;
        var (status, _) = Destination.Check(pending.Max(t => t.Clip.Bytes));
        var recording = RecordingNow;
        var drive = status switch
        {
            DestinationStatus.Ready => null,
            DestinationStatus.NotChosen => "Choose where to save footage",
            DestinationStatus.LowSpace => "The drive is full",
            DestinationStatus.WrongDrive => "A different drive is connected",
            DestinationStatus.NotWritable => "The folder is not writable",
            _ => "The drive is not connected",
        };
        var active = all.Count(t => t.State == TransferState.Active && !direct.ContainsKey(t.DeviceId));
        var usedDevices = all.Where(t => t.State == TransferState.Active).Select(t => t.DeviceId).ToHashSet();
        foreach (var t in pending)
        {
            var camera = Find(t.DeviceId);
            var straight = direct.ContainsKey(t.DeviceId);
            var gentle = recording && (Settings.CopyWhileRecording || straight);
            var why = (TransfersPaused ? "Paused" : recording && !gentle ? "Waits until recording ends" : drive ?? (straight ? null : yield)) ?? (camera is not { Connected: true } ? "Waits for the camera" : gentle && HoldBack(camera) is { } held ? held : now < t.NotBefore ? t.Detail : null);
            if (why != null) { t.State = TransferState.Waiting; t.Detail = why; continue; }
            t.State = TransferState.Queued;
            t.Detail = "";
            if (!straight && active >= Settings.ParallelTransfers || !usedDevices.Add(t.DeviceId)) continue;
            if (!straight) active++;
            (t.State, t.Deadline, t.SampleAt, t.SampleBytes, t.SlowSince) = (TransferState.Active, now + 15_000, now, t.Received, 0);
            _ = Request(camera!, t, gentle);
        }
    }

    public bool RecordingNow => Sessions.Active != null || Cameras.Any(c => c.Busy && c.Connected);

    /// <summary>Reasons to leave a recording phone alone. The phone checks again by itself.</summary>
    static string? HoldBack(Camera c) => !c.Busy ? null
        : !c.Can("copy-while-recording") ? "Waits until recording ends"
        : c.State.Obj("transfers").Str("held") is { } held ? $"Recording first: {held}"
        : !c.Direct && (c.Clock?.Uncertainty ?? 999) > 100 ? "Recording first: the connection is weak" : null;

    async Task Request(Camera camera, Transfer t, bool gentle)
    {
        // By itself: three times the speed at which the phone fills up, so that it can catch up after a lost connection.
        var limit = Math.Max(Settings.CopyLimitMBps * 1_000_000L, camera.Direct || Settings.CopyLimitMBps == 0 ? Math.Max(6_000_000, (camera.State.Obj("format").Int("bitrate") ?? 0) / 8 * 3) : 0);
        var o = await CommandAsync(camera, "TRANSFER", new() { ["clipId"] = t.Clip.ClipId, ["whileRecording"] = gentle, ["maxBytesPerSec"] = limit }, t.SessionId);
        if (o.Ok || t.State != TransferState.Active) return;
        if (o.Code == "UNKNOWN_CLIP") Set(t, TransferState.Failed, "The clip is no longer on the phone");
        else Retry(t, o.Message ?? "The camera refused", Now);
    }

    void Retry(Transfer t, string why, long now)
    {
        lock (gate)
        {
            if (t.State != TransferState.Active) return;
            if (RecordingNow) // giving way to the recorder is not a failure
            {
                t.NotBefore = now + (Find(t.DeviceId) is { Direct: true } ? 3_000 : 30_000);
                Set(t, TransferState.Waiting, why);
            }
            else
            {
                t.Failures++;
                t.NotBefore = now + Math.Min(60_000, 1000L << Math.Min(6, t.Failures));
                Set(t, t.Failures >= 12 ? TransferState.Failed : TransferState.Waiting, why);
            }
        }
        Log($"Transfer {t.Clip.File}: {why}");
    }

    async Task ServeTransfer(Channel c, Camera camera)
    {
        var begin = (await c.ReceiveAsync(TimeSpan.FromSeconds(10))).Header;
        var id = begin.Str("clipId") ?? "";
        Transfer? t;
        lock (gate) t = transfers.GetValueOrDefault(id);
        async Task Fail(string code, string message, bool retryable = true)
        {
            await c.SendAsync(new() { ["type"] = "UPLOAD_ERROR", ["clipId"] = id, ["code"] = code, ["message"] = message, ["retryable"] = retryable });
            if (t != null) Retry(t, message, Now);
        }
        if (begin.Str("type") != "UPLOAD_BEGIN" || t == null || t.DeviceId != camera.Id || t.State != TransferState.Active || t.SessionId != begin.Str("sessionId") ||
            t.Clip.Bytes != begin.Int("bytes") || t.Clip.Sha256 != begin.Str("sha256") || Sessions.Find(t.SessionId) is not { } session)
        {
            t = null;
            await Fail("NOT_REQUESTED", "This upload was not requested", false);
            return;
        }
        var entry = session.Cameras.First(x => x.DeviceId == camera.Id);
        try
        {
            if (Destination.Check(t.Clip.Bytes).Status != DestinationStatus.Ready) { await Fail("DESTINATION", "The drive is not ready"); return; }
            var folder = Destination.Resolve(session.Folder, "cameras", entry.Folder);
            var final = Destination.Resolve(session.Folder, "cameras", entry.Folder, t.Clip.File);
            if (File.Exists(final))
            {
                // Copied earlier, for example before Studio's records were reset. Same content is accepted, different content is never replaced.
                if (new FileInfo(final).Length != t.Clip.Bytes || HashFile(final) != t.Clip.Sha256) { t.Failures = 99; await Fail("FILE_EXISTS", "A different file with this name already exists", false); return; }
                await Verified(final);
                return;
            }
            // The separate file was removed after it went into a finished one, and only the phone's receipt was lost.
            if (t.Path is { } whole && whole != final && Joined(t) && File.Exists(whole)) { await Verified(whole, false); return; }
            using var part = new PartialFile(final, t.Clip);
            t.Received = part.Offset;
            await c.SendAsync(new() { ["type"] = "UPLOAD_STATUS", ["clipId"] = id, ["offset"] = part.Offset });
            while (true)
            {
                var f = await c.ReceiveAsync(TimeSpan.FromSeconds(20));
                if (t.State != TransferState.Active) return;
                if (f.Type == "UPLOAD_END") break;
                if (f.Type != "CHUNK") continue;
                if (Destination.Check().Status is DestinationStatus.Missing or DestinationStatus.WrongDrive) { await Fail("DESTINATION", "The drive was disconnected"); return; }
                part.Append(f.Header.Int("offset") ?? -1, f.Body, f.Header.Str("sha256") ?? "");
                var now = Now;
                (t.Received, t.Deadline) = (part.Offset, now + 25_000);
                if (now - t.SampleAt > 1000) { t.BytesPerSecond = (t.Received - t.SampleBytes) * 1000.0 / (now - t.SampleAt); (t.SampleAt, t.SampleBytes) = (now, t.Received); t.SlowSince = t.BytesPerSecond > 1_000_000 || RecordingNow ? 0 : t.SlowSince == 0 ? now : t.SlowSince; }
                await c.SendAsync(new() { ["type"] = "CHUNK_ACK", ["clipId"] = id, ["offset"] = part.Offset });
            }
            t.Deadline = Now + 600_000; // hashing several GB on a slow drive takes a while
            part.Finish();
            await Verified(final);
        }
        catch (ProtocolException e) { await Fail(e.Code, e.Message); }
        catch (UnauthorizedAccessException) { await Fail("DESTINATION", "The folder is not writable"); }
        catch (Exception e) when (e is IOException or OperationCanceledException or ObjectDisposedException)
        {
            Retry(t, Destination.Check().Status == DestinationStatus.Ready ? "The connection dropped; it will resume" : "The drive was disconnected", Now);
        }

        async Task Verified(string path, bool separate = true)
        {
            t.Path = path;
            t.Received = t.Clip.Bytes;
            t.VerifiedAt = Now;
            Set(t, TransferState.Verified);
            if (separate) Files.WriteJson(Path.Combine(Path.GetDirectoryName(path)!, "camera-manifest.json"), entry.Manifest);
            WriteSessionFile(session);
            Log($"Verified {entry.Folder}/{t.Clip.File}");
            await c.SendAsync(new() { ["type"] = "VERIFIED", ["clipId"] = id, ["sha256"] = t.Clip.Sha256 });
        }
    }

    static string HashFile(string path) { using var f = File.OpenRead(path); return Convert.ToHexStringLower(SHA256.HashData(f)); }

    public void WriteSessionFile(SessionRecord s)
    {
        try
        {
            if (Destination.Check().Status is not (DestinationStatus.Ready or DestinationStatus.LowSpace)) return;
            lock (gate) Files.WriteJson(Destination.Resolve(s.Folder, "session.json"), s);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log($"session.json not written: {e.Message}"); }
    }

    public Task<Outcome> DeleteVerifiedAsync(Camera c, SessionRecord s) =>
        CommandAsync(c, "DELETE_VERIFIED", new() { ["clipIds"] = new JsonArray([.. Transfers.Where(t => t.SessionId == s.Id && t.DeviceId == c.Id && t.State == TransferState.Verified && File.Exists(t.Path)).Select(t => (JsonNode)t.Clip.ClipId)]) }, s.Id);

    /// <summary>Imports a folder exported on the phone. Every file is checked against the manifest before it is copied.</summary>
    public async Task<string> ImportFolderAsync(string folder)
    {
        if (Files.ReadJson<JsonObject>(Path.Combine(folder, "manifest.json")) is not { } m || m.Str("sessionId") is not { } sid || !Protocol.Uuid().IsMatch(sid)) return "This folder has no DenCam manifest.json";
        if (Destination.Check().Status != DestinationStatus.Ready) return "The destination drive is not ready";
        var known = Transfers.Where(t => t.SessionId == sid).ToDictionary(t => t.Clip.ClipId);
        int copied = 0, skipped = 0, bad = 0;
        SessionRecord s;
        SessionCamera? entry;
        lock (gate)
        {
            var at = DateTimeOffset.FromUnixTimeMilliseconds(Math.Clamp(m.Int("startedUtcMs") ?? 0, 0, 4102444800000));
            s = Sessions.Find(sid) ?? new() { Id = sid, Name = Clip(m.Str("sessionName"), 120), Started = at, Folder = SessionLibrary.FolderName(m.Str("sessionName") ?? "", at, sid) };
            var ids = ClipInfo.From(m).Select(c => c.ClipId).ToHashSet();
            entry = s.Cameras.FirstOrDefault(c => ClipInfo.From(c.Manifest).Any(x => ids.Contains(x.ClipId)));
            if (entry == null) s.Cameras.Add(entry = new() { DeviceId = "import-" + ids.FirstOrDefault(), Name = "Imported", Started = true, StopConfirmed = true, Folder = $"{s.Cameras.Count + 1:00}-Imported", Manifest = m });
            Sessions.Save(s);
        }
        Reconcile(s, entry.DeviceId, m);
        foreach (var clip in ClipInfo.From(m))
        {
            Transfer t;
            lock (gate) t = transfers[clip.ClipId];
            var source = Path.Combine(folder, clip.File);
            if (t.State == TransferState.Verified && File.Exists(t.Path)) { skipped++; continue; }
            if (!File.Exists(source) || new FileInfo(source).Length != clip.Bytes) { bad++; continue; }
            var target = Destination.Resolve(s.Folder, "cameras", entry.Folder, clip.File);
            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            if (!File.Exists(target))
            {
                await using (var from = File.OpenRead(source))
                await using (var to = File.Create(target + ".import")) { await from.CopyToAsync(to); to.Flush(true); }
                if (HashFile(target + ".import") != clip.Sha256) { File.Delete(target + ".import"); bad++; continue; }
                File.Move(target + ".import", target);
            }
            else if (HashFile(target) != clip.Sha256) { bad++; continue; }
            (t.Path, t.Received) = (target, clip.Bytes);
            Set(t, TransferState.Verified);
            copied++;
        }
        WriteSessionFile(s);
        return $"{copied} imported, {skipped} already there, {bad} missing or damaged";
    }

    // ---- supervision -----------------------------------------------------------------------------

    async Task TickLoop()
    {
        while (!stopping.IsCancellationRequested)
        {
            try { Schedule(Now); AdjustPreviews(Now); WatchSound(Now); Alerts.Update(Conditions(Now), Now); }
            catch (Exception e) { Log($"Tick: {e.GetType().Name} {e.Message}"); }
            try { await Task.Delay(500, stopping.Token); } catch (OperationCanceledException) { return; }
        }
    }

    internal List<(string, string, Severity, string)> Conditions(long now)
    {
        List<(string, string, Severity, string)> list = [];
        var session = Sessions.Active;
        var entries = Sessions.AllActive.SelectMany(s => s.Cameras).ToList();
        var remaining = session == null ? 0 : session.PlannedMinutes - (DateTimeOffset.UtcNow - session.Started).TotalMinutes;
        foreach (var c in Cameras)
        {
            void Add(string key, Severity s, string m) => list.Add(($"{c.Id}/{key}", c.Name, s, m));
            var entry = entries.LastOrDefault(x => x.DeviceId == c.Id);
            var expected = entry is { Started: true, StopRequested: false };
            var link = c.Link(now);
            var state = c.State;
            if (link == LinkState.Offline)
            {
                if (entry is { StopRequested: true, StopConfirmed: false }) Add("stop", Severity.Critical, "Stop is not confirmed. Stop it on the phone, or bring it back into range.");
                else if (expected || c.Busy) Add("offline", Severity.Critical, !c.Direct ? "Connection lost while recording. The phone keeps recording locally; its current state is unknown."
                    : $"Connection lost while recording. The phone keeps recording and stores the footage itself{(c.Health.Int("estimatedMinutesRemaining") is { } left ? $", with room for about {left} minutes" : "")}. Bring it back into range.");
                continue;
            }
            if (link == LinkState.Stale) Add("stale", Severity.Warning, $"No status for {(now - c.LastHeard) / 1000} s");
            var error = state.Obj("error").Str("message");
            if (c.RecState is "INTERRUPTED" or "ERROR") Add("state", Severity.Critical, (c.RecState == "ERROR" ? "Camera problem. " : "Recording was interrupted. ") + error);
            else if (expected && !c.Busy && c.State != null) Add("state", Severity.Critical, "This camera is not recording.");
            else if (state.Obj("error").Str("code") == "PREVIOUS_INTERRUPTED") Add("previous", Severity.Warning, error ?? "The previous recording was interrupted");
            var rec = state.Obj("recording");
            if (c.RecState == "RECORDING" && rec.Int("lastSampleAgeMs") > 3000) Add("stall", Severity.Critical, "The recorder is not receiving new video.");
            if (rec.Int("dropped") > 0) Add("dropped", rec.Int("dropped") > 90 ? Severity.Critical : Severity.Warning, $"{rec.Int("dropped")} frames dropped in this recording");
            foreach (var flag in state.Arr("flags").Strings())
                if (flag == "APP_HIDDEN") Add("hidden", c.Paired.Platform == "ios" ? Severity.Critical : Severity.Warning, "DenCam is not on screen on this phone.");
                else if (flag == "AUDIO_LOST") Add("audio", Severity.Warning, "Scratch audio stopped. Video continues.");
            if (state.Obj("preview") is { } p && p.Str("mode") != "off" && c.PreviewAt > 0 && now - c.PreviewAt > 6000 && c.State.Bool("armed") == true)
                Add("preview", Severity.Warning, $"Preview frozen for {(now - c.PreviewAt) / 1000} s. Recording status is separate.");
            var h = c.Health;
            if (h.Obj("battery").Int("percent") is { } battery && h.Obj("battery").Bool("charging") != true)
            {
                // Hysteresis: clear only after the level recovered by five points.
                batteryLatch.TryGetValue(c.Id, out var latched);
                var level = battery < Settings.BatteryCritical || latched == Severity.Critical && battery < Settings.BatteryCritical + 5 ? Severity.Critical : battery < Settings.BatteryWarning || latched >= Severity.Warning && battery < Settings.BatteryWarning + 5 ? Severity.Warning : Severity.Info;
                batteryLatch[c.Id] = level;
                if (level > Severity.Info) Add("battery", level, $"Battery at {battery} % and not charging");
            }
            else batteryLatch.Remove(c.Id);
            if (c.Direct)
            {
                // Free space hardly matters here; what counts is whether the footage leaves the phone as fast as it is made.
                var behind = WaitingSeconds(c);
                if (h.Int("estimatedMinutesRemaining") is { } room and < 3 && c.Busy) Add("storage", Severity.Critical, $"Footage does not leave the phone fast enough, and it has room for only about {room} minutes. Move it closer to the router.");
                else if (behind > 60) Add("behind", Severity.Warning, $"{behind} seconds of footage still wait on the phone. They are safe there, but sending does not keep up.");
            }
            else if (h.Int("estimatedMinutesRemaining") is { } minutes)
                if (minutes < 10) Add("storage", Severity.Critical, $"About {minutes} minutes of storage left");
                else if (minutes < Math.Max(session == null ? Settings.PlannedMinutes : remaining, 0) + Settings.StorageMargin) Add("storage", Severity.Warning, $"About {minutes} minutes of storage left, less than planned");
            if (h.Str("thermal") is "critical") Add("thermal", Severity.Critical, "The phone is overheating and may stop.");
            else if (h.Str("thermal") is "serious") Add("thermal", Severity.Warning, "The phone is hot.");
            // Hysteresis again: a signal at the edge must not make the alert blink.
            var (rssi, lag, was) = (h.Obj("network").Int("rssi"), c.Clock?.Uncertainty ?? 0, weak.Contains(c.Id));
            if (lag > (was ? 80 : 150) || rssi < (was ? -73 : -78))
            {
                weak.Add(c.Id);
                Add("link", Severity.Warning, $"Weak connection{(rssi == null ? "" : $" ({rssi} dBm)")}. Recording is not affected; pictures and copying may be slow.");
            }
            else weak.Remove(c.Id);
            if (c.SessionId is { } sid && c.Manifests.GetValueOrDefault(sid).Arr("corrupt").Count > 0) Add("corrupt", Severity.Critical, "The last segment was damaged. Earlier segments are safe.");
        }
        var pending = Transfers.Where(t => t.State != TransferState.Verified && t.State != TransferState.Paused).ToList();
        if ((Cameras.Any(c => c.Direct && c.Connected) || pending.Count > 0 && (session == null || Settings.CopyWhileRecording)) && Destination.Check().Status is var d && d is not DestinationStatus.Ready)
            list.Add(("destination", "Transfers", d == DestinationStatus.NotChosen ? Severity.Warning : Severity.Critical, d switch
            {
                DestinationStatus.NotChosen => "Choose where to save footage.",
                DestinationStatus.WrongDrive => "A different drive is connected at the saved location. Nothing is written to it.",
                DestinationStatus.LowSpace => "The footage drive is nearly full.",
                DestinationStatus.NotWritable => "The footage folder is not writable.",
                _ => "The footage drive is not connected. Recordings are safe on the phones.",
            }));
        if (pending.Any(t => t.State == TransferState.Failed)) list.Add(("transfer-failed", "Transfers", Severity.Warning, "Some clips could not be copied. They are still on the phones."));
        if (Transfers.Any(t => t.State == TransferState.Active && t.SlowSince > 0 && now - t.SlowSince > 30_000)) list.Add(("transfer-slow", "Transfers", Severity.Warning, "Copying is slow, under 8 Mb/s. Move the phones closer to the router, or copy at home."));
        if (HostConditions != null) list.AddRange(HostConditions());
        list.AddRange(SoundConditions());
        return list;
    }

    // ---- diagnostics --------------------------------------------------------------------------------

    /// <summary>Plain text, without addresses, tokens or keys.</summary>
    public string Diagnostics(string version)
    {
        var w = new StringWriter();
        w.WriteLine($"DenCam Studio {version}, protocol {Protocol.Major}.{Protocol.Minor}, {Environment.OSVersion}");
        w.WriteLine($"Destination: {Destination.Check().Status}, {Destination.FileSystem}");
        foreach (var c in Cameras)
            w.WriteLine($"{c.Name} | {c.Paired.Model} | {c.Link(Now)} | {c.RecState} | clock ±{c.Clock?.Uncertainty:0.0} ms | {c.Health?.ToJsonString()}");
        foreach (var g in Transfers.GroupBy(t => t.State)) w.WriteLine($"Transfers {g.Key}: {g.Count()}");
        foreach (var l in LogLines) w.WriteLine(l);
        return Redact(w.ToString());
    }

    static string Redact(string s) => System.Text.RegularExpressions.Regex.Replace(s, @"\b(\d{1,3}\.){3}\d{1,3}\b|\b[0-9a-f]{32,64}\b", "[redacted]");

    /// <summary>Studio's own report plus the recent log of every phone that is connected.</summary>
    public async Task<string> ReportAsync(string version)
    {
        var logs = await Task.WhenAll(Cameras.Where(c => c.Connected && c.Can("diagnostics")).Select(async c =>
        {
            var o = await CommandAsync(c, "DIAGNOSTICS");
            return Redact($"\n--- {c.Name}, phone log\n{(o.Ok ? string.Join("\n", o.Data.Arr("lines").Strings()) : o.Message ?? "no answer")}");
        }));
        return string.Join("\n", [Diagnostics(version), .. logs]);
    }
}
