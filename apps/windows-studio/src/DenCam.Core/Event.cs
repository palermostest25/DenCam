using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace DenCam.Core;

/// <summary>One evening: several sets with breaks between them, and one folder with the finished files of all of them.</summary>
public sealed class EventRecord
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Folder { get; set; } = "";
    public DateTimeOffset Started { get; set; }
    /// <summary>Null while it goes on, also during a break.</summary>
    public DateTimeOffset? Closed { get; set; }
    /// <summary>One recording in Audacity for all sets, when it runs through the breaks.</summary>
    public SoundTake? Take { get; set; }
    /// <summary>What the last edit files contained, where they are, and what was said about them.</summary>
    public string? Edited { get; set; }
    public string? EditFolder { get; set; }
    public string? Note { get; set; }
    public bool Told { get; set; }
}

/// <summary>A file in the folder of the event, ready to be imported. All files of a set begin at the same instant.</summary>
public sealed record MadeFile(string? DeviceId, string Name, string File, double LengthMs)
{
    public int Width { get; init; }
    public int Height { get; init; }
    public int Fps { get; init; }
    public string? Range { get; init; }
    public bool Audio { get; init; } = true;
    public List<string> Clips { get; init; } = [];
}

/// <summary>A recording of the clean sound that belongs to a set, and where the set begins in it.</summary>
public sealed record SetSound
{
    /// <summary>In Audacity, until it was fetched from there: first the running recording, then its clip.</summary>
    public SoundTake? Take { get; init; }
    public SoundClip? Clip { get; init; }
    /// <summary>The untouched recording, seen from the DenCam folder.</summary>
    public string? Path { get; init; }
    public double? StartMs { get; init; }
    public double? Drift { get; init; }
    /// <summary>True when the phones heard the same sound, false when only the clocks say where it belongs.</summary>
    public bool? Heard { get; init; }
    public MadeFile? Made { get; init; }
    public string? Note { get; init; }
}

public static partial class FileNames
{
    [GeneratedRegex("^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Reserved();

    /// <summary>Keeps letters of every language and removes only what a file system, or another computer's, does not take.</summary>
    public static string Clean(string s, string fallback = "Untitled")
    {
        var kept = new StringBuilder();
        foreach (var r in s.EnumerateRunes()) kept.Append(r.Value < 32 || r.Value == 127 || "/\\:*?\"<>|".Contains((char)Math.Min(r.Value, 0xFFFF)) ? " " : r.ToString());
        List<Rune> runes = [.. string.Join(' ', kept.ToString().Split(' ', StringSplitOptions.RemoveEmptyEntries)).EnumerateRunes()];
        while (runes.Sum(r => r.Utf8SequenceLength) > 100) runes.RemoveAt(runes.Count - 1);
        var name = string.Concat(runes).Trim(' ', '.');
        return name == "" ? fallback : Reserved().IsMatch(name.Split('.')[0]) ? "_" + name : name;
    }

    public static string Date(DateTimeOffset d, string format) => d.LocalDateTime.ToString(format, CultureInfo.InvariantCulture);

    public const string Standard = "{set} - {camera}";
    public const string Tokens = "{event} {set} {camera} {date} {time}";

    /// <summary>The name of a finished file without its ending. A pattern that could not tell two cameras or two sets apart is completed.</summary>
    public static string File(string pattern, string @event, string set, string camera, DateTimeOffset at)
    {
        var p = pattern.Trim();
        if (!p.Contains("{set}")) p = p == "" ? "{set}" : p + " - {set}";
        if (!p.Contains("{camera}")) p += " - {camera}";
        return Clean(p.Replace("{event}", @event).Replace("{set}", set).Replace("{camera}", camera).Replace("{date}", Date(at, "yyyy-MM-dd")).Replace("{time}", Date(at, "HH.mm")));
    }

    /// <summary>"Decks.mp4", "Decks (2).mp4" and so on; the first that is not there yet.</summary>
    public static string Free(string name, string ending, Func<string, bool> taken)
    {
        for (var n = 1; ; n++) { var f = n == 1 ? name + ending : $"{name} ({n}){ending}"; if (!taken(f)) return f; }
    }
}

/// <summary>One set as it was recorded. More than one recording belongs to it when a camera had to start again.</summary>
public sealed record SetGroup(EventRecord Event, int Number, IReadOnlyList<SessionRecord> Sessions)
{
    public string Id => $"{Event.Id}/{Number}";
    public SessionRecord First => Sessions[0];
    public bool Active => Sessions.Any(s => s.Active);
    static bool Counts(SessionCamera c) => c.Started || c.Clips.Count > 0;
    /// <summary>Everyone who took part, once.</summary>
    public IReadOnlyList<SessionCamera> Cameras => [.. Sessions.SelectMany(s => s.Cameras).Where(Counts).DistinctBy(c => c.DeviceId)];
    public IReadOnlyList<(SessionRecord Session, SessionCamera Camera)> Entries(string deviceId) => [.. Sessions.SelectMany(s => s.Cameras.Where(c => c.DeviceId == deviceId && Counts(c)).Select(c => (s, c)))];
}

public sealed partial class Studio
{
    readonly Dictionary<string, EventRecord> events = [];

    void LoadEvents()
    {
        Directory.CreateDirectory(P("events"));
        foreach (var f in Directory.EnumerateFiles(P("events"), "*.json"))
            if (Files.ReadJson<EventRecord>(f) is { Id.Length: > 0 } e) events[e.Id] = e;
    }

    public IReadOnlyList<EventRecord> Events { get { lock (gate) return [.. events.Values.OrderByDescending(e => e.Started)]; } }
    public EventRecord? FindEvent(string? id) { lock (gate) return id == null ? null : events.GetValueOrDefault(id); }
    /// <summary>The evening that goes on: recording, or in a break.</summary>
    public EventRecord? OpenEvent => Events.FirstOrDefault(e => e.Closed == null && Sets(e).Count > 0);
    public EventRecord? Paused => Sessions.Active == null ? OpenEvent : null;

    /// <summary>The sets of an event in order. Attempts in which no camera recorded are left out.</summary>
    public IReadOnlyList<SetGroup> Sets(EventRecord e)
    {
        lock (gate)
            return [.. Sessions.All.Where(s => s.Event == e.Id && (s.Active || s.Cameras.Any(c => c.Started || c.Clips.Count > 0))).GroupBy(s => s.Set ?? 1)
                .Select(g => new SetGroup(e, g.Key, [.. g.OrderBy(s => s.Started).ThenBy(s => s.Id, StringComparer.Ordinal)])).OrderBy(g => g.Number)];
    }
    public SetGroup? GroupOf(SessionRecord s) => FindEvent(s.Event) is { } e ? Sets(e).FirstOrDefault(g => g.Number == (s.Set ?? 1)) : null;

    /// <summary>"Set 2", or "Set 2 Anna" when it was given a name.</summary>
    public string Title(SetGroup g) => Title(g.Number, g.Sessions.Select(s => s.Title).FirstOrDefault(t => t != null));
    string Title(int n, string? extra) => $"{(Settings.SetWord.Trim() is { Length: > 0 } word ? word : "Set")} {n}{(extra == null ? "" : " " + extra)}";
    public int NextSet(EventRecord e) => (Sets(e).LastOrDefault()?.Number ?? 0) + 1;

    EventRecord BeginEvent(string name)
    {
        var now = DateTimeOffset.Now;
        name = name == "" ? "Session" : name;
        lock (gate)
        {
            var taken = events.Values.Select(x => x.Folder.ToLowerInvariant()).ToHashSet();
            var e = new EventRecord { Id = Guid.NewGuid().ToString(), Name = name, Started = now, Folder = FileNames.Free(FileNames.Date(now, "yyyy-MM-dd HH.mm ") + FileNames.Clean(name, "Session"), "", f => taken.Contains(f.ToLowerInvariant())) };
            events[e.Id] = e;
            Files.WriteJson(P($"events/{e.Id}.json"), e);
            return e;
        }
    }

    internal void Update(EventRecord e, Action<EventRecord> change) { lock (gate) { change(e); Files.WriteJson(P($"events/{e.Id}.json"), e); } }
    internal void Update(SessionRecord s, Action<SessionRecord> change) { lock (gate) { change(s); Sessions.Save(s); } }

    /// <summary>Ends the evening. Nothing that is recorded changes; the files for editing are made once all footage is here.</summary>
    public void FinishEvent()
    {
        if (OpenEvent is not { } e) return;
        Update(e, x => x.Closed = DateTimeOffset.Now);
        Log($"\"{e.Name}\" finished with {Sets(e).Count} sets");
        if (Sessions.Active == null) SoundEnd(null);
    }

    /// <summary>Goes on with an evening that was finished too early. The next recording becomes its next set.</summary>
    public void Reopen(EventRecord e) { if (OpenEvent == null) Update(e, x => (x.Closed, x.Told) = (null, false)); }

    /// <summary>An evening nobody finished ends by itself, six hours after its last set.</summary>
    void CloseForgotten()
    {
        if (Paused is { } e && Sets(e).SelectMany(g => g.Sessions).Max(s => s.Stopped) is { } last && DateTimeOffset.UtcNow - last > TimeSpan.FromHours(6)) FinishEvent();
    }

    /// <summary>An older recording, or one found on a phone, becomes an evening of its own, so that its files can be made like all others.</summary>
    public void Adopt(SessionRecord s)
    {
        lock (gate)
        {
            if (s.Event != null || s.Active) return;
            var e = new EventRecord { Id = s.Id, Name = s.Name, Folder = s.Folder, Started = s.Started, Closed = s.Stopped ?? s.Started, Told = true };
            events[e.Id] = e;
            Files.WriteJson(P($"events/{e.Id}.json"), e);
            (s.Event, s.Set) = (e.Id, 1);
            if (s.Sounds == null && s.MasterAudio is { } m) s.Sounds = [new() { Path = $"{s.Folder}/audio/{m}" }];
            Sessions.Save(s);
        }
    }

    // ---- waking the phones ----

    /// <summary>Turns the camera on, on every connected phone that shows DenCam and has it off. Returns when they are ready, or after ten seconds.</summary>
    public async Task WakeAsync(IEnumerable<Camera> group)
    {
        var off = group.Where(c => c.Link(Now) == LinkState.Online && !c.Armed && !c.Busy && c.State != null).ToList();
        if (off.Count == 0) return;
        var answers = await Task.WhenAll(off.Select(async c => (Camera: c, Outcome: await CommandAsync(c, "ARM"))));
        foreach (var (c, o) in answers) Log($"Turn on {c.Name}: {(o.Ok ? "done" : o.Message ?? o.Code ?? "no answer")}");
        var on = answers.Where(a => a.Outcome.Ok).Select(a => a.Camera).ToList();
        for (var end = Now + 10_000; Now < end && on.Any(c => c.Connected && c.RecState is not ("READY" or "PREFLIGHT_BLOCKED" or "ERROR")); ) await Task.Delay(100);
    }
}
