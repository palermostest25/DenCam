using System.Diagnostics;
using System.Globalization;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using DenCam.Core;

namespace DenCam.Tests;

/// <summary>Stands in for Audacity 3 with mod-script-pipe, as observed on the real 3.7.9; tools/dencam_ref/fake_audacity.py is the same for the Mac.
/// Any question ends a recording. While <see cref="Window"/> is set it takes commands and answers none.</summary>
public sealed partial class FakeAudacity : IDisposable
{
    sealed class Clip { public double Start, End; public long Began; }
    readonly string suffix = "-" + Guid.NewGuid().ToString("N")[..8];
    readonly CancellationTokenSource stop = new();
    readonly long born = Stopwatch.GetTimestamp();
    readonly List<Clip> clips = [];
    readonly Dictionary<string, string> prefs = [];
    readonly byte[] room;
    readonly double deadAfter;
    Clip? recording;
    (double From, double To)? selection;
    bool died;
    public volatile bool Window;

    /// <param name="room">24-bit stereo WAV file at 48 kHz that this Audacity hears, from the moment it starts.</param>
    public FakeAudacity(string? room = null, double deadAfter = 0) { (this.room, this.deadAfter) = (room == null ? [] : File.ReadAllBytes(room)[44..], deadAfter); _ = Serve(); }
    public AudacityLink Link() => new(suffix);
    public void Dispose() => stop.Cancel();

    async Task Serve()
    {
        try
        {
            while (true)
            {
                await using NamedPipeServerStream to = new("ToSrvPipe" + suffix, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous), from = new("FromSrvPipe" + suffix, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
                await to.WaitForConnectionAsync(stop.Token);
                await from.WaitForConnectionAsync(stop.Token);
                using var lines = new StreamReader(to, new UTF8Encoding(false));
                try
                {
                    while (await lines.ReadLineAsync(stop.Token) is { } line)
                    {
                        while (Window) await Task.Delay(30, stop.Token);
                        var (text, ok) = Run(line);
                        await from.WriteAsync(Encoding.UTF8.GetBytes($"\n{text}\nBatchCommand finished: {(ok ? "OK" : "Failed!")}\n\n"), stop.Token);
                    }
                }
                catch (IOException) { }
            }
        }
        catch (Exception e) when (e is OperationCanceledException or ObjectDisposedException) { }
    }

    [GeneratedRegex("(\\w+)=(\"[^\"]*\"|\\S+)")] private static partial Regex Parameter();

    static double Since(long t) => Stopwatch.GetElapsedTime(t).TotalSeconds;

    (string, bool) Run(string line)
    {
        var name = line.Split(':')[0];
        var p = Parameter().Matches(line).ToDictionary(m => m.Groups[1].Value, m => m.Groups[2].Value.Trim('"').Replace("\\n", "\n").Replace("\\\\", "\\")); // as Audacity reads them
        if (recording is { } r)
        {
            r.End = r.Start + Since(r.Began);
            if (deadAfter > 0 && !died && r.End - r.Start > deadAfter) (r.End, died, recording) = (r.Start + deadAfter, true, null);
        }
        if (name.StartsWith("dencam-")) return ($"Your batch command of {name} was not recognized.", false);
        if (name is not ("SelectNone" or "Record1stChoice")) recording = null; // the real one ends a recording on nearly every command, even a question
        static double D(string s) => double.Parse(s, CultureInfo.InvariantCulture);
        switch (name)
        {
            case "GetInfo" when p["Type"] == "Clips": return (JsonSerializer.Serialize(clips.Select((c, i) => new { track = 0, start = c.Start, end = c.End, name = $"Audio 1.{i}" })), true);
            case "GetInfo" when p["Type"] == "Tracks": return (clips.Count == 0 ? "[]" : "[{\"name\":\"Audio 1\",\"kind\":\"wave\",\"channels\":2}]", true);
            case "SelectNone": selection = null; return ("", true);
            case "Record1stChoice":
                if (recording == null) { var at = clips.LastOrDefault()?.End ?? 0; clips.Add(recording = new() { Start = at, End = at, Began = Stopwatch.GetTimestamp() }); Thread.Sleep(200); }
                return ("", true);
            case "Stop" or "Undo": return ("", true);
            case "GetPreference": return (prefs.GetValueOrDefault(p["Name"], ""), prefs.ContainsKey(p["Name"]));
            case "SetPreference": prefs[p["Name"]] = p["Value"]; return ("", true);
            case "Select": selection = (D(p["Start"]), D(p["End"])); return ("", true);
            case "Export2":
                var (from, to) = selection!.Value;
                var c2 = clips.First(c => c.Start - 0.01 <= from && from < c.End);
                var frames = (int)((to - from) * 48_000);
                var data = new byte[frames * 6];
                var first = (long)((Stopwatch.GetElapsedTime(born, c2.Began).TotalSeconds + from - c2.Start) * 48_000) * 6;
                if (first < room.Length) room.AsSpan((int)first, (int)Math.Min(data.Length, room.Length - first)).CopyTo(data);
                File.WriteAllBytes(p["Filename"], [.. SoundFile.Header(48_000, 2, data.Length), .. data]);
                return ("Exported to WAV format: " + p["Filename"], true);
            default: return ("", false);
        }
    }
}
