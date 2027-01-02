namespace DenCam.Core;

/// <summary>A block of interleaved samples and the time of its first one within the file. Return false to stop early.</summary>
public delegate bool SoundBlock(ReadOnlySpan<float> samples, double at, double rate, int channels);

/// <summary>Decoding differs on every platform; everything done with the samples does not.</summary>
public interface ISoundReader
{
    /// <summary>Gives the whole recording as interleaved floats, at its own rate and channels, or as mono at <paramref name="monoRate"/>.</summary>
    void Read(string path, double? monoRate, SoundBlock take);
    /// <summary>Length in seconds, or null when this is not a readable recording.</summary>
    double? Seconds(string path);
}

public static class SoundFile
{
    public static readonly string[] Extensions = [".wav", ".aif", ".aiff", ".flac", ".mp3", ".m4a"];
    /// <summary>How much of a recording is compared, in seconds.</summary>
    internal const double Head = 180;
    const double Rate = 16_000;

    /// <summary>The onset envelope of a recording, or of <paramref name="limit"/> seconds of it after the first <paramref name="skip"/>.</summary>
    public static float[] Envelope(ISoundReader r, string path, double skip = 0, double limit = double.PositiveInfinity)
    {
        double first = Math.Round(skip * Rate), most = first + limit * Rate, n = 0;
        var b = new AudioAlign.Builder(Rate);
        r.Read(path, Rate, (s, _, _, _) =>
        {
            foreach (var v in s) { if (n >= most) return false; if (n >= first) b.Add(v); n++; }
            return true;
        });
        return b.Finish();
    }

    /// <summary>The first minutes of what a phone heard, over as many files as it takes, and how long after the first picture that begins, in seconds.
    /// <paramref name="starts"/> says when the first picture of each file was taken, in seconds. Every file is put there, so nothing a decoder adds or leaves out at a
    /// seam adds up.</summary>
    public static (float[] Sound, double After) HeadOf(ISoundReader r, IReadOnlyList<string> files, IReadOnlyList<double>? starts = null)
    {
        var b = new AudioAlign.Builder(Rate);
        double n = 0, most = Head * Rate;
        double? begin = null;
        for (var i = 0; i < files.Count && n < most; i++)
        {
            var fresh = true;
            double skip = 0, shift = (starts is { } t ? t[i] - t[0] : 0) - Joiner.FirstPicture(files[i]);
            r.Read(files[i], Rate, (s, at, _, _) =>
            {
                if (fresh)
                {
                    fresh = false;
                    begin ??= at + shift;
                    if (i > 0)
                    {
                        b.Seam();
                        skip = starts == null ? 0 : n - Math.Round((at + shift - begin.Value) * Rate);
                        for (; skip < 0 && n < most; skip++, n++) b.Add(0);
                        if (n >= most) return false;
                    }
                }
                foreach (var v in s) { if (n >= most) return false; if (skip > 0) { skip--; continue; } b.Add(v); n++; }
                return true;
            });
        }
        return (b.Finish(), begin ?? 0);
    }

    public readonly record struct Cutting(float Peak, double Covered);

    /// <summary>Writes exactly <paramref name="length"/> seconds as a 24-bit WAV file, beginning <paramref name="from"/> seconds into the recording. What the recording
    /// does not cover is silence. <paramref name="drift"/> is how much faster the recorder's clock ran than the phones'; a difference nobody can hear or see is left alone.</summary>
    public static Cutting Cut(ISoundReader r, string source, double from, double length, double drift, string target)
    {
        const int taps = 32, phases = 512;
        FileStream? file = null;
        long made = 0, total = 0, index = 0, covered = 0, heldAt = 0; // heldAt is the number of the first frame that is held
        double rate = 0;
        var (channels, peak) = (0, 0f);
        float[] held = new float[1 << 17];
        int start = 0, count = 0; // the held samples lie at held[start .. start + count]
        var stretch = Math.Abs(drift) * length > 0.010 && Math.Abs(drift) < 0.002 ? 1 + drift : 1;
        // A windowed sinc, tabulated between the samples.
        var table = new float[(phases + 1) * taps];
        for (var p = 0; p <= phases; p++)
        {
            var w = new double[taps];
            for (var i = 0; i < taps; i++) { var x = i - taps / 2 + 1 - (double)p / phases; w[i] = (x == 0 ? 1 : Math.Sin(Math.PI * x) / (Math.PI * x)) * (0.5 + 0.5 * Math.Cos(Math.PI * x / (taps / 2 + 1))); }
            var sum = w.Sum();
            for (var i = 0; i < taps; i++) table[p * taps + i] = (float)(w[i] / sum);
        }
        var bytes = new byte[3_000_000];
        var used = 0;
        void Put(float v)
        {
            peak = Math.Max(peak, Math.Abs(v));
            var i = (int)Math.Clamp(Math.Round(v * 8_388_608.0, MidpointRounding.AwayFromZero), -8_388_608, 8_388_607);
            if (used + 3 > bytes.Length) { file!.Write(bytes, 0, used); used = 0; }
            (bytes[used], bytes[used + 1], bytes[used + 2]) = ((byte)i, (byte)(i >> 8), (byte)(i >> 16));
            used += 3;
        }
        // Writes frames for as long as everything they need has been read. At the end of the recording the rest is silence.
        void Advance(bool ended)
        {
            var have = heldAt + count / channels;
            var origin = (long)Math.Round(from * rate, MidpointRounding.AwayFromZero);
            while (made < total)
            {
                if (stretch == 1)
                {
                    var i = origin + made;
                    if (i >= have && !ended) break;
                    if (i < heldAt || i >= have) for (var c = 0; c < channels; c++) Put(0);
                    else { for (var c = 0; c < channels; c++) Put(held[start + (i - heldAt) * channels + c]); covered++; }
                }
                else
                {
                    var at = from * rate + made * stretch;
                    var whole = (long)Math.Floor(at);
                    if (whole + taps / 2 >= have && !ended) break;
                    if (whole < 0 || whole >= have) for (var c = 0; c < channels; c++) Put(0);
                    else
                    {
                        var part = (at - whole) * phases;
                        var row = (int)part;
                        var mix = (float)(part - row);
                        for (var c = 0; c < channels; c++)
                        {
                            float v = 0;
                            for (var k = 0; k < taps; k++)
                            {
                                var i = whole + k - taps / 2 + 1;
                                if (i >= heldAt && i < have) v += held[start + (i - heldAt) * channels + c] * (table[row * taps + k] * (1 - mix) + table[Math.Min(row + 1, phases) * taps + k] * mix);
                            }
                            Put(v);
                        }
                        covered++;
                    }
                }
                made++;
            }
            var need = (long)Math.Floor(from * rate + made * stretch) - taps;
            var drop = (int)Math.Clamp(need - heldAt, 0, count / channels);
            (start, count, heldAt) = (start + drop * channels, count - drop * channels, heldAt + drop);
        }
        try
        {
            r.Read(source, null, (s, _, hz, n) =>
            {
                if (file == null)
                {
                    (rate, channels, total) = (hz, n, (long)Math.Round(length * hz, MidpointRounding.AwayFromZero));
                    if (total <= 0 || total * channels * 3 >= 4_290_000_000) throw new ProtocolException("The set is too long for one WAV file", "SOUND");
                    file = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16);
                    file.Write(Header((int)rate, channels, total * channels * 3));
                }
                index += s.Length / channels;
                // Nothing before the first wanted sample has to be kept.
                if (index < (long)Math.Floor(from * rate) - taps) { (heldAt, start, count) = (index, 0, 0); return true; }
                if (start + count + s.Length > held.Length)
                {
                    var room = count + s.Length > held.Length / 2 ? new float[(count + s.Length) * 2] : held;
                    Array.Copy(held, start, room, 0, count);
                    (held, start) = (room, 0);
                }
                if (count == 0) heldAt = index - s.Length / channels;
                s.CopyTo(held.AsSpan(start + count));
                count += s.Length;
                Advance(false);
                return made < total;
            });
            if (file == null) throw new ProtocolException("The recording is empty", "SOUND");
            Advance(true);
            file.Write(bytes, 0, used);
            if (total * channels % 2 == 1) file.WriteByte(0);
            file.Flush(true);
            return new(peak, covered / rate);
        }
        finally { file?.Dispose(); }
    }

    public static byte[] Header(int rate, int channels, long data)
    {
        var h = new byte[44];
        void Le(int at, long v, int n) { for (var i = 0; i < n; i++) h[at + i] = (byte)(v >> (8 * i)); }
        "RIFF"u8.CopyTo(h); "WAVEfmt "u8.CopyTo(h.AsSpan(8)); "data"u8.CopyTo(h.AsSpan(36));
        Le(4, 36 + data + data % 2, 4); Le(16, 16, 4); Le(20, 1, 2); Le(22, channels, 2); Le(24, rate, 4); Le(28, (long)rate * channels * 3, 4); Le(32, channels * 3, 2); Le(34, 24, 2); Le(40, data, 4);
        return h;
    }
}
