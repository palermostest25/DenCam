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

    /// <summary>Phone 1 has little storage: its files leave it during the recording. The other phone copies too, but steps aside when phone 1 falls behind.</summary>
    [Fact]
    public async Task Phone_with_little_storage_sends_straight_here_and_goes_first()
    {
        await using var rig = new Rig();
        (rig.Studio.Settings.CopyWhileRecording, rig.Studio.LagSeconds) = (true, 6);
        await rig.StartSim(2, "--segment", "2", "--clip-bytes", "2000000", "--fault", "1:lose-receipt", "--fault", "1:hot");
        var (small, other) = (rig.Studio.Cameras.First(c => c.Name == "Sim 1"), rig.Studio.Cameras.First(c => c.Name == "Sim 2"));
        rig.Studio.Settings.AutoTransfer = true;
        Assert.True((await rig.Studio.SetDirectAsync(small, true)).Ok);
        await Rig.Until(() => small.Direct, 5, "setting reported");
        string State() => string.Join("\n", rig.Studio.Transfers.OrderBy(t => t.DeviceId).ThenBy(t => t.Clip.Seq).Select(t => $"{t.DeviceId[..4]} {t.Clip.File} {t.State} {t.Detail}")) + "\n" + string.Join("\n", rig.Studio.LogLines.TakeLast(15));
        int Listed() => small.Manifests.Values.Sum(m => m.Arr("clips").Count());
        int Safe(Camera c) => rig.Studio.Transfers.Count(t => t.DeviceId == c.Id && t.State == TransferState.Verified);

        var s = await rig.Studio.RecordAsync("Small phone", rig.Studio.Cameras);
        await Rig.Until(() => Safe(small) >= 5 && Safe(other) >= 3, 40, "both copied while recording", State);
        Assert.Equal("RECORDING", small.RecState);
        Assert.True(Listed() < rig.Studio.Transfers.Count(t => t.DeviceId == small.Id), "files left the phone");
        Assert.Null(rig.Studio.PackUp);

        await rig.Sim!.StandardInput.WriteLineAsync("offline 1 12");
        await Rig.Until(() => rig.Studio.Alerts.Has(small.Id + "/offline"), 8, "offline alert");
        Assert.Contains("stores the footage itself", rig.Studio.Alerts.Active.First(a => a.Key == small.Id + "/offline").Message);
        var before = Safe(other);
        await Rig.Until(() => Safe(other) > before, 10, "the other phone goes on meanwhile", State);
        await Rig.Until(() => rig.Studio.Transfers.Any(t => t.DeviceId == other.Id && t.Detail == "Waits for Sim 1, which has little storage"), 20, "the other phone steps aside", State);
        await Rig.Until(() => rig.Studio.WaitingSeconds(small) <= 2, 40, "caught up", State);
        before = Safe(other);
        await Rig.Until(() => Safe(other) > before, 20, "the other phone copies again", State);

        await rig.Studio.StopAsync();
        await Rig.Until(() => rig.Studio.PackUp is not null, 5, "says what is left");
        await Rig.Until(() => rig.Studio.Complete(rig.Studio.Sessions.Find(s.Id)!), 60, "all here", State);
        await Rig.Until(() => Listed() == 0, 40, "phone is empty, also after a lost receipt", State);
        var record = rig.Studio.Sessions.Find(s.Id)!;
        var clips = ClipInfo.From(record.Cameras.First(c => c.DeviceId == small.Id).Manifest).ToList();
        Assert.Equal(Enumerable.Range(1, clips.Count), clips.Select(k => k.Seq)); // the timing of every file is still known
        var (_, folder) = await rig.Studio.ExportForEditorsAsync(record, null);
        Assert.Contains($"{clips.Count:000000}.mp4", File.ReadAllText(Path.Combine(folder!, "resolve-timeline.fcpxml")));
    }

    sealed class FakeAudio(Studio studio) : IAudioTools
    {
        public List<(double From, double Length)> Cuts = [];
        public (string, double)? Measure(SessionRecord s) => s.MasterAudio == null ? null : (studio.Destination.Resolve(s.Folder, "audio", s.MasterAudio), 600_000);
        public double? LengthOf(string file) => file.EndsWith("broken.wav") ? null : 600_000;
        public Task<string> ImportAsync(SessionRecord s, string source)
        {
            Directory.CreateDirectory(studio.Destination.Resolve(s.Folder, "audio"));
            File.Copy(source, studio.Destination.Resolve(s.Folder, "audio", "dj-master.wav"));
            s.MasterAudio = "dj-master.wav";
            return Task.FromResult("Imported.");
        }
        public Task<string> AlignAsync(SessionRecord s) { foreach (var c in s.Cameras) c.AudioOffsetMs = 200_000 + c.StartOffsetMs; return Task.FromResult("ok"); }
        public void Cut(string source, double from, double length, string to) { Cuts.Add((from, length)); File.WriteAllText(to, "cut"); }
    }

    [Fact]
    public async Task After_a_session_the_recording_is_found_cut_and_everything_is_ready()
    {
        await using var rig = new Rig();
        var audio = new FakeAudio(rig.Studio);
        rig.Studio.Audio = audio;
        rig.Studio.Settings.CopyWhileRecording = true;
        var dj = Directory.CreateDirectory(Path.Combine(rig.Dir, "dj", "2026")).FullName;
        rig.Studio.Settings.DjFolder = Path.GetDirectoryName(dj)!;
        await rig.StartSim(2, "--segment", "1");
        var s = await rig.Studio.RecordAsync("Gig", rig.Studio.Cameras);
        await Task.Delay(12_500);
        Assert.False(await rig.Studio.FinishOnceAsync()); // never during a recording
        await rig.Studio.StopAsync();
        await Rig.Until(() => rig.Studio.Complete(s), 40, "all here");
        List<string> told = [];
        rig.Studio.Finished += (a, b) => told.Add(a + b);

        Assert.True(await rig.Studio.FinishOnceAsync()); // no DJ recording yet
        Assert.Contains("no DJ recording in them. Import it", rig.Studio.PackUp!.Value.Text);
        Assert.True(rig.Studio.PackUp!.Value.Done);
        Assert.False(await rig.Studio.FinishOnceAsync());

        foreach (var (name, at) in new[] { ("old.wav", s.Started.AddMinutes(-1)), ("broken.wav", s.Stopped!.Value), ("cover.jpg", s.Stopped.Value), ("set.wav", s.Stopped.Value.AddSeconds(1)) })
        {
            File.WriteAllText(Path.Combine(dj, name), name);
            File.SetLastWriteTimeUtc(Path.Combine(dj, name), at.UtcDateTime);
        }
        for (var i = 0; i < 60 && !await rig.Studio.FinishOnceAsync(); i++) await Task.Delay(500); // a file changed seconds ago may still be growing
        Assert.Equal("set.wav", File.ReadAllText(rig.Studio.Destination.Resolve(s.Folder, "audio", "dj-master.wav")));
        Assert.Contains("lined up and cut to the footage", rig.Studio.PackUp!.Value.Text);
        Assert.Equal(2, told.Count);
        var (from, length) = Assert.Single(audio.Cuts);
        Assert.InRange(from, 199_000, 201_000);
        Assert.InRange(length, 9_000, 25_000);
        var last = Directory.GetDirectories(rig.Studio.Destination.Resolve(s.Folder, "exports")).Order().Last();
        Assert.Contains("dj-recording-cut.wav", File.ReadAllText(Path.Combine(last, "premiere.xml")));
        Assert.True(File.Exists(Path.Combine(last, "dj-recording-cut.wav")));
    }

    [Fact]
    public async Task Copying_during_a_recording_is_on_once_and_can_be_turned_off_for_good()
    {
        var dir = Repo.Temp();
        File.WriteAllText(Path.Combine(dir, "settings.json"), """{"copyWhileRecording":false,"copyLimitMBps":3,"parallelTransfers":2,"plannedMinutes":90}""");
        await using (var a = new Studio(dir, new PlainProtector()))
        {
            Assert.Equal((true, 0, 4, 90), (a.Settings.CopyWhileRecording, a.Settings.CopyLimitMBps, a.Settings.ParallelTransfers, a.Settings.PlannedMinutes));
            a.Settings.CopyWhileRecording = false;
            a.SaveSettings();
        }
        await using var b = new Studio(dir, new PlainProtector());
        Assert.False(b.Settings.CopyWhileRecording);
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

        var cut = EditTimeline.Create(s, files, (@"E:\My SSD\DenCam\audio\dj-master.wav", 200_000))!;
        Assert.Equal((90_000, 110_000), cut.Overlap()); // the recording ended before the last file
        cut.Use(@"E:\cut.wav", cut.Overlap()!.Value);
        Assert.Equal([[1, 1801, 3751], [5, 1805], [0]], cut.Tracks.Select(t => cut.Place(t).Select(p => p.Start).ToArray()).ToArray());
        Assert.Equal((0, 110_000, @"E:\cut.wav"), (cut.Master!.Start, cut.Master.Length, cut.Master.Path));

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

    [Fact]
    public async Task Lens_buttons_controls_and_preview_quality()
    {
        await using var rig = new Rig();
        await rig.StartSim(1);
        var c = rig.Studio.Cameras[0];
        Assert.Equal(["0.5×", "1×", "2×"], c.ZoomStops().Select(s => s.Label));
        Assert.Equal((true, false), (c.ZoomStops()[1].Selected, c.ZoomStops()[1].OtherLens));
        var wide = c.ZoomStops()[0];
        Assert.Equal(("1", true), (wide.LensId, wide.OtherLens));
        Assert.True((await rig.Studio.CommandAsync(c, "SET_CAMERA", new() { ["lensId"] = wide.LensId, ["zoom"] = wide.Zoom })).Ok);
        await Rig.Until(() => c.State.Str("lensId") == "1", 5, "other lens");
        Assert.True(c.ZoomStops()[0].Selected);
        Assert.Equal(["1", "0", "0"], c.ZoomStops().Select(s => s.LensId));
        Assert.True((await rig.Studio.CommandAsync(c, "SET_EXPOSURE", new() { ["mode"] = "manual", ["iso"] = 800, ["shutterUs"] = 10_000 })).Ok);
        await Rig.Until(() => c.State.Obj("controls").Num("iso") == 800, 5, "the phone reports its settings");

        await Rig.Until(() => c.PreviewRate > 8 && c.PreviewDelayMs != null, 10, "smooth overview", () => $"{c.PreviewRate}");
        Assert.InRange(c.PreviewDelayMs!.Value, 0, 1000);
        rig.Studio.Settings.PreviewQuality = "saver";
        await Rig.Until(() => c.State.Obj("preview").Str("quality") == "saver" && c.PreviewRate < 7, 10, "fewer pictures");

        var f = c.State.Obj("format")!;
        f["bitrate"] = VideoQuality.Bitrate(f, 2);
        Assert.Equal(2, VideoQuality.Of(f));
        Assert.Equal(1, VideoQuality.Of(new() { ["width"] = 1920, ["height"] = 1080, ["fps"] = 30, ["codec"] = "h264", ["bitrate"] = 16_000_000 }));
    }
}
