using System.Text.Json.Nodes;
using DenCam.Core;

namespace DenCam.Tests;

public static class Repo
{
    public static string Root { get; } = Find();
    static string Find()
    {
        var d = new DirectoryInfo(AppContext.BaseDirectory);
        while (!File.Exists(Path.Combine(d.FullName, "VERSION"))) d = d.Parent!;
        return d.FullName;
    }
    public static JsonNode Vector(string name) => JsonNode.Parse(File.ReadAllText(Path.Combine(Root, "protocol/conformance", name)))!;
    public static string Temp() => Directory.CreateTempSubdirectory("dencam").FullName;
    public static byte[] Clip(int extra = 0)
    {
        var fixture = File.ReadAllBytes(Path.Combine(Root, "tools/fixtures/clip.mp4"));
        if (extra == 0) return fixture;
        var free = new byte[extra];
        Random.Shared.NextBytes(free);
        System.Buffers.Binary.BinaryPrimitives.WriteInt32BigEndian(free, extra);
        "free"u8.CopyTo(free.AsSpan(4));
        return [.. fixture, .. free];
    }
}

public class UnitTests
{
    [Fact]
    public async Task Frames_match_vectors_and_limits_hold()
    {
        foreach (var v in Repo.Vector("frames.json").AsArray().Cast<JsonObject>())
        {
            var bytes = Frames.Encode(v.Obj("header")!, Convert.FromHexString(v.Str("bodyHex")!));
            Assert.Equal(v.Str("frameHex"), Convert.ToHexStringLower(bytes));
            var back = await Frames.ReadAsync(new MemoryStream(bytes), FrameLimits.PostAuth, default);
            Assert.True(JsonNode.DeepEquals(v.Obj("header"), back.Header));
        }
        await Assert.ThrowsAsync<ProtocolException>(() => Frames.ReadAsync(new MemoryStream(Convert.FromHexString("ffffffff00000000")), FrameLimits.PostAuth, default));
        await Assert.ThrowsAsync<ProtocolException>(() => Frames.ReadAsync(new MemoryStream(Frames.Encode(new() { ["type"] = "X" }, [1])), FrameLimits.PreAuth, default));
        await Assert.ThrowsAsync<ProtocolException>(() => Frames.ReadAsync(new MemoryStream([0, 0, 0, 2, 0, 0, 0, 0, (byte)'[', (byte)']']), FrameLimits.PreAuth, default));
    }

    [Fact]
    public void Names_signatures_and_links_match_vectors()
    {
        foreach (var v in Repo.Vector("sanitise.json").AsArray().Cast<JsonObject>()) Assert.Equal(v.Str("output"), Protocol.Sanitise(v.Str("input")!));
        var h = (JsonObject)Repo.Vector("handshake.json");
        bool Check(string channel, string nonce, string fp) => Protocol.VerifyHello(channel, h.Str("deviceId")!, h.Str("publicKey")!, h.Str("signature")!, nonce, fp);
        Assert.True(Check("control", h.Str("nonce")!, h.Str("fingerprint")!));
        Assert.False(Check("transfer", h.Str("nonce")!, h.Str("fingerprint")!));
        Assert.False(Check("control", "AAAA", h.Str("fingerprint")!));
        Assert.False(Check("control", h.Str("nonce")!, new string('0', 64)));
        var p = Repo.Vector("pairing.json");
        var valid = (JsonObject)p["valid"]![0]!;
        Assert.Equal(valid.Str("uri"), Protocol.PairUri(valid.Arr("hosts").Strings(), (int)valid.Int("port")!, valid.Str("fingerprint")!, valid.Str("token")!, valid.Str("name")!));
        foreach (var v in p["codes"]!.AsArray().Cast<JsonObject>()) Assert.Equal(v.Str("output"), Protocol.NormaliseCode(v.Str("input")!));
    }

    [Fact]
    public void Pairing_offer_is_single_use_limited_and_expires()
    {
        var book = new PairingBook(Path.Combine(Repo.Temp(), "c.json"));
        var o = book.Create(["1.2.3.4"], 1, new string('a', 64), "x");
        Assert.True(book.Redeem(null, " " + o.Code[..4].ToLower() + "-" + o.Code[4..]));
        Assert.False(book.Redeem(o.Token, null));
        o = book.Create(["1.2.3.4"], 1, new string('a', 64), "x");
        for (var i = 0; i < 5; i++) Assert.False(book.Redeem(null, "WRONG234"));
        Assert.False(book.Redeem(o.Token, null));
        o = book.Create(["1.2.3.4"], 1, new string('a', 64), "x");
        book.Now = () => DateTimeOffset.UtcNow.AddMinutes(6);
        Assert.False(book.Redeem(o.Token, null));
    }

    static ClipInfo Info(byte[] data) => new(Guid.NewGuid().ToString(), 1, "000001.mp4", data.Length, Protocol.Sha256(data), 0, 1000, false);

    [Fact]
    public void Partial_file_resumes_and_distrusts_damaged_staging()
    {
        var data = Repo.Clip(5_000_000);
        var path = Path.Combine(Repo.Temp(), "a", "000001.mp4");
        var clip = Info(data);
        const int n = 1_000_000;
        void Send(PartialFile p, int count) { for (var i = 0; i < count; i++) { var piece = data.AsSpan((int)p.Offset, Math.Min(n, data.Length - (int)p.Offset)); p.Append(p.Offset, piece, Protocol.Sha256(piece)); } }
        using (var p = new PartialFile(path, clip))
        {
            Send(p, 3);
            Assert.Equal("BAD_OFFSET", Assert.Throws<ProtocolException>(() => p.Append(0, data.AsSpan(0, n), Protocol.Sha256(data.AsSpan(0, n)))).Code);
            Assert.Equal("CHUNK_HASH", Assert.Throws<ProtocolException>(() => p.Append(p.Offset, data.AsSpan(0, n), new string('0', 64))).Code);
            Assert.Equal(3 * n, p.Offset);
        }
        using (var f = File.OpenWrite(path + ".part")) { f.Position = n + 5; f.WriteByte((byte)(data[n + 5] ^ 1)); }   // bit rot in chunk 2
        using (var p = new PartialFile(path, clip)) { Assert.Equal(n, p.Offset); Send(p, 5); Assert.Equal(data.Length, p.Offset); p.Finish(); }
        Assert.Equal(data, File.ReadAllBytes(path));
        Assert.False(File.Exists(path + ".part") || File.Exists(path + ".part.json"));
    }

    [Fact]
    public void Truncated_media_is_never_published()
    {
        var data = Repo.Clip()[..^500];
        var path = Path.Combine(Repo.Temp(), "000001.mp4");
        using var p = new PartialFile(path, Info(data));
        p.Append(0, data, Protocol.Sha256(data));
        Assert.Equal("FILE_HASH", Assert.Throws<ProtocolException>(p.Finish).Code);
        Assert.False(File.Exists(path));
    }

    [Fact]
    public void Destination_rejects_another_drive_at_the_same_path_and_path_escapes()
    {
        var dir = Repo.Temp();
        var ssd = Path.Combine(dir, "ssd");
        Directory.CreateDirectory(ssd);
        var d = new Destination(Path.Combine(dir, "d.json"));
        Assert.Equal(DestinationStatus.NotChosen, d.Check().Status);
        d.Choose(ssd);
        Assert.Equal(DestinationStatus.Ready, d.Check().Status);
        Assert.Throws<ProtocolException>(() => d.Resolve("..", "x"));
        Assert.Throws<ProtocolException>(() => d.Resolve("s", "/etc/passwd"));
        Directory.Move(ssd, ssd + "-away");
        Assert.Equal(DestinationStatus.Missing, d.Check().Status);
        Directory.CreateDirectory(ssd);
        Assert.Equal(DestinationStatus.WrongDrive, d.Check().Status);
        Directory.Delete(ssd);
        Directory.Move(ssd + "-away", ssd);
        Assert.Equal(DestinationStatus.Ready, new Destination(Path.Combine(dir, "d.json")).Check().Status);
    }

    [Fact]
    public void Alerts_deduplicate_escalate_repeat_and_clear()
    {
        var board = new AlertBoard { RepeatMs = 1000 };
        var sent = new List<Severity>();
        board.Notify += a => sent.Add(a.Severity);
        (string, string, Severity, string) C(Severity s) => ("k", "Cam", s, "m");
        board.Update([C(Severity.Warning)], 0);
        board.Update([C(Severity.Warning)], 5000);
        Assert.Equal([Severity.Warning], sent);
        board.Update([C(Severity.Critical)], 5100);
        board.Update([C(Severity.Critical)], 5200);
        Assert.Equal(2, sent.Count);
        board.Update([C(Severity.Critical)], 6200);
        Assert.Equal(3, sent.Count);
        board.Acknowledge("k");
        board.Update([C(Severity.Critical)], 9000);
        Assert.Equal(3, sent.Count);
        board.Update([], 9100);
        Assert.Empty(board.Active);
    }

    [Theory]
    [InlineData(37.42)]
    [InlineData(0.0)]
    [InlineData(-4.2)]
    public void Audio_alignment_finds_a_noisy_scratch_track(double offset)
    {
        const int rate = 8000;
        var r = new Random(7);
        var master = new float[rate * 120];
        for (double t = 0; t < 119; t += 0.2 + r.NextDouble() * 0.7)
            for (int i = 0, at = (int)(t * rate); i < 800; i++) master[at + i] += (float)(Math.Exp(-i / 150.0) * (r.NextDouble() * 2 - 1));
        var clip = new float[rate * 40];
        for (var i = 0; i < clip.Length; i++)
        {
            var at = i + (int)Math.Round(offset * rate);
            clip[i] = (at >= 0 && at < master.Length ? master[at] * 0.3f : 0) + (float)(r.NextDouble() - 0.5) * 0.02f;
        }
        var m = AudioAlign.Find(AudioAlign.Envelope(master, rate), AudioAlign.Envelope(clip, rate))!;
        Assert.InRange(m.OffsetSeconds, offset - 0.006, offset + 0.006);
        Assert.True(m.Confidence > AudioAlign.MinimumConfidence, $"confidence {m.Confidence}");
        var noise = new float[rate * 40];
        for (var i = 0; i < noise.Length; i++) noise[i] = (float)r.NextDouble() - 0.5f;
        var none = AudioAlign.Find(AudioAlign.Envelope(master, rate), AudioAlign.Envelope(noise, rate))!;
        Assert.True(none.Confidence < AudioAlign.MinimumConfidence, $"noise confidence {none.Confidence}");
        // A steady tone in several files: where the files meet is not a sound to compare.
        float[] Hum(int first)
        {
            var b = new AudioAlign.Builder(rate);
            for (var i = 0; i < rate * 12; i++) { if (i > 0 && i % (rate * 4) < 40) { if (i % (rate * 4) == 0) b.Seam(); b.Add(0); } else b.Add((float)Math.Sin((i + first) * 0.345)); }
            return b.Finish();
        }
        Assert.True(AudioAlign.Find(Hum(0), Hum(7), 0, 0.15)!.Confidence < AudioAlign.MinimumConfidence);
    }
}
