using System.Text.Json.Nodes;
using DenCam.Core;

namespace DenCam.Studio.Platform;

/// <summary>Only tells the operator that a newer release exists. It never downloads, installs or restarts anything.</summary>
static class Updates
{
    public const string Page = "https://github.com/palermostest25/DenCam/releases/latest";

    public static async Task<string?> NewerAsync()
    {
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(8) };
            http.DefaultRequestHeaders.UserAgent.ParseAdd("DenCamStudio");
            var tag = (JsonNode.Parse(await http.GetStringAsync("https://api.github.com/repos/palermostest25/DenCam/releases/latest")) as JsonObject).Str("tag_name")?.TrimStart('v');
            return Version.TryParse(tag, out var latest) && latest > Version.Parse(App.Version) ? tag : null;
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or System.Text.Json.JsonException) { return null; } // offline is normal at a gig
    }
}
