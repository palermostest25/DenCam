namespace DenCam.Core;

public enum Severity { Info, Warning, Critical }

public sealed class Alert
{
    public required string Key { get; init; }
    public required string Source { get; init; }
    public Severity Severity { get; internal set; }
    public string Message { get; internal set; } = "";
    public DateTimeOffset Since { get; init; }
    public bool Acknowledged { get; internal set; }
    internal long NotifiedAt;
}

/// <summary>
/// Turns per-tick conditions into alerts: raised once, updated in place, repeated only when they get worse or stay
/// critical and unacknowledged, and removed when the condition ends.
/// </summary>
public sealed class AlertBoard
{
    readonly Dictionary<string, Alert> active = [];
    readonly Lock gate = new();
    public long RepeatMs { get; set; } = 120_000;
    public event Action<Alert>? Notify;

    public IReadOnlyList<Alert> Active { get { lock (gate) return [.. active.Values.OrderByDescending(a => a.Severity).ThenBy(a => a.Since)]; } }
    public bool Has(string key) { lock (gate) return active.ContainsKey(key); }
    public void Acknowledge(string key) { lock (gate) if (active.TryGetValue(key, out var a)) a.Acknowledged = true; }

    public void Update(IReadOnlyCollection<(string Key, string Source, Severity Severity, string Message)> conditions, long now)
    {
        List<Alert> send = [];
        lock (gate)
        {
            foreach (var gone in active.Keys.Except(conditions.Select(c => c.Key)).ToList()) active.Remove(gone);
            foreach (var c in conditions)
            {
                if (!active.TryGetValue(c.Key, out var a))
                {
                    active[c.Key] = a = new() { Key = c.Key, Source = c.Source, Severity = c.Severity, Message = c.Message, Since = DateTimeOffset.Now, NotifiedAt = now };
                    if (c.Severity > Severity.Info) send.Add(a);
                    continue;
                }
                var worse = c.Severity > a.Severity;
                (a.Severity, a.Message) = (c.Severity, c.Message);
                if (worse) a.Acknowledged = false;
                if (worse || a.Severity == Severity.Critical && !a.Acknowledged && now - a.NotifiedAt >= RepeatMs) { a.NotifiedAt = now; send.Add(a); }
            }
        }
        foreach (var a in send) Notify?.Invoke(a);
    }
}
