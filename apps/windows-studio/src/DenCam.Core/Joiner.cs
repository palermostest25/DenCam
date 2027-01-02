using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace DenCam.Core;

/// <summary>
/// Joins the files of one take into a single MP4 without touching a picture: every encoded frame is copied as it is and the
/// container is written anew. Each piece keeps its measured time, so a gap stays a gap and the sound stays with the picture.
/// The Swift Studio has the same one.
/// </summary>
public static class Joiner
{
    public sealed record Piece(string Path, long StartUs, long DurationUs);
    public sealed record Result(int Frames, long DurationUs, long Bytes);

    const long VideoScale = 90_000;
    /// <summary>One AAC-LC packet of silence, for one and for two channels.</summary>
    static byte[]? Silence(int channels) => channels switch { 1 => [0x01, 0x18, 0x20, 0x07], 2 => [0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C], _ => null };

    // ---- reading ----

    readonly record struct Box(string Type, int From, int To);

    static long U32(byte[] d, int i) => BinaryPrimitives.ReadUInt32BigEndian(d.AsSpan(i, 4));
    static long U64(byte[] d, int i) => BinaryPrimitives.ReadInt64BigEndian(d.AsSpan(i, 8));
    static long I32(byte[] d, int i) => BinaryPrimitives.ReadInt32BigEndian(d.AsSpan(i, 4));
    static ProtocolException Damaged(string what) => new($"A file has an unexpected structure ({what})", "JOIN");

    static List<Box> Boxes(byte[] d, int from, int to)
    {
        List<Box> list = [];
        while (from + 8 <= to)
        {
            long size = U32(d, from);
            var head = 8;
            if (size == 1) { if (from + 16 > to) throw Damaged("size"); (size, head) = (U64(d, from + 8), 16); }
            else if (size == 0) size = to - from;
            if (size < head || size > to - from) throw Damaged("box");
            list.Add(new(Encoding.Latin1.GetString(d, from + 4, 4), from + head, from + (int)size));
            from += (int)size;
        }
        return list;
    }
    static Box? Child(byte[] d, Box b, string type) { foreach (var c in Boxes(d, b.From, b.To)) if (c.Type == type) return c; return null; }

    readonly record struct Sample(long Offset, int Size, long Dts, long Cts, bool Key);
    sealed class Track
    {
        public long Scale = 1, MediaTime;
        public byte[] Entry = [], Config = [], Head = [];
        public List<Sample> Samples = [];
        public List<(int From, int To)> Chunks = [];
        public int Channels = 1;
        public bool Reordered;
        public const long Packet = 1024;
    }
    sealed record Movie(Track Video, Track? Audio);

    static Movie Open(string path)
    {
        try
        {
            using var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            var length = f.Length;
            long at = 0;
            byte[]? moov = null;
            var b = new byte[16];
            while (at + 8 <= length)
            {
                f.Position = at;
                var n = f.ReadAtLeast(b, 16, false);
                long size = U32(b, 0), head = 8;
                if (size == 1 && n == 16) (size, head) = (U64(b, 8), 16);
                else if (size == 0) size = length - at;
                if (size < head || size > length - at) throw Damaged("box");
                if (b.AsSpan(4, 4).SequenceEqual("moov"u8))
                {
                    if (size >= 200_000_000) throw Damaged("moov");
                    f.Position = at + head;
                    moov = new byte[size - head];
                    f.ReadExactly(moov);
                }
                at += size;
            }
            if (moov == null) throw Damaged("no moov");
            Track? video = null, audio = null;
            long movieScale = 1000;
            var top = Boxes(moov, 0, moov.Length);
            foreach (var h in top.Where(x => x.Type == "mvhd").Take(1)) movieScale = Math.Max(1, U32(moov, h.From + (moov[h.From] == 1 ? 20 : 12)));
            foreach (var t in top.Where(x => x.Type == "trak"))
                if (Trak(moov, t, movieScale) is var (kind, track))
                    if (kind == "vide") video ??= track; else audio ??= track;
            if (video is not { Samples.Count: > 0 }) throw Damaged("no video");
            if (video.Samples.Concat(audio?.Samples ?? []).Any(s => s.Offset < 0 || s.Offset + s.Size > length)) throw Damaged("sample outside the file");
            return new(video, audio is { Samples.Count: > 0 } ? audio : null);
        }
        catch (Exception e) when (e is ArgumentException or IndexOutOfRangeException or OverflowException or EndOfStreamException) { throw Damaged("cut short"); }
    }

    static (string, Track)? Trak(byte[] d, Box trak, long movieScale)
    {
        if (Child(d, trak, "tkhd") is not { } head || Child(d, trak, "mdia") is not { } mdia || Child(d, mdia, "mdhd") is not { } mdhd || Child(d, mdia, "hdlr") is not { } hdlr ||
            Child(d, mdia, "minf") is not { } minf || Child(d, minf, "stbl") is not { } stbl || Child(d, stbl, "stsd") is not { } stsd || Child(d, stbl, "stts") is not { } stts ||
            Child(d, stbl, "stsz") is not { } stsz || Child(d, stbl, "stsc") is not { } stsc) return null;
        var kind = Encoding.Latin1.GetString(d, hdlr.From + 8, 4);
        if (kind is not ("vide" or "soun")) return null;
        var t = new Track { Scale = U32(d, mdhd.From + (d[mdhd.From] == 1 ? 20 : 12)) };
        if (t.Scale <= 0 || head.To - head.From < 84) throw Damaged("timescale");
        t.Head = d[(head.To - 44)..head.To]; // matrix, width and height end the box in both versions

        var entries = Boxes(d, stsd.From + 8, stsd.To);
        if (entries.Count != 1) throw Damaged("sample description");
        var e = entries[0];
        t.Entry = d[(e.From - 8)..e.To];
        if (kind == "vide")
        {
            if (e.To - e.From <= 78 || Boxes(d, e.From + 78, e.To).FirstOrDefault(c => c.Type is "avcC" or "hvcC") is not { Type: not null } c) throw Damaged("video codec");
            t.Config = [.. Encoding.Latin1.GetBytes(e.Type), .. d[c.From..c.To]];
        }
        else
        {
            if (e.Type != "mp4a" || e.To - e.From <= 28) throw Damaged("audio codec");
            t.Channels = d[e.From + 16] << 8 | d[e.From + 17];
            t.Config = Encoding.Latin1.GetBytes($"{t.Channels}/{t.Scale}");
        }

        long listed = U32(d, stsz.From + 8), same = U32(d, stsz.From + 4);
        if (listed >= 50_000_000 || same == 0 && stsz.To - stsz.From < 12 + listed * 4) throw Damaged("stsz");
        var count = (int)listed;
        int Size(int i) => same > 0 ? (int)same : (int)U32(d, stsz.From + 12 + i * 4);
        long[] dts = new long[count], cts = new long[count];
        var key = new bool[count];
        long now = 0;
        var k = 0;
        for (int i = 0, n = (int)U32(d, stts.From + 4); i < n; i++)
        {
            var p = stts.From + 8 + i * 8;
            if (p + 8 > stts.To) throw Damaged("stts");
            long many = U32(d, p), step = U32(d, p + 4);
            for (; many > 0 && k < count; many--) { dts[k++] = now; now += step; }
        }
        if (k != count) throw Damaged("stts");
        if (Child(d, stbl, "ctts") is { } ct)
        {
            k = 0;
            for (int i = 0, n = (int)U32(d, ct.From + 4); i < n; i++)
            {
                var p = ct.From + 8 + i * 8;
                if (p + 8 > ct.To) throw Damaged("ctts");
                long many = U32(d, p), v = I32(d, p + 4);
                for (; many > 0 && k < count; many--) cts[k++] = v;
            }
            t.Reordered = cts.Any(v => v != cts[0]);
        }
        if (Child(d, stbl, "stss") is { } ss)
            for (int i = 0, n = (int)U32(d, ss.From + 4); i < n; i++)
            {
                if (ss.From + 12 + i * 4 > ss.To) throw Damaged("stss");
                var at = U32(d, ss.From + 8 + i * 4) - 1;
                if (at >= 0 && at < count) key[at] = true;
            }
        else Array.Fill(key, true);
        List<long> offsets = [];
        if (Child(d, stbl, "stco") is { } co)
        {
            var n = U32(d, co.From + 4);
            if (co.To - co.From < 8 + n * 4) throw Damaged("stco");
            for (var i = 0; i < n; i++) offsets.Add(U32(d, co.From + 8 + i * 4));
        }
        else if (Child(d, stbl, "co64") is { } c6)
        {
            var n = U32(d, c6.From + 4);
            if (c6.To - c6.From < 8 + n * 8) throw Damaged("co64");
            for (var i = 0; i < n; i++) offsets.Add(U64(d, c6.From + 8 + i * 8));
        }
        // An empty last sample only says how long the final frame lasts.
        while (count > 0 && Size(count - 1) == 0) count--;
        List<(long First, long Many)> runs = [];
        for (int i = 0, n = (int)U32(d, stsc.From + 4); i < n && stsc.From + 20 + i * 12 <= stsc.To; i++) runs.Add((U32(d, stsc.From + 8 + i * 12), U32(d, stsc.From + 12 + i * 12)));
        int s = 0, run = 0;
        for (var c = 0; c < offsets.Count; c++)
        {
            while (run + 1 < runs.Count && runs[run + 1].First <= c + 1) run++;
            if (run >= runs.Count) throw Damaged("stsc");
            var at = offsets[c];
            var first = s;
            for (var many = runs[run].Many; many > 0 && s < count; many--, s++) { t.Samples.Add(new(at, Size(s), dts[s], cts[s], key[s])); at += Size(s); }
            if (s > first) t.Chunks.Add((first, s));
        }
        if (s != count) throw Damaged("chunks");

        // What the edit list cuts from the front (encoder delay), and a pause it puts there.
        if (Child(d, trak, "edts") is { } edts && Child(d, edts, "elst") is { } elst)
        {
            var wide = d[elst.From] == 1;
            for (int i = 0, n = (int)U32(d, elst.From + 4), step = wide ? 20 : 12; i < n; i++)
            {
                var p = elst.From + 8 + i * step;
                if (p + step > elst.To) throw Damaged("elst");
                long length = wide ? U64(d, p) : U32(d, p), media = wide ? U64(d, p + 8) : I32(d, p + 4);
                if (media < 0) { t.MediaTime -= length * t.Scale / movieScale; continue; }
                t.MediaTime += media;
                break;
            }
        }
        return (kind, t);
    }

    /// <summary>When the first picture of a file is shown, in seconds from the beginning of the file.</summary>
    public static double FirstPicture(string path)
    {
        var v = Open(path).Video;
        return (double)(v.Samples.Min(s => s.Dts + s.Cts) - v.MediaTime) / v.Scale;
    }

    /// <summary>When the first packet of sound is heard, in seconds from the beginning of the file, before anything is cut from the front. Null without sound.</summary>
    public static double? FirstSound(string path) => Open(path).Audio is { } a ? (double)(a.Samples[0].Dts - a.MediaTime) / a.Scale : null;

    // ---- writing ----

    /// <summary>Writes a new file and never replaces one. <paramref name="leadUs"/> is how much later than the common start this camera began: its first
    /// picture stands still for that long, so all files of a set can be laid on a timeline at the same place.</summary>
    public static Result Join(IReadOnlyList<Piece> pieces, string target, long leadUs = 0, DateTimeOffset? created = null, CancellationToken stop = default)
    {
        if (pieces.Count == 0) throw new ProtocolException("There is nothing to join", "JOIN");
        if (File.Exists(target)) throw new ProtocolException("A file with this name already exists", "FILE_EXISTS");
        var temp = Path.Combine(Path.GetDirectoryName(target)!, "." + Path.GetFileName(target) + ".part");
        try
        {
            var r = Write(pieces, Math.Max(0, leadUs), created ?? DateTimeOffset.UtcNow, temp, stop);
            File.Move(temp, target, false);
            return r;
        }
        catch { try { File.Delete(temp); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } throw; }
    }

    sealed class Out
    {
        public readonly List<uint> Sizes = [], Keys = [];
        public readonly List<long> Dts = [];
        public readonly List<int> Cts = [];
        public readonly List<(long Offset, int Samples, int Entry)> Chunks = [];
    }

    static Result Write(IReadOnlyList<Piece> pieces, long lead, DateTimeOffset created, string temp, CancellationToken stop)
    {
        var movies = pieces.Select(p => Open(p.Path)).ToList();
        List<(byte[] Config, byte[] Entry)> entries = [];
        foreach (var m in movies) if (!entries.Any(e => e.Config.AsSpan().SequenceEqual(m.Video.Config))) entries.Add((m.Video.Config, m.Video.Entry));
        var sound = movies.Select(m => m.Audio).FirstOrDefault(a => a != null);
        if (movies.Any(m => m.Audio != null && !m.Audio.Config.AsSpan().SequenceEqual(sound!.Config))) throw new ProtocolException("The sound changes its format between files", "JOIN");
        var reordered = movies.Any(m => m.Video.Reordered);
        Out video = new(), audio = new();
        long cursor = 0, end = lead, shown = long.MinValue, size, media, shift, length;
        long? lastTarget = null;
        string digest;
        using (var sink = new Sink(temp))
        {
            sink.Put([.. Be32(24), .. "ftyp"u8, .. "isom"u8, .. Be32(512), .. "isom"u8, .. "mp42"u8]);
            var mdat = sink.Position;
            sink.Put([.. Be32(1), .. "mdat"u8, .. Be64(0)]);
            media = sink.Position;
            for (var q = 0; q < pieces.Count; q++)
            {
                if (stop.IsCancellationRequested) throw new ProtocolException("Joining was interrupted", "STOPPED");
                var (p, m) = (pieces[q], movies[q]);
                lastTarget = null; // The sound is packed in 21 ms steps, so every file brings a small error. Where files meet it is put right, or a long set would drift.
                var start = lead + p.StartUs;
                var entry = entries.FindIndex(e => e.Config.AsSpan().SequenceEqual(m.Video.Config)) + 1;
                using var file = new FileStream(p.Path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16);
                byte[] Read(long offset, int bytes) { var b = new byte[bytes]; file.Position = offset; file.ReadExactly(b); return b; }
                // Files that overlap by a hair would show their pictures in the wrong order. The later one moves, as a whole.
                long t = m.Video.Scale, origin = (start * VideoScale + 500_000) / 1_000_000;
                long first = long.MaxValue, last = long.MinValue;
                // A piece begins with its first picture. Its sound can begin a little earlier, which the container writes as an empty stretch of video.
                foreach (var s in m.Video.Samples) { var x = (s.Dts + s.Cts - m.Video.MediaTime) * VideoScale / t; (first, last) = (Math.Min(first, x), Math.Max(last, x)); }
                var place = (shown == long.MinValue ? origin : Math.Max(origin, shown + 1)) - first;
                shown = Math.Max(shown, place + last);
                var work = m.Video.Chunks.Select(c => (At: m.Video.Samples[c.From].Offset, Video: true, c.From, c.To)).Concat(m.Audio == null ? [] : m.Audio.Chunks.Select(c => (At: m.Audio.Samples[c.From].Offset, Video: false, c.From, c.To))).OrderBy(c => c.At);
                foreach (var (_, isVideo, from, to) in work)
                {
                    var (at0, o) = (sink.Position, isVideo ? video : audio);
                    var before = o.Sizes.Count;
                    if (isVideo)
                    {
                        // One read for the whole chunk: its samples lie next to each other.
                        var bytes = 0;
                        for (var i = from; i < to; i++) bytes = checked(bytes + m.Video.Samples[i].Size);
                        sink.Put(Read(m.Video.Samples[from].Offset, bytes));
                        for (var i = from; i < to; i++)
                        {
                            var s = m.Video.Samples[i];
                            var presented = place + Scaled(s.Dts + s.Cts - m.Video.MediaTime, t);
                            var at = reordered ? place + Scaled(s.Dts - m.Video.MediaTime, t) : presented;
                            at = video.Dts.Count == 0 ? Math.Min(at, 0) : Math.Max(at, video.Dts[^1] + 1);
                            if (s.Key) video.Keys.Add((uint)video.Sizes.Count + 1);
                            video.Sizes.Add((uint)s.Size);
                            video.Cts.Add(!reordered ? 0 : (int)Math.Clamp((video.Dts.Count == 0 ? Math.Min(presented, 0) : presented) - at, int.MinValue, int.MaxValue));
                            video.Dts.Add(at);
                        }
                    }
                    else
                        for (var i = from; i < to; i++)
                        {
                            var (a, s) = (m.Audio!, m.Audio!.Samples[i]);
                            long target = start * a.Scale / 1_000_000 + s.Dts - a.MediaTime - first * a.Scale / VideoScale, limit = (start + p.DurationUs) * a.Scale / 1_000_000;
                            // The encoder's run-in and run-out lie outside the piece and would push everything after them.
                            if (target + Track.Packet <= start * a.Scale / 1_000_000 || target >= limit || target + Track.Packet / 2 < 0) continue;
                            var jump = lastTarget is not { } l || Math.Abs(target - l - Track.Packet) > a.Scale * 3 / 100;
                            var off = target - cursor;
                            // A hole is filled with silence at once. A slow drift between the clocks is left alone until it could be noticed.
                            if (jump || Math.Abs(off) > a.Scale * 4 / 100)
                            {
                                if (off < -Track.Packet * 3 / 4) continue;
                                if (off > Track.Packet * 3 / 4)
                                {
                                    var quiet = Silence(a.Channels) ?? throw Damaged("audio channels");
                                    for (var n = (off + Track.Packet / 2) / Track.Packet; n > 0; n--) { sink.Put(quiet); audio.Sizes.Add((uint)quiet.Length); cursor += Track.Packet; }
                                }
                            }
                            lastTarget = target;
                            sink.Put(Read(s.Offset, s.Size));
                            audio.Sizes.Add((uint)s.Size);
                            cursor += Track.Packet;
                        }
                    if (o.Sizes.Count - before is > 0 and var many) o.Chunks.Add((at0, many, isVideo ? entry : 1));
                }
                end = Math.Max(end, start + p.DurationUs);
            }
            size = sink.Position - media;
            digest = sink.FinishMedia();

            shift = reordered ? Math.Max(0, -video.Dts[0]) : 0;
            length = end * VideoScale / 1_000_000;
            for (var i = 0; i < video.Dts.Count; i++) video.Dts[i] += shift;
            var stamp = Be32(Math.Clamp(created.ToUnixTimeSeconds() + 2_082_844_800, 0, uint.MaxValue));
            byte[] unity = [.. Be32(0x10000), .. Be32(0), .. Be32(0), .. Be32(0), .. Be32(0x10000), .. Be32(0), .. Be32(0), .. Be32(0), .. Be32(0x4000_0000)];
            var tracks = TrakBox(1, "vide", video, VideoScale, length, [.. entries.Select(e => e.Entry)], movies[0].Video.Head, shift, stamp);
            if (sound != null && audio.Sizes.Count > 0) tracks = [.. tracks, .. TrakBox(2, "soun", audio, sound.Scale, cursor, [sound.Entry], [.. unity, .. Be64(0)], 0, stamp)];
            var mvhd = Full("mvhd", 0, 0, [.. stamp, .. stamp, .. Be32(VideoScale), .. Be32(length), .. Be32(0x10000), .. Be16(0x0100), .. Be16(0), .. Be64(0), .. unity, .. new byte[24], .. Be32(3)]);
            sink.Put(MakeBox("moov", [.. mvhd, .. tracks]));
            sink.Patch(Be64(size + 16), mdat + 8);
        }

        // Read everything back from the drive before anyone relies on it.
        if (Check(temp, media, size) != digest) throw new ProtocolException("The joined file does not match what was written", "JOIN");
        var back = Open(temp);
        if (back.Video.Samples.Count != video.Sizes.Count || (back.Audio?.Samples.Count ?? 0) != audio.Sizes.Count || video.Sizes.Count != movies.Sum(m => m.Video.Samples.Count)) throw new ProtocolException("The joined file is incomplete", "JOIN");
        return new(video.Sizes.Count, end, new FileInfo(temp).Length);
    }

    static long Scaled(long v, long scale) => (v * VideoScale + scale / 2) / scale;

    static byte[] TrakBox(int id, string kind, Out o, long scale, long duration, List<byte[]> entries, byte[] tail, long edit, byte[] stamp)
    {
        var isVideo = kind == "vide";
        byte[] Table(string type, int version, IEnumerable<long> values, int count, byte[]? head = null)
        {
            using var b = new MemoryStream();
            if (head != null) b.Write(head);
            b.Write(Be32(count));
            foreach (var v in values) b.Write(Be32(v));
            return Full(type, version, 0, b.ToArray());
        }
        List<(long Count, long Value)> steps = [];
        void Step(List<(long Count, long Value)> l, long v) { if (l.Count > 0 && l[^1].Value == v) l[^1] = (l[^1].Count + 1, v); else l.Add((1, v)); }
        if (isVideo) for (var i = 0; i < o.Dts.Count; i++) Step(steps, (i + 1 < o.Dts.Count ? o.Dts[i + 1] : Math.Max(o.Dts[i] + 1, duration + edit)) - o.Dts[i]);
        else steps.Add((o.Sizes.Count, Track.Packet));
        using var table = new MemoryStream();
        table.Write(Full("stsd", 0, 0, [.. Be32(entries.Count), .. entries.SelectMany(e => e)]));
        table.Write(Table("stts", 0, steps.SelectMany(s => new[] { s.Count, s.Value }), steps.Count));
        if (o.Cts.Any(c => c != 0))
        {
            List<(long Count, long Value)> c = [];
            foreach (var v in o.Cts) Step(c, v);
            table.Write(Table("ctts", 1, c.SelectMany(s => new[] { s.Count, s.Value }), c.Count));
        }
        if (isVideo && o.Keys.Count < o.Sizes.Count) table.Write(Table("stss", 0, o.Keys.Select(k => (long)k), o.Keys.Count));
        List<(int First, int Samples, int Entry)> runs = [];
        for (var i = 0; i < o.Chunks.Count; i++) if (runs.Count == 0 || runs[^1].Samples != o.Chunks[i].Samples || runs[^1].Entry != o.Chunks[i].Entry) runs.Add((i + 1, o.Chunks[i].Samples, o.Chunks[i].Entry));
        table.Write(Table("stsc", 0, runs.SelectMany(r => new long[] { r.First, r.Samples, r.Entry }), runs.Count));
        table.Write(Table("stsz", 0, o.Sizes.Select(s => (long)s), o.Sizes.Count, Be32(0)));
        table.Write(Table("co64", 0, o.Chunks.SelectMany(c => new[] { c.Offset >> 32, c.Offset & 0xFFFF_FFFF }), o.Chunks.Count));
        var movieLength = isVideo ? duration : duration * VideoScale / scale;
        var tkhd = Full("tkhd", 0, 3, [.. stamp, .. stamp, .. Be32(id), .. Be32(0), .. Be32(movieLength), .. Be64(0), .. Be16(0), .. Be16(0), .. Be16(isVideo ? 0 : 0x0100), .. Be16(0), .. tail]);
        var edts = edit > 0 ? MakeBox("edts", Full("elst", 0, 0, [.. Be32(1), .. Be32(movieLength), .. Be32(edit), .. Be32(0x10000)])) : [];
        var mdhd = Full("mdhd", 0, 0, [.. stamp, .. stamp, .. Be32(scale), .. Be32(duration + edit), .. Be16(0x55C4), .. Be16(0)]);
        var hdlr = Full("hdlr", 0, 0, [.. Be32(0), .. Encoding.Latin1.GetBytes(kind), .. new byte[12], .. Encoding.Latin1.GetBytes(isVideo ? "Video" : "Sound"), 0]);
        var dinf = MakeBox("dinf", Full("dref", 0, 0, [.. Be32(1), .. Full("url ", 0, 1, [])]));
        return MakeBox("trak", [.. tkhd, .. edts, .. MakeBox("mdia", [.. mdhd, .. hdlr, .. MakeBox("minf", [.. isVideo ? Full("vmhd", 0, 1, new byte[8]) : Full("smhd", 0, 0, Be32(0)), .. dinf, .. MakeBox("stbl", table.ToArray())])])]);
    }

    static string Check(string path, long from, long size)
    {
        using var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1, FileOptions.SequentialScan);
        f.Position = from;
        using var h = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var b = new byte[4_194_304];
        while (size > 0)
        {
            var n = f.Read(b, 0, (int)Math.Min(size, b.Length));
            if (n == 0) throw Damaged("short file");
            h.AppendData(b, 0, n);
            size -= n;
        }
        return Convert.ToHexStringLower(h.GetHashAndReset());
    }

    /// <summary>Hashes what goes into the media part. Everything is flushed to the drive when it is closed.</summary>
    sealed class Sink(string path) : IDisposable
    {
        readonly FileStream file = new(path, FileMode.Create, FileAccess.Write, FileShare.None, 8_388_608);
        readonly IncrementalHash hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        int puts;
        bool finished;
        public long Position { get; private set; }
        public void Put(byte[] b) { file.Write(b); Position += b.Length; if (++puts > 2 && !finished) hash.AppendData(b); } // ftyp and the mdat header come first
        public string FinishMedia() { finished = true; return Convert.ToHexStringLower(hash.GetHashAndReset()); }
        public void Patch(byte[] b, long at) { file.Position = at; file.Write(b); file.Position = Position; file.Flush(true); }
        public void Dispose() { file.Dispose(); hash.Dispose(); }
    }

    static byte[] Be16(int v) => [(byte)(v >> 8), (byte)v];
    static byte[] Be32(long v) => [(byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v];
    static byte[] Be64(long v) => [.. Be32(v >> 32), .. Be32(v)];
    static byte[] MakeBox(string type, byte[] body) => [.. Be32(body.Length + 8), .. Encoding.Latin1.GetBytes(type), .. body];
    static byte[] Full(string type, int version, int flags, byte[] body) => MakeBox(type, [(byte)version, .. Be32(flags).AsSpan(1), .. body]);
}
