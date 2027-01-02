using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using DenCam.Core;

namespace DenCam.Tests;

/// <summary>Real files: ffmpeg makes them and reads the results.</summary>
static class Ffmpeg
{
    public static byte[] Raw(string tool, params string[] args)
    {
        var start = new ProcessStartInfo(tool) { RedirectStandardOutput = true };
        foreach (var a in args) start.ArgumentList.Add(a);
        using var p = Process.Start(start)!;
        using var all = new MemoryStream();
        p.StandardOutput.BaseStream.CopyTo(all);
        p.WaitForExit();
        Assert.True(p.ExitCode == 0, $"{tool} {string.Join(' ', args)}");
        return all.ToArray();
    }
    public static string Run(string tool, params string[] args) => System.Text.Encoding.UTF8.GetString(Raw(tool, args));
    public static List<double> Times(string f) => [.. Run("ffprobe", "-v", "error", "-select_streams", "v", "-show_entries", "packet=pts_time", "-of", "csv=p=0", f).Split(['\n', '\r', ','], StringSplitOptions.RemoveEmptyEntries).Select(t => double.Parse(t, CultureInfo.InvariantCulture))];
    public static List<string> Hashes(string f) => [.. Run("ffmpeg", "-v", "error", "-i", f, "-map", "0:v", "-fps_mode", "passthrough", "-f", "framemd5", "-").Split('\n').Where(l => l.Length > 0 && l[0] != '#').Select(l => l.Split(',')[^1].Trim())];
}

/// <summary>Decodes with ffmpeg, so that everything around it can be tested on any computer.</summary>
public sealed class FfmpegSound : ISoundReader
{
    static string[] Info(string f, string what) => Ffmpeg.Run("ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "stream=" + what, "-of", "csv=p=0", f).Trim().Split(',');
    static double Number(string s) => double.Parse(s, CultureInfo.InvariantCulture);
    public double? Seconds(string f) { try { return Number(Info(f, "duration")[0]); } catch (Exception e) when (e is FormatException or Xunit.Sdk.XunitException) { return null; } }
    public void Read(string f, double? monoRate, SoundBlock take)
    {
        var info = Info(f, "sample_rate,channels");
        if (info.Length < 2) throw new ProtocolException("No sound", "NO_AUDIO");
        var (rate, channels) = (monoRate ?? Number(info[0]), monoRate == null ? int.Parse(info[1]) : 1);
        var at = double.TryParse(Info(f, "start_time")[0], CultureInfo.InvariantCulture, out var t) ? t : 0;
        var all = MemoryMarshal.Cast<byte, float>(Ffmpeg.Raw("ffmpeg", "-v", "error", "-i", f, "-map", "0:a", "-ar", $"{rate}", "-ac", $"{channels}", "-f", "f32le", "-"));
        for (int i = 0, block = 5000 * channels; i < all.Length; i += block) if (!take(all[i..Math.Min(all.Length, i + block)], at + (double)(i / channels) / rate, rate, channels)) return;
    }
}

/// <summary>Something with a beat that never repeats, as a stereo WAV file.</summary>
sealed class Music(ulong state)
{
    float Next() { state = unchecked(state * 6364136223846793005 + 1442695040888963407); return (float)((state >> 33) / (double)(1L << 31) * 2 - 1); }
    public float[] Make(int seconds, int rate = 48_000)
    {
        var m = new float[seconds * rate];
        for (var at = 0; at < m.Length; at += 5400 + (int)(Math.Abs(Next()) * 30_000)) { var level = 0.2f + Math.Abs(Next()) * 0.5f; for (var i = 0; i < Math.Min(3600, m.Length - at); i++) m[at + i] += Next() * level * MathF.Exp(-i / 900f); }
        return m;
    }
    public static void Write(float[] mono, string path, int rate = 48_000)
    {
        using var w = new BinaryWriter(File.Create(path));
        w.Write(SoundFile.Header(rate, 2, mono.Length * 6L));
        foreach (var v in mono) { var i = (int)(Math.Clamp(v, -1, 0.9999f) * 8_388_607.0); for (var c = 0; c < 2; c++) { w.Write((byte)i); w.Write((byte)(i >> 8)); w.Write((byte)(i >> 16)); } }
    }
}

public class JoinerTests
{
    /// <summary>Cuts one continuous recording into files of two seconds, like a phone does.</summary>
    static List<Joiner.Piece> Pieces(string dir, params string[] codec)
    {
        Ffmpeg.Run("ffmpeg", ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=30:d=6", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=6", .. codec, "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-ac", "1", "-f", "segment", "-segment_time", "1.9", "-reset_timestamps", "1", Path.Combine(dir, "%d.mp4")]);
        return [.. Enumerable.Range(0, 3).Select(i => new Joiner.Piece(Path.Combine(dir, $"{i}.mp4"), i * 2_000_000L, 2_000_000))];
    }

    [Theory]
    [InlineData("-c:v libx264 -bf 0")]
    [InlineData("-c:v libx264 -bf 2")]
    [InlineData("-c:v libx265 -bf 0 -tag:v hvc1 -x265-params log-level=none")]
    public void Every_picture_survives(string codec)
    {
        var dir = Repo.Temp();
        var p = Pieces(dir, codec.Split(' '));
        for (var i = 1; i < 3; i++) { var t0 = Ffmpeg.Times(p[i - 1].Path); p[i] = p[i] with { StartUs = p[i - 1].StartUs + (long)((t0.Max() - t0.Min() + 1.0 / 30) * 1e6) }; } // what a phone measures
        var target = Path.Combine(dir, "out.mp4");
        Assert.Equal(180, Joiner.Join(p, target).Frames);
        Assert.True(Mp4.IsComplete(target));
        Assert.Equal(p.SelectMany(q => Ffmpeg.Hashes(q.Path)), Ffmpeg.Hashes(target));
        // Every picture is shown when its own file says so, counted from the first picture in that file.
        var want = p.SelectMany(q => { var o = Ffmpeg.Times(q.Path).Order().ToList(); return o.Select(x => x - o[0] + q.StartUs / 1e6); }).ToList();
        var t = Ffmpeg.Times(target).Order().ToList();
        Assert.Equal((180, 0), (t.Count, t[0]));
        Assert.All(t.Zip(want), x => Assert.InRange(Math.Abs(x.First - x.Second), 0, 0.002));
        Assert.Throws<ProtocolException>(() => Joiner.Join(p, target)); // never replaces a file
    }

    [Fact]
    public void Lead_and_gap_keep_their_time()
    {
        var dir = Repo.Temp();
        var p = Pieces(dir, "-c:v", "libx264", "-bf", "0");
        p[2] = p[2] with { StartUs = p[2].StartUs + 1_500_000 }; // something was lost before the last file
        var target = Path.Combine(dir, "out.mp4");
        Assert.Equal(7_750_000, Joiner.Join(p, target, 250_000).DurationUs);
        var t = Ffmpeg.Times(target);
        Assert.Equal(0, t[0]);
        Assert.InRange(t[1], 0.25 + 1.0 / 30 - 0.023, 0.25 + 1.0 / 30 + 0.023);
        Assert.InRange(t[120], 5.727, 5.773);
        var s = MemoryMarshal.Cast<byte, short>(Ffmpeg.Raw("ffmpeg", "-v", "error", "-i", target, "-ac", "1", "-f", "s16le", "-")).ToArray();
        bool Loud(double at) => s.Skip((int)(at * 48_000)).Take(480).Any(v => Math.Abs((int)v) > 1000);
        Assert.Equal([false, false, true, true, false, false, true, true], new[] { 0.1, 0.2, 0.3, 4.1, 4.4, 5.6, 5.85, 7.5 }.Select(Loud));
    }

    [Fact]
    public void Refuses_what_is_not_a_video()
    {
        var dir = Repo.Temp();
        var good = Path.Combine(dir, "good.mp4");
        File.WriteAllBytes(good, Repo.Clip());
        Joiner.Join([new(good, 0, 1_000_000)], Path.Combine(dir, "joined.mp4"));
        // Cut short or damaged anywhere, it is an error that can be told, never a crash.
        var bytes = Repo.Clip();
        var random = new Random(1);
        for (var i = 0; i < 300; i++)
        {
            var bad = (byte[])bytes.Clone();
            if (i % 3 == 0) bad = bad[..random.Next(bad.Length)]; else for (var k = 0; k < 4; k++) bad[random.Next(bad.Length)] = (byte)random.Next(256);
            File.WriteAllBytes(Path.Combine(dir, "bad.mp4"), bad);
            try { Joiner.Join([new(Path.Combine(dir, "bad.mp4"), 0, 1_000_000)], Path.Combine(dir, "out.mp4")); File.Delete(Path.Combine(dir, "out.mp4")); } catch (ProtocolException) { }
        }
        Assert.Equal(["bad.mp4", "good.mp4", "joined.mp4"], Directory.GetFiles(dir).Select(Path.GetFileName).Order());
    }
}

/// <summary>The Swift Studio has the same tests.</summary>
public class EveningTests
{
    /// <summary>Writes an evening as Studio would have left it after the copies, and opens Studio on it.</summary>
    sealed class Stage
    {
        public readonly string Dir = Repo.Temp(), Ssd, Data;
        readonly Dictionary<string, object> memos = [];
        public readonly EventRecord Event;
        public Stage(string name = "Perth DJ Hub")
        {
            (Ssd, Data) = (Directory.CreateDirectory(Path.Combine(Dir, "ssd")).FullName, Path.Combine(Dir, "studio"));
            Event = new() { Id = Guid.NewGuid().ToString(), Name = name, Folder = "2026-11-07 20.00 " + FileNames.Clean(name), Started = DateTimeOffset.UtcNow.AddMinutes(-10) };
        }

        /// <summary>A camera whose files were really recorded <paramref name="truth"/> ms after the common start, while the clocks say <paramref name="clock"/>.</summary>
        public void Camera(string id, string name, SessionRecord s, string sound, double at, double length, double truth, double? clock, string state = "COMPLETE")
        {
            var c = new SessionCamera { DeviceId = id, Name = name, Folder = $"0{s.Cameras.Count + 1}-{name}", Started = true, StopConfirmed = true, StartOffsetMs = clock, ClockUncertaintyMs = 30 };
            var folder = Directory.CreateDirectory(Path.Combine(Ssd, "DenCam", s.Folder, "cameras", c.Folder)).FullName;
            Ffmpeg.Run("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=30", "-ss", (at + truth / 1000).ToString(CultureInfo.InvariantCulture), "-i", sound, "-t", $"{length}", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "30", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-ac", "1", "-ar", "48000", "-f", "segment", "-segment_time", "9.9", "-segment_start_number", "1", "-reset_timestamps", "1", Path.Combine(folder, "%06d.mp4"));
            var clips = new JsonArray();
            long start = 0;
            foreach (var f in Directory.GetFiles(folder).Order(StringComparer.Ordinal))
            {
                var (n, k) = (Ffmpeg.Times(f).Count, Guid.NewGuid().ToString());
                clips.Add(new JsonObject { ["clipId"] = k, ["seq"] = clips.Count + 1, ["file"] = Path.GetFileName(f), ["bytes"] = new FileInfo(f).Length, ["sha256"] = Protocol.Sha256(File.ReadAllBytes(f)), ["startPtsUs"] = start, ["durationMs"] = n * 1000 / 30, ["width"] = 320, ["height"] = 180, ["fps"] = 30, ["codec"] = "h264", ["rotation"] = 0, ["audioCodec"] = "aac" });
                memos[k] = new { state = "verified", path = f };
                start += n * 1000 / 30 * 1000;
            }
            c.Manifest = new() { ["state"] = state, ["clips"] = clips };
            s.Cameras.Add(c);
        }
        public SessionRecord Set(int n, string? folder = null, double after = 0) => new() { Id = Guid.NewGuid().ToString(), Name = Event.Name, Started = Event.Started.AddSeconds(after), Stopped = Event.Started.AddSeconds(after + 20), Event = Event.Id, Set = n, Folder = $"{Event.Folder}/Original files/{folder ?? $"Set {n}"}" };

        public Studio Open(IEnumerable<SessionRecord> sessions, Action<StudioSettings>? change = null)
        {
            foreach (var s in sessions) Files.WriteJson(Path.Combine(Data, "sessions", s.Id + ".json"), s);
            Files.WriteJson(Path.Combine(Data, "events", Event.Id + ".json"), Event);
            Files.WriteJson(Path.Combine(Data, "transfers.json"), memos);
            var studio = new Studio(Data, new PlainProtector()) { Reader = new FfmpegSound() };
            change?.Invoke(studio.Settings);
            studio.SaveSettings();
            studio.Destination.Choose(Ssd);
            return studio;
        }
        public List<string> Top => [.. Directory.GetFileSystemEntries(Path.Combine(Ssd, "DenCam", Event.Folder)).Select(f => Path.GetFileName(f)).Order(StringComparer.Ordinal)];
        public string File_(string n) => Path.Combine(Ssd, "DenCam", Event.Folder, n);
    }

    /// <summary>How much later the same sound comes in b than in a, in milliseconds.</summary>
    static double Shift(string a, string b)
    {
        var r = new FfmpegSound();
        var m = AudioAlign.Find(SoundFile.Envelope(r, b), SoundFile.Envelope(r, a))!;
        Assert.True(m.Confidence > AudioAlign.MinimumConfidence);
        return m.OffsetSeconds * 1000;
    }

    [Fact]
    public async Task An_evening_becomes_one_folder_of_files_that_start_together()
    {
        var stage = new Stage();
        string wav = Path.Combine(stage.Dir, "room.wav"), exports = Directory.CreateDirectory(Path.Combine(stage.Dir, "exports")).FullName;
        Music.Write(new Music(7).Make(150), wav);
        // The clocks are wrong by up to 90 ms, as on bad Wi-Fi. Side stopped and started again within the first set.
        SessionRecord one = stage.Set(1), again = stage.Set(1, "Set 1 (2)", 12), two = stage.Set(2, null, 120);
        stage.Camera("a", "Decks", one, wav, 30, 25, 0, 10);
        stage.Camera("b", "Front", one, wav, 30, 20, 700, 610);
        stage.Camera("c", "Side", one, wav, 30, 9, 300, 330, "INTERRUPTED");
        stage.Camera("c", "Side", again, wav, 30, 9, 14_000, 14_060);
        stage.Camera("a", "Decks", two, wav, 90, 20, 40, 20);
        two.Title = "Anna";
        await using var studio = stage.Open([one, again, two], s => (s.SoundSource, s.DjFolder) = ("folder", exports));

        // A break: the first two sets are made, and nothing is said about packing up.
        while (await studio.FinishOnceAsync()) { }
        Assert.Equal(["Original files", "Set 1 - Decks.mp4", "Set 1 - Front.mp4", "Set 1 - Side.mp4", "Set 2 Anna - Decks.mp4"], stage.Top);
        Assert.Equal(stage.Event.Id, studio.Paused?.Id);
        Assert.True(studio.PackUp?.Done);
        foreach (var f in new[] { "Front", "Side" }) Assert.InRange(Shift(stage.File_($"Set 1 - {f}.mp4"), stage.File_("Set 1 - Decks.mp4")), -10, 10);
        Assert.Equal(540, Ffmpeg.Times(stage.File_("Set 1 - Side.mp4")).Count);

        // The clean sound is exported an hour later from a program Studio cannot control. It covers both sets, and another file is noise.
        Music.Write(new Music(99).Make(100), Path.Combine(exports, "other.wav"));
        File.Copy(wav, Path.Combine(exports, "Évening é.wav"));
        foreach (var f in Directory.GetFiles(exports)) File.SetLastWriteTimeUtc(f, DateTime.UtcNow.AddMinutes(-1));
        studio.FinishEvent();
        List<string> told = [];
        studio.Finished += (a, b) => told.Add(a + ": " + b);
        while (await studio.FinishOnceAsync()) { }
        Assert.Equal(["Edit files", "Original files", "Set 1 - Audio.wav", "Set 1 - Decks.mp4", "Set 1 - Front.mp4", "Set 1 - Side.mp4", "Set 2 Anna - Audio.wav", "Set 2 Anna - Decks.mp4"], stage.Top);
        foreach (var f in new[] { "Set 1 - Decks", "Set 1 - Front", "Set 2 Anna - Decks" }) Assert.InRange(Shift(stage.File_(f + ".mp4"), stage.File_(f.Split('-')[0] + "- Audio.wav")), -10, 10);
        Assert.InRange(studio.Reader!.Seconds(stage.File_("Set 1 - Audio.wav"))!.Value - Ffmpeg.Times(stage.File_("Set 1 - Decks.mp4")).Max() - 1.0 / 30, -0.1, 0.1);
        Assert.Equal("Évening é.wav", Path.GetFileName(Assert.Single(Directory.GetFiles(stage.File_("Original files/Sound"))))); // one copy for both sets
        Assert.Contains("The clean sound is cut to every set", Assert.Single(told));

        var folder = Assert.Single(Directory.GetDirectories(stage.File_("Edit files")));
        foreach (var f in Directory.GetFiles(folder))
        {
            var t = File.ReadAllText(f);
            foreach (var n in stage.Top.Where(n => n.StartsWith("Set"))) Assert.Contains(n.Replace(" ", "%20"), t);
            Assert.DoesNotContain("000001.mp4", t);
        }
        // Nothing is made twice, also after a restart.
        studio.SaveSettings();
        await using var second = new Studio(stage.Data, new PlainProtector()) { Reader = new FfmpegSound() };
        Assert.False(await second.FinishOnceAsync());
        // Once more under other names: the old files stay.
        var e = second.FindEvent(stage.Event.Id)!;
        Assert.True(second.CanMakeAgain(e));
        second.Settings.NamePattern = "{camera} {set}";
        second.MakeAgain(e);
        while (await second.FinishOnceAsync()) { }
        foreach (var f in new[] { "Decks Set 1.mp4", "Audio Set 2 Anna.wav", "Set 1 - Decks.mp4" }) Assert.Contains(f, stage.Top);
    }

    [Fact]
    public async Task Separate_files_go_only_when_asked_and_only_after_the_check()
    {
        var stage = new Stage("Å/B: \"x\"?");
        var one = stage.Set(1);
        var wav = Path.Combine(stage.Dir, "room.wav");
        Music.Write(new Music(3).Make(60), wav);
        stage.Camera("a", "Decks", one, wav, 5, 25, 0, 0);
        await using var studio = stage.Open([one], s => s.KeepPieces = false);
        while (await studio.FinishOnceAsync()) { }
        Assert.Equal(["Original files", "Set 1 - Decks.mp4"], stage.Top);
        Assert.All(studio.Transfers, t => Assert.Equal((stage.File_("Set 1 - Decks.mp4"), TransferState.Verified), (t.Path, t.State)));
        Assert.Empty(Directory.GetFiles(stage.File_("Original files"), "*.mp4", SearchOption.AllDirectories));
        // Sound that is added later still finds its place, from the finished file.
        var e = studio.FindEvent(stage.Event.Id)!;
        Assert.Contains("Set 1", await studio.AddSoundAsync(wav, e));
        while (await studio.FinishOnceAsync()) { }
        Assert.InRange(Shift(stage.File_("Set 1 - Decks.mp4"), stage.File_("Set 1 - Audio.wav")), -10, 10);
        Assert.False(studio.CanMakeAgain(e));
    }

    [Fact]
    public void Sound_is_cut_exactly_padded_and_stretched()
    {
        const int rate = 48_000;
        string dir = Repo.Temp(), a = Path.Combine(dir, "a.wav");
        var r = new FfmpegSound();
        // A ramp, so that every sample says where it came from.
        Music.Write([.. Enumerable.Range(0, 20 * rate).Select(i => (float)i / (20 * rate))], a);
        (List<float>, SoundFile.Cutting) Cut(double from, double length, double drift)
        {
            var target = Path.Combine(dir, Guid.NewGuid() + ".wav");
            var c = SoundFile.Cut(r, a, from, length, drift, target);
            List<float> v = [];
            r.Read(target, null, (s, _, _, n) => { for (var i = 0; i < s.Length; i += n) v.Add(s[i]); return true; });
            Assert.Equal((int)(length * rate), v.Count);
            return (v, c);
        }
        var (x, c) = Cut(5, 10, 0);
        Assert.Equal(0.25, x[0], 1e-6);
        Assert.Equal(719_999 / 960_000f, x[479_999], 1e-6);
        Assert.Equal(10, c.Covered);
        (x, c) = Cut(-2, 30, 0); // begins before and ends after the recording
        Assert.Equal((0f, 0f, 20d), (x[95_999], x[96_000 + 960_000], c.Covered));
        Assert.Equal(0.05, x[96_000 + 48_000], 1e-6);
        (x, _) = Cut(1, 15, 0.0015); // a recorder that runs 1500 ppm fast
        foreach (var t in new[] { 1.0, 7.5, 14.9 }) Assert.Equal((1 + t * 1.0015) / 20, x[(int)(t * 48_000)], 2e-6);
        (_, c) = Cut(100, 3, 0);
        Assert.Equal((0f, 0d), (c.Peak, c.Covered));
    }

    [Fact]
    public void Names_are_safe_everywhere()
    {
        Assert.Equal("a b c d", FileNames.Clean("a/b:c*?\"<>|  d. "));
        Assert.DoesNotContain("/", FileNames.Clean("../.."));
        Assert.Equal(("_con", "…", "x", "_COM1.mp4"), (FileNames.Clean("con"), FileNames.Clean("…", "x"), FileNames.Clean("//", "x"), FileNames.Clean("COM1.mp4")));
        Assert.True(System.Text.Encoding.UTF8.GetByteCount(FileNames.Clean(new string('é', 200))) <= 100);
        Assert.Equal("🎧", FileNames.Clean("🎧"));
        var d = DateTimeOffset.UnixEpoch;
        Assert.Equal("Set 1 - Decks", FileNames.File("{set} - {camera}", "E", "Set 1", "Decks", d));
        Assert.Equal("E - Set 1 - Decks", FileNames.File("{event}", "E", "Set 1", "Decks", d));
        Assert.Equal("Set 1 - Decks", FileNames.File("", "E", "Set 1", "Decks", d));
        Assert.Equal("a (3).mp4", FileNames.Free("a", ".mp4", f => f is "a.mp4" or "a (2).mp4"));
    }

    // ---- Audacity ----

    /// <summary>DENCAM_AUDACITY=real uses the Audacity 3 that is open on this computer.</summary>
    [Fact]
    public async Task Audacity_records_stops_and_exports()
    {
        using var fake = Environment.GetEnvironmentVariable("DENCAM_AUDACITY") == "real" ? null : new FakeAudacity();
        using var link = fake?.Link() ?? new AudacityLink();
        var target = Path.Combine(Directory.CreateDirectory(Path.Combine(Repo.Temp(), "nina")).FullName, "é set.wav"); // on Windows this path contains \n, which Audacity reads as a line break
        Assert.True(await link.PresentAsync());
        var a = await link.BeginAsync();
        for (var i = 0; i < 2; i++) { await Task.Delay(1000); await link.KeepGoingAsync(); } // does not interrupt it
        await link.StopAsync();
        var c = Assert.Single(await link.RecordedAsync(a));
        Assert.True(c.End - c.Start > 1.8);
        Assert.Equal(c, await link.FindAsync(c));
        await link.ExportAsync(c, target);
        var b = await link.BeginAsync();
        await Task.Delay(1000);
        await link.StopAsync();
        await link.StopAsync(); // harmless
        await link.KeepGoingAsync(); // starts again when it was stopped
        await Task.Delay(1000);
        await link.StopAsync();
        Assert.Equal(2, (await link.RecordedAsync(b)).Count);
        var info = File.ReadAllBytes(target);
        Assert.Equal(24, info[34]);
        Assert.Equal(c.End - c.Start, (info.Length - 44.0) / BitConverter.ToInt32(info, 28), 0.1);
        if (fake == null) return;
        fake.Window = true;
        Assert.Equal("AUDACITY_BUSY", (await Assert.ThrowsAsync<ProtocolException>(() => link.SendAsync("GetInfo: Type=Tracks", 0.5))).Code);
        fake.Window = false;
        Assert.Equal(3, (await link.ClipsAsync()).Count); // the late answer about tracks is not taken for this one
        fake.Dispose();
        await Rig.Until(() => !link.PresentAsync().Result, 5, "closed");
        Assert.Equal("AUDACITY_CLOSED", (await Assert.ThrowsAsync<ProtocolException>(() => link.ClipsAsync())).Code);
    }

    static Task Recording(Studio studio, SoundStatus s) => Rig.Until(() => studio.Sound.Status == s, 10, s.ToString(), () => string.Join("\n", studio.LogLines));

    /// <summary>Two sets with a break, the first one recorded through a window that was open in Audacity, all by ear.</summary>
    [Fact]
    public async Task Audacity_follows_the_sets()
    {
        var stage = new Stage();
        var wav = Path.Combine(stage.Dir, "room.wav");
        Music.Write(new Music(5).Make(90), wav);
        SessionRecord one = stage.Set(1), two = stage.Set(2, null, 30);
        stage.Camera("a", "Decks", one, wav, 2, 18, 0, 0);
        stage.Camera("a", "Decks", two, wav, 30, 18, 0, 0);
        await using var studio = stage.Open([one, two], s => s.SoundSource = "audacity");
        (one, two) = (studio.Sessions.Find(one.Id)!, studio.Sessions.Find(two.Id)!);
        using var fake = new FakeAudacity(wav) { Window = true };
        var born = Stopwatch.StartNew();
        Task At(double seconds) => Task.Delay(Math.Max(0, (int)(seconds * 1000 - born.ElapsedMilliseconds)));
        studio.Audacity = fake.Link();
        studio.Update(one, r => r.Active = true);
        studio.SoundStart(one);
        await Recording(studio, SoundStatus.Problem);
        Assert.Contains("open window", Assert.Single(studio.SoundConditions()).Item4);
        fake.Window = false;
        studio.SoundCheckedAt = -20_000;
        studio.WatchSound(Studio.Now);
        await Recording(studio, SoundStatus.Recording);
        Assert.Empty(studio.SoundConditions());
        await At(21);
        studio.Update(one, r => r.Active = false);
        studio.SoundEnd(one);
        await Recording(studio, SoundStatus.Off);
        // The next set starts at once. Its recording is a new clip.
        await At(28);
        studio.Update(two, r => r.Active = true);
        studio.SoundStart(two);
        await Recording(studio, SoundStatus.Recording);
        await At(49);
        studio.Update(two, r => r.Active = false);
        studio.Settings.SoundSource = "off"; // changed in the middle: what Studio started it still ends and fetches
        studio.FinishEvent();
        await Recording(studio, SoundStatus.Off);
        while (await studio.FinishOnceAsync()) { }
        Assert.Equal(["Edit files", "Original files", "Set 1 - Audio.wav", "Set 1 - Decks.mp4", "Set 2 - Audio.wav", "Set 2 - Decks.mp4"], stage.Top);
        Assert.All(new[] { one, two }, s => Assert.True(s.Sounds![0].Heard));
        Assert.InRange(Shift(stage.File_("Set 2 - Decks.mp4"), stage.File_("Set 2 - Audio.wav")), -10, 10);
    }

    /// <summary>One recording for the whole evening. It survives the break, and dying once in between.</summary>
    [Fact]
    public async Task One_recording_for_all_sets()
    {
        var stage = new Stage();
        await using var studio = stage.Open([stage.Set(1), stage.Set(2, null, 30)], s => (s.SoundSource, s.SoundThroughBreaks) = ("audacity", true));
        using var fake = new FakeAudacity(deadAfter: 3);
        var all = studio.Sessions.All.Reverse().ToList();
        studio.Audacity = fake.Link();
        studio.Update(all[0], r => r.Active = true);
        studio.SoundStart(all[0]);
        await Recording(studio, SoundStatus.Recording);
        await Task.Delay(4000);
        for (var i = 0; i < 2; i++) { studio.SoundCheckedAt = -20_000; studio.WatchSound(Studio.Now); await studio.SoundWork; }
        Assert.Equal(SoundStatus.Recording, studio.Sound.Status);
        Assert.Single(all[0].Sounds!);
        studio.Update(all[0], r => r.Active = false);
        studio.SoundEnd(all[0]);
        await studio.SoundWork;
        await Task.Delay(1000);
        Assert.Equal(SoundStatus.Recording, studio.Sound.Status); // goes on through the break
        studio.Update(all[1], r => r.Active = true);
        studio.SoundStart(all[1]);
        Assert.Equal(all[0].Sounds![^1].Take, all[1].Sounds![0].Take);
        studio.Update(all[1], r => r.Active = false);
        studio.Update(studio.FindEvent(stage.Event.Id)!, e => e.Closed = DateTimeOffset.Now);
        studio.SoundEnd(all[1]);
        await Recording(studio, SoundStatus.Off);
        // It died once, so the evening consists of two clips, and every set knows both.
        Assert.All(all, s => Assert.Equal(2, s.Sounds!.Count(p => p.Clip != null)));
    }

    [Fact]
    public async Task The_test_button_says_what_is_wrong()
    {
        var stage = new Stage();
        var wav = Path.Combine(stage.Dir, "room.wav");
        Music.Write(new Music(5).Make(20), wav);
        await using var studio = stage.Open([], s => s.SoundSource = "audacity");
        studio.Audacity = new AudacityLink("-nothing-here");
        Assert.Contains("mod-script-pipe", (await studio.TestSoundAsync()).Text);
        using var deaf = new FakeAudacity();
        studio.Audacity = deaf.Link();
        Assert.Contains("hears nothing", (await studio.TestSoundAsync()).Text);
        using var good = new FakeAudacity(wav);
        studio.Audacity = good.Link();
        var (ok, text) = await studio.TestSoundAsync();
        Assert.True(ok && text.Contains("dB"), text);
    }
}
