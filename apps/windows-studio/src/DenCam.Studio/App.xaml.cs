using DenCam.Core;
using DenCam.Studio.Platform;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace DenCam.Studio;

public partial class App : Application
{
    static Mutex? single, setupGuard;
    public static Core.Studio Core { get; private set; } = null!;
    public static MainWindow Window { get; private set; } = null!;
    public static SleepGuard Sleep { get; } = new();
    public static string Version { get; } = typeof(App).Assembly.GetName().Version!.ToString(3);
    static DnsSd? advert;
    public static ObsLink Obs { get; } = new();
    public static PictureFeed Feed { get; private set; } = null!;
    static bool obsRolling;

    public static string ObsText => Obs.State switch
    {
        ObsState.Off => "OBS off", ObsState.Connecting => "OBS: connecting", ObsState.Failed => Obs.Problem,
        _ => Obs.Streaming ? Obs.Recording ? "OBS: live and recording" : "OBS: live" : Obs.Recording ? "OBS: recording" : "OBS: connected",
    };

    public static void ApplyObs()
    {
        var o = Core.Settings.Obs;
        if (o.Enabled) Obs.Connect(o.Host.Trim(), o.Port, Core.ObsPassword); else Obs.Disconnect();
        if (Core.Settings.PictureFeed) Feed.Start(); else Feed.Stop();
    }

    /// <summary>OBS follows the cameras, never the other way round, and a failing OBS only raises an alert.</summary>
    public static void FollowSession()
    {
        var rolling = Core.Sessions.Active?.Cameras.Any(c => c.Started) == true;
        if (rolling == obsRolling) return;
        obsRolling = rolling;
        if (Core.Settings.Obs is not { Enabled: true, FollowRecording: true }) return;
        _ = Task.Run(async () => { var r = await Obs.RecordAsync(rolling); Core.Log($"OBS recording {(rolling ? "start" : "stop")}: {(r.Ok ? "done" : r.Message ?? r.Code ?? "failed")}"); });
    }

    static IEnumerable<(string, string, Severity, string)> HostConditions()
    {
        foreach (var c in Core.RecordingNow || Core.Cameras.Any(c => c.Armed) ? Power.Conditions() : []) yield return c;
        if (Core.Settings.Obs is { Enabled: true, FollowRecording: true } && Core.RecordingNow && !Obs.Recording) yield return ("obs", "OBS", Severity.Warning, "OBS is not recording. The cameras are not affected.");
    }

    public App()
    {
        InitializeComponent();
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Core?.Log($"Fatal: {e.ExceptionObject}");
        UnhandledException += (_, e) =>
        {
            Core?.Log($"Unhandled: {e.Exception}");
            e.Handled = true; // a drawing error must never take the session coordinator down
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        // DENCAM_DATA selects another profile, for tests and side-by-side installs.
        var data = Environment.GetEnvironmentVariable("DENCAM_DATA") ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DenCam Studio");
        single = new Mutex(true, "DenCamStudio-" + Protocol.Sha256(System.Text.Encoding.UTF8.GetBytes(data))[..16], out var first);
        if (!first) { Exit(); return; }
        setupGuard = new Mutex(false, "DenCamStudioSetupGuard"); // the installer refuses to run while Studio is open
        Core = new(data, new Dpapi());
        Core.HostConditions = HostConditions;
        Core.Audio = new MasterAudio(Core);
        Obs.Log = Core.Log;
        Feed = new(Core);
        obsRolling = Core.Sessions.Active != null;
        Core.Start();
        ApplyObs();
        Advertise();
        Window = new MainWindow();
        Notifier.Attach(Core, DispatcherQueue.GetForCurrentThread());
        Window.Activate();
    }

    public static void Advertise()
    {
        advert?.Dispose();
        advert = DnsSd.Register(Core.Settings.Name, Core.Port, Core.Identity.StudioId[..16], Core.Log);
    }

    public static async Task Shutdown()
    {
        advert?.Dispose();
        Obs.Dispose();
        Feed.Dispose();
        Sleep.Release();
        await Core.DisposeAsync();
        single?.Dispose();
    }

    public static Brush Brush(string key) => (Brush)Current.Resources[key];
}
