using System.Runtime.InteropServices;
using DenCam.Core;

namespace DenCam.Studio.Platform;

public enum Shortcut { Record = 1, Stop = 2, Pause = 3 }

/// <summary>Registered with Windows only while the operator wants them. Windows refuses a combination another app already owns.</summary>
static partial class Hotkeys
{
    public const string Help = "Ctrl+Alt+Shift+R starts all cameras, P pauses them, S asks to stop them, each with Ctrl+Alt+Shift, also while another app is in front.";
    delegate nint SubclassProc(nint window, uint message, nint w, nint l, nuint id, nuint data);
    [LibraryImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool RegisterHotKey(nint window, int id, uint modifiers, uint key);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool UnregisterHotKey(nint window, int id);
    [DllImport("comctl32.dll")] static extern bool SetWindowSubclass(nint window, SubclassProc proc, nuint id, nuint data);
    [DllImport("comctl32.dll")] static extern nint DefSubclassProc(nint window, uint message, nint w, nint l);
    static SubclassProc? hook; // Windows keeps a pointer to it
    static nint window;

    public static void Attach(nint handle, Action<Shortcut> pressed)
    {
        window = handle;
        hook = (h, m, w, l, _, _) =>
        {
            if (m == 0x0312 && w is 1 or 2 or 3) { pressed((Shortcut)(int)w); return 0; }
            return DefSubclassProc(h, m, w, l);
        };
        SetWindowSubclass(window, hook, 1, 0);
    }

    /// <summary>False when a combination is taken.</summary>
    public static bool Set(bool on)
    {
        UnregisterHotKey(window, 1);
        UnregisterHotKey(window, 2);
        UnregisterHotKey(window, 3);
        if (!on) return true;
        const uint keys = 0x0001 | 0x0002 | 0x0004 | 0x4000; // Alt, Ctrl, Shift, no repeat
        if (RegisterHotKey(window, 1, keys, 'R') && RegisterHotKey(window, 2, keys, 'S') && RegisterHotKey(window, 3, keys, 'P')) return true;
        Set(false);
        return false;
    }
}

static partial class Power
{
    [StructLayout(LayoutKind.Sequential)] struct Status { public byte Line, Flag, Percent, Saver; public int Seconds, FullSeconds; }
    [LibraryImport("kernel32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetSystemPowerStatus(out Status s);

    public static IEnumerable<(string, string, Severity, string)> Conditions()
    {
        // Flag 128: no battery. 255 means unknown.
        if (!GetSystemPowerStatus(out var s) || s.Line != 0 || (s.Flag & 128) != 0 || s.Percent > 100) yield break;
        yield return ("power", "This PC", s.Percent < 15 ? Severity.Critical : Severity.Warning, $"Running on battery, {s.Percent} %. Connect the charger and keep the lid open; a closed lid puts the PC to sleep.");
    }
}
