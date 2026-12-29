using System.Diagnostics;
using DenCam.Core;

namespace DenCam.Tests;

sealed class PlainProtector : ISecretProtector { public byte[] Protect(byte[] d) => d; public byte[] Unprotect(byte[] d) => d; }

/// <summary>Real TLS against the simulated cameras in tools/. Needs Python with the packages in tools/requirements.txt (DENCAM_PYTHON selects it).</summary>
public sealed class Rig : IAsyncDisposable
{
    public readonly string Dir = Repo.Temp();
    public Studio Studio;
    public Process? Sim;

    public Rig() { Studio = Open(); Studio.Destination.Choose(Directory.CreateDirectory(Path.Combine(Dir, "ssd")).FullName); }

    public Studio Open(int port = 0)
    {
        Directory.CreateDirectory(Path.Combine(Dir, "studio"));
        var s = new Studio(Path.Combine(Dir, "studio"), new PlainProtector());
        // The older tests describe copying after the session; the ones about copying during it turn it on.
        (s.Settings.Port, s.Settings.CopyWhileRecording, s.Settings.FinishAutomatically) = (port, false, false);
        s.Start();
        return s;
    }

    public async Task StartSim(int count, params string[] args)
    {
        var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("DENCAM_PYTHON") ?? "python3") { RedirectStandardInput = true, RedirectStandardOutput = true, UseShellExecute = false };
        foreach (var a in (string[])["-u", Path.Combine(Repo.Root, "tools/dencam_ref/simulator.py"), "--stdin", "--data", Path.Combine(Dir, "phones"), .. args]) start.ArgumentList.Add(a);
        Sim = Process.Start(start)!;
        Sim.OutputDataReceived += (_, e) => Console.WriteLine(e.Data);
        Sim.BeginOutputReadLine();
        for (var i = 1; i <= count; i++)
        {
            await Sim.StandardInput.WriteLineAsync("pair " + Studio.Pairing.Create(["127.0.0.1"], Studio.Port, Studio.Identity.Fingerprint, "Test").Uri);
            await Until(() => Studio.Cameras.Count(c => c.Connected && c.State != null && c.Health != null && c.Clock != null) == i, 20, $"camera {i}");
        }
    }

    public static async Task Until(Func<bool> done, int seconds, string what, Func<string>? state = null)
    {
        for (var t = Stopwatch.StartNew(); !done();) { if (t.Elapsed.TotalSeconds > seconds) throw new TimeoutException($"{what}\n{state?.Invoke()}"); await Task.Delay(30); }
    }

    public async ValueTask DisposeAsync() { try { Sim?.Kill(true); } catch (InvalidOperationException) { } await Studio.DisposeAsync(); }
}

public class EndToEndTests
{
    [Fact]
    public async Task Four_cameras_record_through_outage_and_studio_restart_then_transfer_verified()
    {
        await using var rig = new Rig();
        await rig.StartSim(4, "--segment", "1.5", "--clip-bytes", "9000000", "--fault", "2:drop-transfer", "--fault", "3:corrupt-chunk");
        var s = await rig.Studio.RecordAsync("Perth DJ Hub", rig.Studio.Cameras);
        Assert.All(s.Cameras, c => Assert.True(c.Started, c.StartMessage));
        Assert.All(s.Cameras, c => Assert.InRange(c.StartOffsetMs!.Value, -60, 200));
        Assert.True(s.Active);

        await rig.Sim!.StandardInput.WriteLineAsync("offline 1 3");
        var first = rig.Studio.Cameras[0];
        await Rig.Until(() => !first.Connected, 5, "offline noticed");
        await Rig.Until(() => rig.Studio.Alerts.Has(first.Id + "/offline"), 5, "offline alert");
        Assert.Equal("RECORDING", first.RecState); // last known state is kept, link says offline
        Assert.Equal(LinkState.Offline, first.Link(Studio.Now));

        // Studio "crashes" and comes back on the same port with the same data.
        var port = rig.Studio.Port;
        await rig.Studio.DisposeAsync();
        await Task.Delay(500);
        rig.Studio = rig.Open(port);
        await Rig.Until(() => rig.Studio.Cameras.Count(c => c.Connected && c.RecState == "RECORDING") == 4, 40, "cameras still recording after restart");
        Assert.Equal(s.Id, rig.Studio.Sessions.Active!.Id);
        Assert.All(rig.Studio.Transfers, t => Assert.NotEqual(TransferState.Active, t.State));

        var stopped = (await rig.Studio.StopAsync())!;
        Assert.All(stopped.Cameras, c => Assert.True(c.StopConfirmed, c.StopMessage));
        Assert.False(stopped.Active);
        await Rig.Until(() => rig.Studio.Transfers.Count >= 8 && rig.Studio.Transfers.All(t => t.State == TransferState.Verified), 90, "all verified");
        Assert.All(rig.Studio.Transfers, t => Assert.Equal(t.Clip.Sha256, Protocol.Sha256(File.ReadAllBytes(t.Path!))));
        var folder = rig.Studio.Destination.Resolve(s.Folder);
        Assert.True(File.Exists(Path.Combine(folder, "session.json")));
        Assert.Equal(4, Directory.GetDirectories(Path.Combine(folder, "cameras")).Length);
        Assert.Empty(Directory.GetFiles(folder, "*.part*", SearchOption.AllDirectories));
    }

    [Fact]
    public async Task Failures_are_reported_per_camera()
    {
        await using var rig = new Rig();
        await rig.StartSim(3, "--segment", "2", "--fault", "2:fail-start", "--fault", "3:interrupt");
        var s = await rig.Studio.RecordAsync("Partial", rig.Studio.Cameras);
        Assert.Equal([true, false, true], s.Cameras.Select(c => c.Started));
        Assert.NotEqual("", s.Cameras[1].StartMessage);
        var third = rig.Studio.Cameras[2];
        await Rig.Until(() => rig.Studio.Alerts.Active.Any(a => a.Key == third.Id + "/state" && a.Severity == Severity.Critical), 10, "interruption alert");
        await rig.Studio.StopAsync();
        Assert.False(s.Active);
        Assert.Equal("", s.Cameras[0].StopMessage);
        Assert.NotEqual("", s.Cameras[2].StopMessage);
    }

    [Fact]
    public async Task Stop_reaches_a_camera_that_was_offline()
    {
        await using var rig = new Rig();
        await rig.StartSim(1, "--segment", "2");
        var s = await rig.Studio.RecordAsync("Late stop", rig.Studio.Cameras);
        await rig.Sim!.StandardInput.WriteLineAsync("offline 1 3");
        await Rig.Until(() => !rig.Studio.Cameras[0].Connected, 5, "offline");
        await rig.Studio.StopAsync();
        Assert.True(s.Active); // unconfirmed, so not presented as stopped
        await Rig.Until(() => rig.Studio.Alerts.Active.Any(a => a.Key.EndsWith("/stop")), 5, "unconfirmed stop alert");
        await Rig.Until(() => !s.Active && s.Cameras[0].StopConfirmed, 20, "stop on return");
    }

    [Fact]
    public async Task Missing_drive_holds_the_queue_and_resumes()
    {
        await using var rig = new Rig();
        var ssd = Path.Combine(rig.Dir, "ssd");
        await rig.StartSim(1, "--segment", "1", "--clip-bytes", "30000000");
        await rig.Studio.RecordAsync("Drive", rig.Studio.Cameras);
        await Task.Delay(1500);
        Directory.Move(ssd, ssd + "-unplugged");
        Directory.CreateDirectory(ssd);
        await rig.Studio.StopAsync();
        await Rig.Until(() => rig.Studio.Transfers.Count > 0 && rig.Studio.Transfers.All(t => t.State == TransferState.Waiting), 10, "waiting");
        await Rig.Until(() => rig.Studio.Alerts.Has("destination"), 5, "drive alert");
        Assert.Empty(Directory.GetFileSystemEntries(ssd));
        Directory.Delete(ssd);
        Directory.Move(ssd + "-unplugged", ssd);
        await Rig.Until(() => rig.Studio.Transfers.All(t => t.State == TransferState.Verified), 40, "resumed");
    }

    [Fact]
    public async Task Revoked_camera_is_refused()
    {
        await using var rig = new Rig();
        await rig.StartSim(1);
        await rig.Studio.UnpairAsync(rig.Studio.Cameras[0]);
        await Task.Delay(2500);
        Assert.Empty(rig.Studio.Cameras);
        Assert.Contains(rig.Studio.LogLines, l => l.Contains("NOT_PAIRED"));
    }
}
