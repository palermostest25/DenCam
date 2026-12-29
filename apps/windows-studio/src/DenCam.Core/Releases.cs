using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace DenCam.Core;

/// <summary>Reads the public release list and, only when the operator asks, downloads and checks an installer.</summary>
public sealed record Release(string Version, IReadOnlyDictionary<string, Uri> Assets)
{
    public const string Page = "https://github.com/palermostest25/DenCam/releases/latest";

    public static Release? Parse(JsonObject? o)
    {
        if (o.Str("tag_name") is not { } tag || !tag.StartsWith('v')) return null;
        Dictionary<string, Uri> assets = [];
        foreach (var a in o.Arr("assets").OfType<JsonObject>())
            if (a.Str("name") is { } n && Uri.TryCreate(a.Str("browser_download_url"), UriKind.Absolute, out var u) && u is { Scheme: "https", Host: "github.com" }) assets[n] = u;
        return new(tag[1..], assets);
    }

    public bool IsNewer(string current) => System.Version.TryParse(Version, out var a) && System.Version.TryParse(current, out var b) && a > b;

    static HttpClient Client(int seconds)
    {
        var http = new HttpClient { Timeout = TimeSpan.FromSeconds(seconds) };
        http.DefaultRequestHeaders.UserAgent.ParseAdd("DenCam");
        return http;
    }

    public static async Task<Release?> LatestAsync()
    {
        try
        {
            using var http = Client(8);
            return Parse(JsonNode.Parse(await http.GetStringAsync("https://api.github.com/repos/palermostest25/DenCam/releases/latest")) as JsonObject);
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or JsonException) { return null; } // offline is normal at a gig
    }

    /// <summary>The published SHA-256 of one file, from a sha256sum list.</summary>
    public static string? Checksum(string name, string list)
    {
        foreach (var line in list.Split('\n', StringSplitOptions.TrimEntries))
            if (line.Split(' ', 2) is [var sum, var file] && Protocol.Hex64().IsMatch(sum.ToLowerInvariant()) && file.TrimStart(' ', '*') is var f && (f == name || f.EndsWith("/" + name))) return sum.ToLowerInvariant();
        return null;
    }

    /// <summary>Returns the checked file. Anything that does not match its checksum is deleted.</summary>
    public async Task<string> DownloadAsync(string name, string folder)
    {
        if (!Assets.TryGetValue(name, out var url) || !Assets.TryGetValue("SHA256SUMS", out var sums)) throw new ProtocolException("This release has no file for this computer yet.");
        using var http = Client(1800);
        var expected = Checksum(name, await http.GetStringAsync(sums)) ?? throw new ProtocolException("The release lists no checksum for this file.");
        Directory.CreateDirectory(folder);
        var target = Path.Combine(folder, name);
        await using (var from = await http.GetStreamAsync(url))
        await using (var to = File.Create(target)) await from.CopyToAsync(to);
        string found;
        await using (var f = File.OpenRead(target)) found = Convert.ToHexStringLower(await SHA256.HashDataAsync(f));
        if (found == expected) return target;
        File.Delete(target);
        throw new ProtocolException("The download does not match its checksum and was deleted.");
    }
}
