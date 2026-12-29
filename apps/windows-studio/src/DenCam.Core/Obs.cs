using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace DenCam.Core;

public enum ObsState { Off, Connecting, Connected, Failed }

/// <summary>Talks to OBS Studio through its built-in WebSocket server (protocol 5). Optional: nothing in a session waits for it.</summary>
public sealed class ObsLink : IDisposable
{
    readonly Lock gate = new();
    readonly Dictionary<string, TaskCompletionSource<JsonObject>> waiting = [];
    readonly SemaphoreSlim writing = new(1);
    ClientWebSocket? socket;
    CancellationTokenSource? stop;

    public ObsState State { get; private set; }
    public string Problem { get; private set; } = "";
    public bool Recording { get; private set; }
    public bool Streaming { get; private set; }
    public Action<string> Log { get; set; } = _ => { };

    public void Connect(string host, int port, string password)
    {
        Disconnect();
        var cancel = stop = new();
        (State, Problem) = (ObsState.Connecting, "");
        _ = Task.Run(async () =>
        {
            while (!cancel.IsCancellationRequested)
            {
                try { await Run(host, port, password, cancel.Token); }
                catch (Exception e) when (e is WebSocketException or OperationCanceledException or ProtocolException or JsonException or UriFormatException or IOException or ObjectDisposedException)
                {
                    if (cancel.IsCancellationRequested) return;
                    var text = e is ProtocolException p ? p.Message : "OBS cannot be reached. Is it open, with Tools > WebSocket Server Settings turned on?";
                    if (Problem != text) Log($"OBS: {text}");
                    Drop(ObsState.Failed, text);
                }
                try { await Task.Delay(5000, cancel.Token); } catch (OperationCanceledException) { return; }
            }
        });
    }

    public void Disconnect() { stop?.Cancel(); stop = null; Drop(ObsState.Off, ""); }
    public void Dispose() => Disconnect();

    void Drop(ObsState next, string problem)
    {
        lock (gate)
        {
            socket?.Dispose();
            socket = null;
            foreach (var w in waiting.Values) w.TrySetCanceled();
            waiting.Clear();
            (Recording, Streaming, State, Problem) = (false, false, next, problem);
        }
    }

    internal static string Answer(string password, string salt, string challenge)
    {
        static string Hash(string s) => Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(s)));
        return Hash(Hash(password + salt) + challenge);
    }

    async Task Run(string host, int port, string password, CancellationToken stopped)
    {
        using var ws = new ClientWebSocket();
        using var hurry = CancellationTokenSource.CreateLinkedTokenSource(stopped);
        hurry.CancelAfter(6000); // only the first hello is time-limited; an idle OBS is silent for hours
        await ws.ConnectAsync(new Uri($"ws://{host}:{port}"), hurry.Token);
        var hello = await Receive(ws, hurry.Token);
        if (hello.Int("op") != 0) throw new ProtocolException("This is not an OBS WebSocket server");
        var identify = new JsonObject { ["rpcVersion"] = 1, ["eventSubscriptions"] = 64 }; // outputs only
        if (hello.Obj("d").Obj("authentication") is { } a) identify["authentication"] = Answer(password, a.Str("salt") ?? "", a.Str("challenge") ?? "");
        await Send(ws, new() { ["op"] = 1, ["d"] = identify }, hurry.Token);
        if ((await Receive(ws, hurry.Token)).Int("op") != 2) throw new ProtocolException("OBS refused the password");
        lock (gate) { if (stopped.IsCancellationRequested) return; socket = ws; (State, Problem) = (ObsState.Connected, ""); }
        Log("OBS connected");
        _ = Task.Run(async () =>
        {
            Recording = (await RequestAsync("GetRecordStatus")).Data.Bool("outputActive") == true;
            Streaming = (await RequestAsync("GetStreamStatus")).Data.Bool("outputActive") == true;
        }, stopped);
        while (true)
        {
            var m = await Receive(ws, stopped);
            var d = m.Obj("d");
            if (m.Int("op") == 5 && d.Obj("eventData").Bool("outputActive") is { } on)
            {
                if (d.Str("eventType") == "RecordStateChanged") Recording = on;
                if (d.Str("eventType") == "StreamStateChanged") Streaming = on;
            }
            else if (m.Int("op") == 7 && d != null) lock (gate) if (waiting.TryGetValue(d.Str("requestId") ?? "", out var w)) w.TrySetResult(d);
        }
    }

    static async Task<JsonObject> Receive(ClientWebSocket ws, CancellationToken ct)
    {
        var buffer = new byte[16 * 1024];
        using var all = new MemoryStream();
        while (true)
        {
            var r = await ws.ReceiveAsync(buffer, ct);
            if (r.MessageType == WebSocketMessageType.Close) throw new ProtocolException((int?)ws.CloseStatus == 4009 ? "OBS refused the password" : "OBS closed the connection");
            all.Write(buffer, 0, r.Count);
            if (all.Length > 8 << 20) throw new ProtocolException("OBS sent too much data");
            if (r.EndOfMessage) return JsonNode.Parse(all.ToArray()) as JsonObject ?? throw new ProtocolException("This is not an OBS WebSocket server");
        }
    }

    async Task Send(ClientWebSocket ws, JsonObject o, CancellationToken ct)
    {
        await writing.WaitAsync(ct);
        try { await ws.SendAsync(Encoding.UTF8.GetBytes(o.ToJsonString()), WebSocketMessageType.Text, true, ct); } finally { writing.Release(); }
    }

    public async Task<Outcome> RequestAsync(string type, JsonObject? data = null)
    {
        var id = Guid.NewGuid().ToString();
        var answer = new TaskCompletionSource<JsonObject>(TaskCreationOptions.RunContinuationsAsynchronously);
        ClientWebSocket ws;
        lock (gate)
        {
            if (socket is not { } s || State != ObsState.Connected) return new(false, "OFFLINE", "OBS is not connected");
            ws = s;
            waiting[id] = answer;
        }
        try
        {
            using var limit = new CancellationTokenSource(8000);
            await Send(ws, new() { ["op"] = 6, ["d"] = new JsonObject { ["requestType"] = type, ["requestId"] = id, ["requestData"] = data ?? [] } }, limit.Token);
            var r = await answer.Task.WaitAsync(TimeSpan.FromSeconds(8));
            var status = r.Obj("requestStatus");
            return new(status.Bool("result") == true, status.Int("code")?.ToString(), status.Str("comment"), r.Obj("responseData"));
        }
        catch (TimeoutException) { return new(false, "NO_ANSWER", "OBS did not answer"); }
        catch (Exception e) when (e is WebSocketException or OperationCanceledException or ObjectDisposedException or IOException or InvalidOperationException) { return new(false, "OFFLINE", "The connection to OBS dropped"); }
        finally { lock (gate) waiting.Remove(id); }
    }

    static readonly Outcome Done = new(true, null, null);
    /// <summary>Starts or stops the OBS recording. Being in that state already counts as success.</summary>
    public Task<Outcome> RecordAsync(bool on) => State == ObsState.Connected && Recording == on ? Task.FromResult(Done) : RequestAsync(on ? "StartRecord" : "StopRecord");
    public Task<Outcome> StreamAsync(bool on) => State == ObsState.Connected && Streaming == on ? Task.FromResult(Done) : RequestAsync(on ? "StartStream" : "StopStream");

    /// <summary>One OBS scene per camera, each with that camera's picture. Scenes that exist already are left as they are.</summary>
    public async Task<string> AddScenesAsync(IEnumerable<(string Name, string Url)> cameras)
    {
        List<string> lines = [];
        var canvas = (await RequestAsync("GetVideoSettings")).Data;
        long width = canvas.Int("baseWidth") ?? 1920, height = canvas.Int("baseHeight") ?? 1080;
        foreach (var (name, url) in cameras)
        {
            var scene = $"DenCam {name}";
            var made = await RequestAsync("CreateScene", new() { ["sceneName"] = scene });
            if (!made.Ok) { lines.Add($"{name}: {(made.Code == "601" ? "scene is already there" : made.Message ?? "OBS refused")}"); continue; }
            var input = await RequestAsync("CreateInput", new()
            {
                ["sceneName"] = scene, ["inputName"] = $"DenCam picture {name}", ["inputKind"] = "browser_source",
                ["inputSettings"] = new JsonObject { ["url"] = url, ["width"] = width, ["height"] = height, ["shutdown"] = true },
            });
            if (!input.Ok) await RequestAsync("RemoveScene", new() { ["sceneName"] = scene }); // so that a second try is not taken for done
            lines.Add($"{name}: {(input.Ok ? "scene added" : input.Message ?? "OBS refused the source")}");
        }
        return lines.Count == 0 ? "No cameras are paired." : string.Join("\n", lines);
    }
}

/// <summary>Serves the live pictures to OBS on this computer only. The address holds a random key; nothing is reachable from the network.</summary>
public sealed class PictureFeed(Studio studio) : IDisposable
{
    TcpListener? listener;
    public int Port { get; private set; }
    public string Url(Camera c) => $"http://127.0.0.1:{Port}/{studio.Settings.FeedToken}/{c.Id}/";

    public void Start()
    {
        if (listener != null) return;
        if (studio.Settings.FeedToken.Length != 32) { studio.Settings.FeedToken = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16)); studio.SaveSettings(); }
        var l = new TcpListener(IPAddress.Loopback, studio.Settings.FeedPort);
        try { l.Start(); }
        catch (SocketException)
        {
            studio.Log("The picture feed port is in use; choosing another");
            l = new TcpListener(IPAddress.Loopback, 0);
            try { l.Start(); } catch (SocketException) { studio.Log("The picture feed could not start"); return; }
        }
        listener = l;
        Port = ((IPEndPoint)l.LocalEndpoint).Port;
        studio.Log("Picture feed for OBS is on");
        _ = Task.Run(async () =>
        {
            while (true)
            {
                try { var client = await l.AcceptTcpClientAsync(); _ = Serve(client); }
                catch (Exception e) when (e is SocketException or ObjectDisposedException or InvalidOperationException) { if (listener != l) return; await Task.Delay(100); }
            }
        });
    }

    public void Stop() { var l = listener; listener = null; Port = 0; l?.Stop(); }
    public void Dispose() => Stop();

    async Task Serve(TcpClient client)
    {
        using var _ = client;
        client.NoDelay = true;
        var stream = client.GetStream();
        var buffer = new byte[16 * 1024];
        var have = 0;
        try
        {
            while (listener != null)
            {
                int end;
                while ((end = buffer.AsSpan(0, have).IndexOf("\r\n\r\n"u8)) < 0)
                {
                    if (have == buffer.Length) return;
                    var n = await stream.ReadAsync(buffer.AsMemory(have));
                    if (n == 0) return;
                    have += n;
                }
                var line = Encoding.ASCII.GetString(buffer, 0, end).Split("\r\n")[0].Split(' ');
                buffer.AsSpan(end + 4, have - end - 4).CopyTo(buffer);
                have -= end + 4;
                if (line is not ["GET", var target, _]) return;
                await stream.WriteAsync(await Respond(target));
            }
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException) { }
    }

    static byte[] Http(string status, string type = "text/plain", string extra = "", byte[]? body = null) =>
        [.. Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nContent-Type: {type}\r\nContent-Length: {body?.Length ?? 0}\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n{extra}\r\n"), .. body ?? []];

    async Task<byte[]> Respond(string target)
    {
        var parts = target.Split('?', 2);
        var path = parts[0].Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (path.Length is < 2 or > 3 || path[0] != studio.Settings.FeedToken || studio.Find(path[1]) is not { } camera) return Http("404 Not Found");
        if (path.Length == 2) return Http("200 OK", "text/html; charset=utf-8", "", Encoding.UTF8.GetBytes(Page));
        if (path[2] != "frame") return Http("404 Not Found");
        var after = parts.Length == 2 && long.TryParse(parts[1].Split('=')[^1], out var a) ? a : 0;
        studio.Streamed(camera);
        // Waits for the next picture, up to a second. An old picture is never presented as live.
        for (var i = 0; i < 100; i++)
        {
            if (camera.PreviewCount != after && camera.Preview is { } jpeg && Studio.Now - camera.PreviewAt < 3000) return Http("200 OK", "image/jpeg", $"X-Seq: {camera.PreviewCount}\r\nX-Rotation: {camera.PreviewRotation}\r\n", jpeg);
            await Task.Delay(10);
        }
        return Http(camera.PreviewAt > 0 && Studio.Now - camera.PreviewAt < 3000 ? "204 No Content" : "503 Service Unavailable");
    }

    /// <summary>Draws each picture upright. Without a fresh one the source turns transparent instead of freezing.</summary>
    const string Page = """
        <!doctype html><meta charset="utf-8"><title>DenCam</title>
        <style>html,body{margin:0;height:100%;background:transparent;overflow:hidden}canvas{width:100%;height:100%;object-fit:contain;display:block}</style>
        <canvas></canvas><script>
        const c=document.querySelector('canvas'),g=c.getContext('2d'),base=location.pathname.replace(/\/?$/,'/');let seq=0;
        const wait=ms=>new Promise(r=>setTimeout(r,ms));
        (async()=>{for(;;){try{
          const r=await fetch(base+'frame?after='+seq);
          if(r.status===200){seq=+r.headers.get('X-Seq');const a=+r.headers.get('X-Rotation'),i=await createImageBitmap(await r.blob()),t=a%180!==0;
            const w=t?i.height:i.width,h=t?i.width:i.height;if(c.width!==w||c.height!==h){c.width=w;c.height=h}
            g.setTransform(1,0,0,1,w/2,h/2);g.rotate(a*Math.PI/180);g.drawImage(i,-i.width/2,-i.height/2);i.close()}
          else if(r.status!==204){g.setTransform(1,0,0,1,0,0);g.clearRect(0,0,c.width,c.height);await wait(500)}
        }catch(e){g.setTransform(1,0,0,1,0,0);g.clearRect(0,0,c.width,c.height);await wait(1000)}}})();
        </script>
        """;
}
