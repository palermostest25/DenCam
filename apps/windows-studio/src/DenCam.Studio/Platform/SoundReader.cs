using System.Runtime.InteropServices;
using DenCam.Core;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace DenCam.Studio.Platform;

/// <summary>Reads everything Windows can: the sound of the phones' videos, FLAC, MP3 and M4A through Media Foundation, WAV and AIFF directly at their full depth.</summary>
sealed class SoundReader : ISoundReader
{
    static WaveStream Open(string path)
    {
        switch (Path.GetExtension(path).ToLowerInvariant())
        {
            case ".wav": return new WaveFileReader(path);
            case ".aif" or ".aiff":
                try { return new AiffFileReader(path); } catch (Exception e) when (e is FormatException or InvalidOperationException or NotSupportedException) { }
                break;
        }
        return new MediaFoundationReader(path, new() { RequestFloatOutput = true });
    }

    static Exception Unreadable(string path, Exception e) => new ProtocolException($"Windows cannot read the sound of {Path.GetFileName(path)}: {e.Message.Trim()}", "NO_AUDIO");
    static bool Expected(Exception e) => e is COMException or InvalidOperationException or FormatException or ArgumentException or NotSupportedException or InvalidDataException or EndOfStreamException;

    public double? Seconds(string path)
    {
        try { using var r = Open(path); return r.TotalTime.TotalSeconds is > 0 and var s ? s : null; }
        catch (Exception e) when (Expected(e) || e is IOException or UnauthorizedAccessException) { return null; }
    }

    public void Read(string path, double? monoRate, SoundBlock take)
    {
        WaveStream file;
        try { file = Open(path); } catch (Exception e) when (Expected(e)) { throw Unreadable(path, e); }
        using var closing = file;
        ISampleProvider p = new Samples(file, monoRate != null);
        if (monoRate is { } r && (int)r != p.WaveFormat.SampleRate) p = new WdlResamplingSampleProvider(p, (int)r);
        double rate = p.WaveFormat.SampleRate, begin = Path.GetExtension(path).ToLowerInvariant() is ".mp4" or ".mov" ? Joiner.FirstSound(path) ?? 0 : 0;
        var channels = p.WaveFormat.Channels;
        var buffer = new float[channels * 16384];
        for (long at = 0; ;)
        {
            int n;
            try { n = p.Read(buffer, 0, buffer.Length); } catch (Exception e) when (Expected(e)) { throw Unreadable(path, e); }
            if (n == 0 || !take(buffer.AsSpan(0, n), begin + at / rate, rate, channels)) return;
            at += n / channels;
        }
    }

    /// <summary>Whole numbers of any depth, or floats, as floats: mixed to one channel, or the first two as they are.</summary>
    sealed class Samples : ISampleProvider
    {
        readonly WaveStream source;
        readonly int width, from, to;
        readonly bool real;
        byte[] raw = [];
        public WaveFormat WaveFormat { get; }

        public Samples(WaveStream s, bool mono)
        {
            var f = s.WaveFormat;
            real = f.Encoding == WaveFormatEncoding.IeeeFloat || f is WaveFormatExtensible x && x.ToStandardWaveFormat().Encoding == WaveFormatEncoding.IeeeFloat;
            (source, width, from, to) = (s, f.BlockAlign / f.Channels, f.Channels, mono ? 1 : Math.Min(2, f.Channels));
            if (!real && f.Encoding is not (WaveFormatEncoding.Pcm or WaveFormatEncoding.Extensible) || real && width is not (4 or 8) || !real && width is < 1 or > 4) throw new NotSupportedException($"{f.Encoding}, {f.BitsPerSample} bit");
            WaveFormat = WaveFormat.CreateIeeeFloatWaveFormat(f.SampleRate, to);
        }

        float Value(int at) => (real, width) switch
        {
            (true, 4) => BitConverter.ToSingle(raw, at),
            (true, _) => (float)BitConverter.ToDouble(raw, at),
            (_, 1) => (raw[at] - 128) / 128f,
            (_, 2) => BitConverter.ToInt16(raw, at) / 32768f,
            (_, 3) => (raw[at] << 8 | raw[at + 1] << 16 | raw[at + 2] << 24) / 2147483648f,
            _ => BitConverter.ToInt32(raw, at) / 2147483648f,
        };

        public int Read(float[] buffer, int offset, int count)
        {
            int block = width * from, want = count / to * block, have = 0;
            if (raw.Length < want) raw = new byte[want];
            while (have < want)
            {
                // NAudio's AIFF reader can only fill an array from its beginning.
                var into = have == 0 ? raw : new byte[want - have];
                var n = source.Read(into, 0, want - have);
                if (n <= 0) break;
                if (have > 0) into.AsSpan(0, n).CopyTo(raw.AsSpan(have));
                have += n;
            }
            var frames = have / block;
            for (var i = 0; i < frames; i++)
                if (to == from || to == 2) for (var c = 0; c < to; c++) buffer[offset + i * to + c] = Value(i * block + c * width);
                else { float sum = 0; for (var c = 0; c < from; c++) sum += Value(i * block + c * width); buffer[offset + i] = sum / from; }
            return frames * to;
        }
    }
}
