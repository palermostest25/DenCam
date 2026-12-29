using System.Diagnostics;
using System.Net.Http;
using System.Text.Json.Nodes;
using System.Xml;
using DenCam.Core;

namespace DenCam.Tests;

/// <summary>Protocol 1.1 functions, editor export and OBS. The Swift Studio has the same tests.</summary>
public class NewFunctionTests
{
    [Fact]
    public async Task Copying_during_a_recording_gives_way_to_the_recorder()
    {
        await using var rig = new Rig();
        (rig.Studio.Settings.CopyWhileRecording, rig.Studio.Settings.CopyLimitMBps) = (true, 20);
        await rig.StartSim(2, "--segment", "1", "--clip-bytes", "3000000", "--fault", "2:hot");
        var s = await rig.Studio.RecordAsync("Live copy", rig.Studio.Cameras);
        var (cool, hot) = (rig.Studio.Cameras[0], rig.Studio.Cameras[1]);
        await Rig.Until(() => rig.Studio.Transfers.Any(t => t.DeviceId == cool.Id && t.State == TransferState.Verified), 30, "copied while recording", () => string.Join("\n", rig.Studio.Transfers.Select(t => $"{t.Clip.File} {t.State} {t.Detail}").Take(6)) + string.Join("\n", rig.Studio.LogLines.TakeLast(15)));
        Assert.Equal("RECORDING", cool.RecState);
        Assert.True(rig.Studio.RecordingNow);
        await Rig.Until(() => rig.Studio.Transfers.Any(t => t.DeviceId == hot.Id && t.Detail.Contains("The phone is hot")), 10, "held");
        Assert.DoesNotContain(rig.Studio.Transfers, t => t.DeviceId == hot.Id && t.State is TransferState.Verified or TransferState.Active or TransferState.Failed && t.DeviceId == hot.Id);

        var cue = await rig.Studio.SyncCueAsync(true);
        Assert.Equal(3, cue.Split("flashed").Length);
        Assert.True(Assert.Single(s.Cues!) > 3000);
        Assert.Null(rig.Studio.CueAt);

        await rig.Studio.StopAsync();
        await Rig.Until(() => rig.Studio.Transfers.All(t => t.State == TransferState.Verified), 60, "everything verified after the stop");
        var (_, folder) = await rig.Studio.ExportForEditorsAsync(s, null);
        Assert.Equal(["final-cut-multicam.fcpxml", "premiere.xml", "resolve-timeline.fcpxml"], Directory.GetFiles(folder!).Select(Path.GetFileName).Order(StringComparer.Ordinal));
        Assert.Contains("Sim 1: simulated log line", await rig.Studio.ReportAsync("t"));
    }

    [Fact]
    public async Task Saved_setup_returns_every_camera_to_its_own_format()
    {
        await using var rig = new Rig();
        await rig.StartSim(2);
        var (a, b) = (rig.Studio.Cameras[0], rig.Studio.Cameras[1]);
        static string Of(Camera c) => Studio.FormatLabel(c.State.Obj("format"));
        static JsonObject Make(int w, int h, string codec, string range) => new() { ["width"] = w, ["height"] = h, ["fps"] = 30, ["codec"] = codec, ["bitrate"] = 20_000_000, ["audio"] = true, ["dynamicRange"] = range };
        await rig.Studio.CommandAsync(a, "SET_FORMAT", Make(3840, 2160, "hevc", "hlg"));
        await Rig.Until(() => Of(a) == "4K30 HEVC HDR", 5, "format reported");
        rig.Studio.SaveSetup("Hub");
        await rig.Studio.CommandAsync(a, "SET_FORMAT", Make(1920, 1080, "h264", "sdr"));
        await Rig.Until(() => Of(a) == "1080p30 H.264", 5, "changed");
        await rig.Studio.DisposeAsync(); // the setup survives a restart
        rig.Studio = rig.Open(rig.Studio.Port);
        await Rig.Until(() => rig.Studio.Cameras.Count(c => c.Connected && c.State != null) == 2, 20, "back");
        (a, b) = (rig.Studio.Find(a.Id)!, rig.Studio.Find(b.Id)!);
        var result = await rig.Studio.ApplySetupAsync(Assert.Single(rig.Studio.Settings.Setups));
        Assert.Contains("4K30 HEVC HDR", result);
        await Rig.Until(() => Of(a) == "4K30 HEVC HDR" && Of(b) == "1080p30 H.264", 5, "restored");
    }

    [Fact]
    public async Task Obs_remote_control_and_picture_feed()
    {
        var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("DENCAM_PYTHON") ?? "python3") { RedirectStandardOutput = true };
        foreach (var x in (string[])["-u", Path.Combine(Repo.Root, "tools/dencam_ref/fake_obs.py")]) start.ArgumentList.Add(x);
        using var fake = Process.Start(start)!;
        try
        {
            var port = int.Parse((await fake.StandardOutput.ReadLineAsync())!.Split(' ')[1]);
            await using var rig = new Rig();
            using var obs = new ObsLink();
            obs.Connect("127.0.0.1", port, "wrong");
            await Rig.Until(() => obs.Problem == "OBS refused the password", 10, "password refused");
            rig.Studio.ObsPassword = "secret";
            Assert.DoesNotContain("secret", rig.Studio.Settings.Obs.Secret);
            obs.Connect("127.0.0.1", port, rig.Studio.ObsPassword);
            await Rig.Until(() => obs.State == ObsState.Connected, 10, "connected");
            await UseObs(obs, async () =>
            {
                await rig.StartSim(1);
                rig.Studio.Settings.FeedPort = 0;
                return rig;
            });
        }
        finally { fake.Kill(); }
    }

    /// <summary>Against a real OBS Studio: DENCAM_REAL_OBS=port:password.</summary>
    [Fact]
    public async Task Real_obs()
    {
        if (Environment.GetEnvironmentVariable("DENCAM_REAL_OBS")?.Split(':') is not [var port, var password]) return;
        await using var rig = new Rig();
        using var obs = new ObsLink { Log = Console.WriteLine };
        obs.Connect("127.0.0.1", int.Parse(port), password);
        await Rig.Until(() => obs.State == ObsState.Connected, 10, "connected");
        Assert.True((await obs.RecordAsync(true)) is { Ok: true });
        await Rig.Until(() => obs.Recording, 10, "recording");
        await Task.Delay(2000);
        Assert.True((await obs.RecordAsync(false)).Ok);
        await Rig.Until(() => !obs.Recording, 10, "stopped");
        await rig.StartSim(1);
        using var feed = new PictureFeed(rig.Studio);
        feed.Start();
        var c = rig.Studio.Cameras[0];
        Console.WriteLine(await obs.AddScenesAsync([(c.Name, feed.Url(c))]));
        await obs.RequestAsync("SetCurrentProgramScene", new() { ["sceneName"] = $"DenCam {c.Name}" });
        await Task.Delay(4000);
        var shot = await obs.RequestAsync("GetSourceScreenshot", new() { ["sourceName"] = $"DenCam {c.Name}", ["imageFormat"] = "png" });
        Console.WriteLine($"{shot.Ok} {shot.Code} {shot.Message}");
        if (Environment.GetEnvironmentVariable("DENCAM_OBS_SHOT") is { } file && shot.Data.Str("imageData") is { } png) await File.WriteAllBytesAsync(file, Convert.FromBase64String(png.Split(',')[1]));
        await Rig.Until(() => c.State.Obj("preview").Str("mode") == "live", 8, "OBS really reads the picture");
    }

    static async Task UseObs(ObsLink obs, Func<Task<Rig>> prepare)
    {
        Assert.True((await obs.RecordAsync(true)).Ok);
        await Rig.Until(() => obs.Recording, 5, "recording event");
        Assert.True((await obs.StreamAsync(true)).Ok);
        Assert.True((await obs.RecordAsync(false)).Ok);
        await Rig.Until(() => obs is { Streaming: true, Recording: false }, 5, "events");

        var rig = await prepare();
        using var feed = new PictureFeed(rig.Studio);
        feed.Start();
        var camera = rig.Studio.Cameras[0];
        var url = feed.Url(camera);
        Assert.Contains("scene added", await obs.AddScenesAsync([(camera.Name, url)]));
        Assert.Contains("already there", await obs.AddScenesAsync([(camera.Name, url)]));
        using var http = new HttpClient();
        Assert.Contains("<canvas>", await http.GetStringAsync(url));
        SortedSet<long> seen = [0];
        for (var i = 0; i < 5; i++)
        {
            using var r = await http.GetAsync($"{url}frame?after={seen.Max}");
            if ((int)r.StatusCode != 200) continue;
            Assert.Equal([0xFF, 0xD8], (await r.Content.ReadAsByteArrayAsync())[..2]);
            seen.Add(long.Parse(r.Headers.GetValues("X-Seq").Single()));
        }
        Assert.True(seen.Count > 3);
        await Rig.Until(() => camera.State.Obj("preview").Str("mode") == "live", 8, "faster picture requested");
        Assert.Equal(404, (int)(await http.GetAsync(url.Replace(rig.Studio.Settings.FeedToken, new string('0', 32)))).StatusCode);
        await Rig.Until(() => camera.State.Obj("preview").Str("mode") == "grid", 12, "back to the small picture");
    }

    [Fact]
    public void Editor_timeline_matches_the_mac()
    {
        static JsonObject Clip(int camera, int seq, long start, long length, long gap = 0, string? range = null) => new()
        {
            ["clipId"] = $"00000000-0000-4000-8000-{camera:000000}{seq:000000}", ["seq"] = seq, ["file"] = $"{seq:000000}.mp4", ["bytes"] = 1, ["sha256"] = new string('a', 64), ["startPtsUs"] = start * 1000, ["durationMs"] = length,
            ["width"] = 1920, ["height"] = 1080, ["fps"] = 30, ["codec"] = "hevc", ["rotation"] = camera == 2 ? 90 : 0, ["gapBeforeUs"] = gap, ["audioCodec"] = camera == 3 ? null : "aac", ["dynamicRange"] = range,
        };
        static SessionCamera Cam(int n, string name, params JsonNode[] clips) => new() { DeviceId = $"{n}", Name = name, Folder = $"0{n}", Manifest = new() { ["clips"] = new JsonArray(clips) } };
        var s = new SessionRecord { Id = "00000000-0000-4000-8000-000000000000", Name = "Perth & <DJ> Hub", Cues = [5000] };
        s.Cameras = [Cam(1, "Decks", Clip(1, 1, 0, 60_000), Clip(1, 2, 60_000, 60_000), Clip(1, 3, 125_000, 10_000, 5_000_000)), Cam(2, "Front", Clip(2, 1, 0, 60_000), Clip(2, 2, 60_000, 60_000)), Cam(3, "Side", Clip(3, 1, 0, 60_000, 0, "hlg"))];
        (s.Cameras[0].StartOffsetMs, s.Cameras[0].AudioOffsetMs, s.Cameras[0].AudioDriftPpm) = (20, 90_020, 100);
        (s.Cameras[1].StartOffsetMs, s.Cameras[1].ManualOffsetMs) = (50, 100);
        var files = s.Cameras.SelectMany(c => ClipInfo.From(c.Manifest).Select(k => (k.ClipId, Path: $@"E:\My SSD\DenCam\{c.Folder}\{k.File}"))).ToDictionary(x => x.ClipId, x => x.Path);
        Assert.Null(EditTimeline.Create(s, new Dictionary<string, string>(), null));

        var with = EditTimeline.Create(s, files, (@"E:\My SSD\DenCam\audio\dj-master.wav", 600_000))!;
        Assert.Equal([[2701, 4501, 6451], [2705, 4505], [2700]], with.Tracks.Select(t => with.Place(t).Select(p => p.Start).ToArray()).ToArray());
        Assert.Equal([1800, 1800, 300], with.Place(with.Tracks[0]).Select(p => p.Length));
        Assert.Equal(18_000, with.Frames);
        Assert.Equal([95_000, 215_032], with.Markers.Select(m => (int)m.At));

        files.Remove("00000000-0000-4000-8000-000003000001"); // not copied yet
        var without = EditTimeline.Create(s, files, null)!;
        Assert.Equal(["Decks", "Front"], without.Tracks.Select(t => t.Name));
        Assert.Equal([4, 1804], without.Place(without.Tracks[1]).Select(p => p.Start));

        string[] texts = [with.Fcpxml(false), with.Fcpxml(true), with.Premiere(), without.Fcpxml(true)];
        foreach (var t in texts)
        {
            using var reader = XmlReader.Create(new StringReader(t), new() { DtdProcessing = DtdProcessing.Ignore });
            while (reader.Read()) { }
            Assert.Contains("Perth &amp; &lt;DJ&gt; Hub", t);
            Assert.Contains("My%20SSD", t);
        }
        Assert.Contains("file:///E:/My%20SSD/", texts[0]);
        Assert.Contains("file://localhost/E%3a/My%20SSD/", texts[2]);
        Assert.Equal("file://nas/video/a%20b.mp4", EditTimeline.Url(@"\\nas\video\a b.mp4"));
        if (Environment.GetEnvironmentVariable("DENCAM_EXPORT_SAMPLES") is { } folder)
            foreach (var (n, t) in new[] { "resolve-timeline.fcpxml", "final-cut-multicam.fcpxml", "premiere.xml" }.Zip(texts)) File.WriteAllText(Path.Combine(folder, n), t);
    }

    [Fact]
    public void Release_checksums_are_matched_by_exact_name()
    {
        var (a, b) = (new string('a', 64), new string('b', 64));
        var list = $"{a}  DenCamStudio-1.1.0-windows-x64-setup.exe\n{b} *windows/DenCamStudio-1.1.0-windows-arm64-setup.exe\nshort  x.exe\n";
        Assert.Equal(a, Release.Checksum("DenCamStudio-1.1.0-windows-x64-setup.exe", list));
        Assert.Equal(b, Release.Checksum("DenCamStudio-1.1.0-windows-arm64-setup.exe", list));
        Assert.Null(Release.Checksum("x.exe", list));
        Assert.Null(Release.Checksum("setup.exe", list));
        var r = Release.Parse(new() { ["tag_name"] = "v1.10.0", ["assets"] = new JsonArray(new JsonObject { ["name"] = "a", ["browser_download_url"] = "https://github.com/x" }, new JsonObject { ["name"] = "b", ["browser_download_url"] = "https://example.com/x" }) })!;
        Assert.True(r.IsNewer("1.9.0"));
        Assert.False(r.IsNewer("1.10.0"));
        Assert.Equal(["a"], r.Assets.Keys);
    }
}
