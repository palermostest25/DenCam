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
        Core.Start();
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
        Sleep.Release();
        await Core.DisposeAsync();
        single?.Dispose();
    }

    public static Brush Brush(string key) => (Brush)Current.Resources[key];
}
