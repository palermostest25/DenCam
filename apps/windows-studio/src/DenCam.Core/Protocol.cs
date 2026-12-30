using System.Buffers.Binary;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace DenCam.Core;

/// <summary>DenCam protocol v1. Normative text: docs/protocol-v1.md</summary>
public static partial class Protocol
{
    public const int Major = 1, Minor = 3, DefaultPort = 47800, MaxChunk = 4 * 1024 * 1024;
    public const string CodeAlphabet = "23456789ABCDEFGHJKMNPQRSTVWXYZ";
    public static readonly JsonSerializerOptions Json = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public static string Sha256(ReadOnlySpan<byte> data) => Convert.ToHexStringLower(SHA256.HashData(data));

    public static string ShortFingerprint(string fp) => string.Join('-', fp[..16].ToUpperInvariant().Chunk(4).Select(c => new string(c)));

    public static string NormaliseCode(string code) => new string(code.Where(c => !char.IsWhiteSpace(c) && c != '-').ToArray()).ToUpperInvariant();

    public static byte[] SignaturePayload(string channel, string deviceId, string nonce, string fingerprint) =>
        Encoding.UTF8.GetBytes($"dencam-v1\n{channel}\n{deviceId}\n{nonce}\n{fingerprint}");

    public static bool VerifyHello(string channel, string deviceId, string publicKey, string signature, string nonce, string fingerprint)
    {
        try
        {
            var spki = Convert.FromBase64String(publicKey);
            if (Sha256(spki)[..32] != deviceId) return false;
            using var key = ECDsa.Create();
            key.ImportSubjectPublicKeyInfo(spki, out _);
            if (key.KeySize != 256) return false;
            return key.VerifyData(SignaturePayload(channel, deviceId, nonce, fingerprint), Convert.FromBase64String(signature),
                HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
        }
        catch (Exception e) when (e is FormatException or CryptographicException) { return false; }
    }

    public static string PairUri(IEnumerable<string> hosts, int port, string fingerprint, string token, string name) =>
        $"dencam://pair?v=1&h={Uri.EscapeDataString(string.Join(',', hosts))}&p={port}&fp={fingerprint}&t={token}&n={Uri.EscapeDataString(name)}";

    /// <summary>Turns any label into a safe single path component.</summary>
    public static string Sanitise(string name)
    {
        var s = Unsafe().Replace(name, "-").Trim('-');
        if (s.Length > 48) s = s[..48].TrimEnd('-');
        return s.Length == 0 ? "untitled" : s;
    }

    [GeneratedRegex("[^A-Za-z0-9_]+")] private static partial Regex Unsafe();
    [GeneratedRegex(@"\A[0-9]{6}\.mp4\z")] public static partial Regex ClipFile();
    [GeneratedRegex(@"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z")] public static partial Regex Uuid();
    [GeneratedRegex(@"\A[0-9a-f]{32}\z")] public static partial Regex Hex32();
    [GeneratedRegex(@"\A[0-9a-f]{64}\z")] public static partial Regex Hex64();
}

public sealed class ProtocolException(string message, string code = "BAD_REQUEST") : Exception(message)
{
    public string Code { get; } = code;
}

public readonly record struct Frame(JsonObject Header, byte[] Body)
{
    public string Type => Header.Str("type") ?? "";
}

public readonly record struct FrameLimits(int Header, int Body)
{
    public static readonly FrameLimits PreAuth = new(16 * 1024, 0), PostAuth = new(1024 * 1024, 8 * 1024 * 1024);
}

public static class Frames
{
    public static byte[] Encode(JsonObject header, ReadOnlySpan<byte> body = default)
    {
        var raw = Encoding.UTF8.GetBytes(header.ToJsonString(Protocol.Json));
        var frame = new byte[8 + raw.Length + body.Length];
        BinaryPrimitives.WriteInt32BigEndian(frame, raw.Length);
        BinaryPrimitives.WriteInt32BigEndian(frame.AsSpan(4), body.Length);
        raw.CopyTo(frame, 8);
        body.CopyTo(frame.AsSpan(8 + raw.Length));
        return frame;
    }

    public static async Task<Frame> ReadAsync(Stream stream, FrameLimits limits, CancellationToken ct)
    {
        var head = new byte[8];
        await stream.ReadExactlyAsync(head, ct);
        uint headerLength = BinaryPrimitives.ReadUInt32BigEndian(head), bodyLength = BinaryPrimitives.ReadUInt32BigEndian(head.AsSpan(4));
        if (headerLength == 0 || headerLength > limits.Header || bodyLength > limits.Body) throw new ProtocolException("Frame limit exceeded");
        var raw = new byte[headerLength];
        await stream.ReadExactlyAsync(raw, ct);
        var body = bodyLength == 0 ? [] : new byte[bodyLength];
        await stream.ReadExactlyAsync(body, ct);
        try
        {
            return JsonNode.Parse(raw) is JsonObject o && o.Str("type") != null ? new(o, body) : throw new ProtocolException("Invalid frame header");
        }
        catch (JsonException) { throw new ProtocolException("Invalid frame header"); }
    }
}

/// <summary>Total accessors: malformed input from a peer yields null, never an exception.</summary>
public static class JsonExtensions
{
    static JsonValue? Value(JsonObject? o, string k) => o != null && o.TryGetPropertyValue(k, out var n) ? n as JsonValue : null;
    public static string? Str(this JsonObject? o, string k) => Value(o, k) is { } v && v.TryGetValue<string>(out var s) ? s : null;
    public static bool? Bool(this JsonObject? o, string k) => Value(o, k) is { } v && v.TryGetValue<bool>(out var b) ? b : null;
    public static double? Num(this JsonObject? o, string k) => Value(o, k) is not { } v ? null
        : v.TryGetValue<double>(out var d) ? d : v.TryGetValue<long>(out var l) ? l : v.TryGetValue<int>(out var i) ? i : null;
    public static long? Int(this JsonObject? o, string k) => Value(o, k) is not { } v ? null
        : v.TryGetValue<long>(out var l) ? l : v.TryGetValue<int>(out var i) ? i : v.TryGetValue<double>(out var d) && Math.Abs(d) < 9e18 ? (long)d : null;
    public static JsonObject? Obj(this JsonObject? o, string k) => o != null && o.TryGetPropertyValue(k, out var n) ? n as JsonObject : null;
    public static JsonArray Arr(this JsonObject? o, string k) => o != null && o.TryGetPropertyValue(k, out var n) && n is JsonArray a ? a : [];
    public static IEnumerable<string> Strings(this JsonArray a) => a.OfType<JsonValue>().Select(v => v.TryGetValue<string>(out var s) ? s : null).OfType<string>();
}

/// <summary>A playable file has non-empty moov and mdat boxes and its boxes fill the file exactly.</summary>
public static class Mp4
{
    public static bool IsComplete(string path)
    {
        using var f = File.OpenRead(path);
        long at = 0;
        bool moov = false, mdat = false;
        Span<byte> head = stackalloc byte[16];
        while (at < f.Length)
        {
            if (f.Length - at < 8) return false;
            f.Position = at;
            f.ReadExactly(head[..8]);
            long size = BinaryPrimitives.ReadUInt32BigEndian(head), headerSize = 8;
            var type = Encoding.ASCII.GetString(head[4..8]);
            if (size == 1)
            {
                if (f.Length - at < 16) return false;
                f.ReadExactly(head[8..16]);
                size = BinaryPrimitives.ReadInt64BigEndian(head[8..]);
                headerSize = 16;
            }
            if (size < headerSize || size > f.Length - at) return false;
            if (type == "moov") moov = size > headerSize;
            if (type == "mdat") mdat |= size > headerSize;
            at += size;
        }
        return moov && mdat;
    }
}
