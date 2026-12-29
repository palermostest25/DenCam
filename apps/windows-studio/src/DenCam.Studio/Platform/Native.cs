using System.Runtime.InteropServices;
using System.Security.Cryptography;
using DenCam.Core;
using Microsoft.UI.Dispatching;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;

namespace DenCam.Studio.Platform;

/// <summary>Encrypts the Studio identity for the signed-in Windows user.</summary>
sealed class Dpapi : ISecretProtector
{
    public byte[] Protect(byte[] data) => ProtectedData.Protect(data, null, DataProtectionScope.CurrentUser);
    public byte[] Unprotect(byte[] data) => ProtectedData.Unprotect(data, null, DataProtectionScope.CurrentUser);
}

/// <summary>Keeps the laptop awake only while a show or transfer needs it.</summary>
public sealed partial class SleepGuard
{
    [LibraryImport("kernel32.dll")] private static partial uint SetThreadExecutionState(uint flags);
    bool held;
    public void Set(bool need)
    {
        if (need == held) return;
        held = need;
        _ = SetThreadExecutionState(need ? 0x80000000 | 0x00000001 | 0x00000002 : 0x80000000);
    }
    public void Release() => Set(false);
}

static partial class Native
{
    [LibraryImport("user32.dll")] public static partial uint GetDpiForWindow(nint window);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] public static partial bool SetForegroundWindow(nint window);
}

static class Notifier
{
    static bool registered;

    public static void Attach(Core.Studio core, DispatcherQueue ui)
    {
        try { AppNotificationManager.Default.Register(); registered = true; }
        catch (Exception e) { core.Log($"Windows notifications unavailable, using in-app alerts only: {e.Message}"); }
        core.Finished += (title, text) => ui.TryEnqueue(() =>
        {
            if (!registered) return;
            try { AppNotificationManager.Default.Show(new AppNotificationBuilder().AddText(title).AddText(text).MuteAudio().BuildNotification()); }
            catch (Exception e) { core.Log($"Notification failed: {e.Message}"); }
        });
        core.Alerts.Notify += a => ui.TryEnqueue(() =>
        {
            if (core.Settings.MuteWarnings && a.Severity < Severity.Critical) return;
            if (core.Settings.AlertSound && a.Severity == Severity.Critical) Beep();
            if (!registered) return;
            try
            {
                var n = new AppNotificationBuilder().AddText(a.Severity == Severity.Critical ? $"{a.Source}: act now" : a.Source).AddText(a.Message).MuteAudio().BuildNotification();
                n.Tag = Protocol.Sha256(System.Text.Encoding.UTF8.GetBytes(a.Key))[..16];
                AppNotificationManager.Default.Show(n);
            }
            catch (Exception e) { core.Log($"Notification failed: {e.Message}"); }
        });
    }

    [DllImport("user32.dll")] static extern bool MessageBeep(uint type);
    static void Beep() => MessageBeep(0x30);
}

/// <summary>Advertises _dencam._tcp with the Windows DNS-SD responder. Discovery is optional; pairing links carry addresses.</summary>
sealed class DnsSd : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    struct Request { public uint Version, InterfaceIndex; public nint Instance; public nint Callback; public nint Context; public nint Credentials; public int Unicast; }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate void Complete(uint status, nint context, nint instance);
    [DllImport("dnsapi.dll", CharSet = CharSet.Unicode)]
    static extern nint DnsServiceConstructInstance(string service, string host, nint ip4, nint ip6, ushort port, ushort priority, ushort weight, uint count, string[] keys, string[] values);
    [DllImport("dnsapi.dll")] static extern uint DnsServiceRegister(ref Request request, nint cancel);
    [DllImport("dnsapi.dll")] static extern uint DnsServiceDeRegister(ref Request request, nint cancel);
    [DllImport("dnsapi.dll")] static extern void DnsServiceFreeInstance(nint instance);

    readonly Complete callback; // must outlive the asynchronous registration
    Request request;

    DnsSd(Request r, Complete c) { request = r; callback = c; }

    public static DnsSd? Register(string name, int port, string id, Action<string> log)
    {
        try
        {
            var label = name.Replace(".", " ");
            var instance = DnsServiceConstructInstance($"{(label.Length > 60 ? label[..60] : label)}._dencam._tcp.local", Environment.MachineName + ".local", 0, 0, (ushort)port, 0, 0, 2, ["v", "id"], ["1", id]);
            if (instance == 0) { log("Discovery could not be started"); return null; }
            Complete done = (status, _, copy) => { if (status != 0) log($"Discovery registration status {status}"); if (copy != 0) DnsServiceFreeInstance(copy); };
            var r = new Request { Version = 1, Instance = instance, Callback = Marshal.GetFunctionPointerForDelegate(done) };
            var result = DnsServiceRegister(ref r, 0);
            if (result != 9506) { log($"Discovery unavailable ({result}); use the code or address"); DnsServiceFreeInstance(instance); return null; }
            return new(r, done);
        }
        catch (Exception e) when (e is DllNotFoundException or EntryPointNotFoundException) { log("Discovery is not supported on this Windows version"); return null; }
    }

    public void Dispose() { _ = DnsServiceDeRegister(ref request, 0); GC.KeepAlive(callback); }
}
