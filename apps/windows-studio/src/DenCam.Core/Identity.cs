using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;

namespace DenCam.Core;

/// <summary>Protects secrets at rest. The Windows app supplies DPAPI; tests use a pass-through.</summary>
public interface ISecretProtector
{
    byte[] Protect(byte[] data);
    byte[] Unprotect(byte[] data);
}

public sealed class StudioIdentity
{
    public X509Certificate2 Certificate { get; }
    public string Fingerprint { get; }
    public string StudioId => Fingerprint[..32];

    StudioIdentity(X509Certificate2 c) { Certificate = c; Fingerprint = Protocol.Sha256(c.RawData); }

    public static StudioIdentity Load(string path, ISecretProtector protector)
    {
        byte[] pfx;
        if (File.Exists(path)) pfx = protector.Unprotect(File.ReadAllBytes(path));
        else
        {
            using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
            var request = new CertificateRequest("CN=DenCam Studio", key, HashAlgorithmName.SHA256);
            using var c = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(20));
            pfx = c.Export(X509ContentType.Pfx);
            Files.WriteAtomic(path, protector.Protect(pfx));
        }
        // SChannel cannot use ephemeral keys, so the key lives in the user's key store while the app runs.
        return new(X509CertificateLoader.LoadPkcs12(pfx, null, X509KeyStorageFlags.UserKeySet));
    }
}

public sealed record PairedCamera(string DeviceId, string PublicKey, string Name, string Model, string Platform, DateTimeOffset PairedAt);

public sealed record PairingOffer(string Uri, string Code, string Token, DateTimeOffset Expires) { internal int Attempts = 5; }

/// <summary>Enrolled phones plus at most one live single-use offer.</summary>
public sealed class PairingBook
{
    readonly string path;
    readonly Lock gate = new();
    readonly Dictionary<string, PairedCamera> cameras;
    PairingOffer? offer;
    public Func<DateTimeOffset> Now = () => DateTimeOffset.UtcNow;

    public PairingBook(string path)
    {
        this.path = path;
        cameras = (Files.ReadJson<List<PairedCamera>>(path) ?? []).ToDictionary(c => c.DeviceId);
    }

    public IReadOnlyList<PairedCamera> All { get { lock (gate) return [.. cameras.Values.OrderBy(c => c.PairedAt)]; } }
    public PairedCamera? Find(string id) { lock (gate) return cameras.GetValueOrDefault(id); }
    public PairingOffer? Current { get { lock (gate) return offer is { } o && Now() < o.Expires ? o : null; } }

    public PairingOffer Create(IEnumerable<string> hosts, int port, string fingerprint, string name)
    {
        var token = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16));
        var code = RandomNumberGenerator.GetString(Protocol.CodeAlphabet, 8);
        lock (gate) return offer = new(Protocol.PairUri(hosts.Take(8), port, fingerprint, token, name), code, token, Now().AddMinutes(5));
    }

    public void Withdraw() { lock (gate) offer = null; }

    public bool Redeem(string? token, string? code)
    {
        lock (gate)
        {
            if (offer is not { } o || Now() >= o.Expires) { offer = null; return false; }
            var ok = token != null && Same(token, o.Token) || code != null && Same(Protocol.NormaliseCode(code), o.Code);
            if (ok || --o.Attempts <= 0) offer = null;
            return ok;
        }
    }

    static bool Same(string a, string b) => CryptographicOperations.FixedTimeEquals(System.Text.Encoding.UTF8.GetBytes(a), System.Text.Encoding.UTF8.GetBytes(b));

    public void Enrol(PairedCamera c) { lock (gate) { cameras[c.DeviceId] = c; Save(); } }
    public void Remove(string id) { lock (gate) { cameras.Remove(id); Save(); } }
    void Save() => Files.WriteJson(path, cameras.Values.ToList());
}

public static class Files
{
    static readonly JsonSerializerOptions Options = new() { WriteIndented = true, PropertyNamingPolicy = JsonNamingPolicy.CamelCase, Encoder = Protocol.Json.Encoder };

    public static void WriteAtomic(string path, byte[] data)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temp = path + ".tmp";
        using (var f = new FileStream(temp, FileMode.Create, FileAccess.Write)) { f.Write(data); f.Flush(true); }
        File.Move(temp, path, true);
    }
    public static void WriteJson<T>(string path, T value) => WriteAtomic(path, JsonSerializer.SerializeToUtf8Bytes(value, Options));
    public static T? ReadJson<T>(string path) where T : class
    {
        try { return File.Exists(path) ? JsonSerializer.Deserialize<T>(File.ReadAllBytes(path), Options) : null; }
        catch (JsonException)
        {
            File.Move(path, path + ".damaged", true); // keep the evidence, start clean
            return null;
        }
    }
}

public static class LocalNetwork
{
    public sealed record Address(string Interface, string Ip, bool Wireless);

    /// <summary>Usable private addresses, Wi-Fi and Ethernet first, virtual adapters last.</summary>
    public static List<Address> Addresses() => [.. NetworkInterface.GetAllNetworkInterfaces()
        .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType is not (NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel))
        .SelectMany(n => n.GetIPProperties().UnicastAddresses.Select(a => (n, a)))
        .Where(x => x.a.Address.AddressFamily == AddressFamily.InterNetwork && !x.a.Address.ToString().StartsWith("169.254."))
        .OrderBy(x => x.n.GetIPProperties().GatewayAddresses.Count == 0)
        .ThenBy(x => x.n.Description.Contains("virtual", StringComparison.OrdinalIgnoreCase) || x.n.Name.StartsWith("vEthernet") || x.n.Name.StartsWith("docker") || x.n.Name.StartsWith("br-"))
        .Select(x => new Address(x.n.Name, x.a.Address.ToString(), x.n.NetworkInterfaceType == NetworkInterfaceType.Wireless80211))];
}
