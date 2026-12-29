using DenCam.Core;
using System.Runtime.InteropServices;
using NAudio.Wave;

namespace DenCam.Studio.Platform;

/// <summary>Decodes with Windows Media Foundation and lines each angle up with the clean DJ recording.</summary>
sealed class MasterAudio(Core.Studio core) : IAudioTools
{
    static float[] Envelope(IEnumerable<string> files)
    {
        List<float> all = [];
        foreach (var f in files)
        {
            using var reader = Open(f);
            var samples = reader.ToSampleProvider();
            all.AddRange(AudioAlign.Envelope(Mono(samples), samples.WaveFormat.SampleRate));
        }
        return [.. all];
    }

    public (string Path, double Length)? Measure(SessionRecord s)
    {
        if (s.MasterAudio == null) return null;
        try
        {
            var path = core.Destination.Resolve(s.Folder, "audio", s.MasterAudio);
            return LengthOf(path) is { } length ? (path, length) : null;
        }
        catch (InvalidOperationException) { return null; }
    }

    static WaveStream Open(string f) => Path.GetExtension(f).ToLowerInvariant() is ".aif" or ".aiff" ? new AiffFileReader(f) : new MediaFoundationReader(f);

    public double? LengthOf(string file)
    {
        try { using var reader = Open(file); return reader.TotalTime.TotalMilliseconds; }
        catch (Exception e) when (e is COMException or InvalidOperationException or IOException or FormatException or UnauthorizedAccessException) { return null; }
    }

    public void Cut(string source, double from, double length, string to)
    {
        // WAV files are read directly, which keeps their full bit depth. The others are decoded from the start, because seeking in them is not exact.
        using var reader = Path.GetExtension(source).Equals(".wav", StringComparison.OrdinalIgnoreCase) ? new WaveFileReader(source) : Open(source);
        var f = reader.WaveFormat;
        long Bytes(double ms) => (long)Math.Round(ms * f.SampleRate / 1000) * f.BlockAlign;
        long skip = Bytes(from), left = Bytes(length);
        if (reader is WaveFileReader) (reader.Position, skip) = (Math.Min(skip, reader.Length), 0);
        using var writer = new WaveFileWriter(to, f);
        var buffer = new byte[f.BlockAlign * 16384];
        int n;
        while (left > 0 && (n = reader.Read(buffer, 0, buffer.Length)) > 0)
        {
            var start = (int)Math.Min(skip, n);
            skip -= start;
            var use = (int)Math.Min(left, n - start);
            writer.Write(buffer, start, use);
            left -= use;
        }
        if (writer.Length == 0) throw new InvalidDataException("Nothing to cut");
    }

    static IEnumerable<float> Mono(ISampleProvider p)
    {
        var channels = p.WaveFormat.Channels;
        var buffer = new float[p.WaveFormat.SampleRate * channels];
        int n;
        while ((n = p.Read(buffer, 0, buffer.Length)) > 0)
            for (var i = 0; i + channels <= n; i += channels)
            {
                float sum = 0;
                for (var c = 0; c < channels; c++) sum += buffer[i + c];
                yield return sum / channels;
            }
    }

    public async Task<string> ImportAsync(SessionRecord s, string source)
    {
        if (core.Destination.Check(new FileInfo(source).Length).Status != DestinationStatus.Ready) return "The footage drive is not ready.";
        var target = core.Destination.Resolve(s.Folder, "audio", "dj-master" + Path.GetExtension(source).ToLowerInvariant());
        if (File.Exists(target)) return "This session already has a master recording. Move it away first; DenCam never replaces it.";
        Directory.CreateDirectory(Path.GetDirectoryName(target)!);
        await Task.Run(() => { File.Copy(source, target + ".part", true); File.Move(target + ".part", target); });
        s.MasterAudio = Path.GetFileName(target);
        core.Sessions.Save(s);
        core.WriteSessionFile(s);
        return "Imported.";
    }

    public async Task<string> AlignAsync(SessionRecord s)
    {
        if (s.MasterAudio == null) return "Import the DJ recording first.";
        var master = core.Destination.Resolve(s.Folder, "audio", s.MasterAudio);
        if (!File.Exists(master)) return "The footage drive is not connected.";
        return await Task.Run(() =>
        {
            var reference = Envelope([master]);
            List<string> lines = [];
            foreach (var c in s.Cameras)
            {
                var clips = core.Transfers.Where(t => t.SessionId == s.Id && t.DeviceId == c.DeviceId && t.State == TransferState.Verified && File.Exists(t.Path)).OrderBy(t => t.Clip.Seq).ToList();
                if (clips.Count == 0) { lines.Add($"{c.Name}: no copied footage yet"); continue; }
                try
                {
                    AudioAlign.Match? Probe(IEnumerable<Transfer> part) => AudioAlign.Find(reference, Envelope(part.Select(t => t.Path!)));
                    var head = clips.TakeWhile((t, i) => i == 0 || t.Clip.StartPtsUs - clips[0].Clip.StartPtsUs < 180_000_000).ToList();
                    var first = Probe(head);
                    if (first == null || first.Confidence < AudioAlign.MinimumConfidence) { lines.Add($"{c.Name}: no clear match. Set the offset by hand."); continue; }
                    c.AudioOffsetMs = Math.Round((first.OffsetSeconds - head[0].Clip.StartPtsUs / 1e6) * 1000, 1);
                    c.AudioConfidence = Math.Round(first.Confidence, 1);
                    c.AudioDriftPpm = null;
                    var tail = clips[^1];
                    var span = (tail.Clip.StartPtsUs - head[0].Clip.StartPtsUs) / 1e6;
                    if (span > 600 && tail.Clip.DurationMs > 10_000 && Probe([tail]) is { } last && last.Confidence >= AudioAlign.MinimumConfidence)
                        c.AudioDriftPpm = Math.Round((last.OffsetSeconds - first.OffsetSeconds - span) / span * 1e6, 1);
                    lines.Add($"{c.Name}: starts {c.AudioOffsetMs / 1000:0.000} s into the master (±5 ms){(c.AudioDriftPpm is { } d ? $", drift {d} ppm" : "")}");
                }
                catch (Exception e) when (e is COMException or InvalidOperationException or IOException) { lines.Add($"{c.Name}: no readable scratch audio"); }
            }
            core.Sessions.Save(s);
            core.WriteSessionFile(s);
            return string.Join('\n', lines);
        });
    }
}
