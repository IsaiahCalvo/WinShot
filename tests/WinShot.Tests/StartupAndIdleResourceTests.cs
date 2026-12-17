using System.Diagnostics;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using Xunit;
using Xunit.Abstractions;

namespace WinShot.Tests;

[Collection(nameof(ReleasePublishCollection))]
public class StartupAndIdleResourceTests(ITestOutputHelper output)
{
    [Fact]
    public async Task IdlePreparationYieldsToInputAndKeepsOneEmptyShell()
    {
        // A fresh host gives us a cold WPF dispatcher without taking the one
        // Application used by the other editor tests in the parent process.
        const string marker = "WINSHOT_RESOURCE_PROBE";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(IdlePreparationYieldsToInputAndKeepsOneEmptyShell)}",
                    "--Logger:console;verbosity=detailed" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            output.WriteLine(report);
            Assert.True(child.ExitCode == 0 && report.Contains("Idle resources"), report);
            return;
        }

        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try { Probe(); done.SetResult(); }
            catch (Exception ex) { done.SetException(ex); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await done.Task;
    }

    private void Probe()
    {
        var startup = Stopwatch.StartNew();
        var settings = new SettingsService();
        // A private pipe and unbound keys keep this run independent of the
        // installed app, even on machines with global shortcuts in use.
        foreach (var property in typeof(Settings).GetProperties())
            if (property.Name.StartsWith("Hotkey", StringComparison.Ordinal) && property.PropertyType == typeof(string))
                property.SetValue(settings.Current, "");
        settings.Current.ShowTrayIcon = false;
        var shellStartup = new Program();
        bool ready = false;
        shellStartup.Run(Stopwatch.GetTimestamp(), Task.FromResult(settings), $"WinShot.Tests.{Guid.NewGuid():N}", shell =>
        {
            Assert.Same(settings, shell.Settings);
            Assert.False(shell.Tray.Visible);
            Assert.Same(TrayIconFactory.Create(), shell.Tray.Icon);
            Assert.Empty(shell.FailedHotkeys);
            ready = true;
        });
        Assert.True(ready);
        output.WriteLine($"Shell startup {shellStartup.ReadyMs} ms, including fixture {startup.ElapsedMilliseconds} ms");

        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        try
        {
            var history = new HistoryService(settings);
            var dispatcher = app.Dispatcher;
            using var process = Process.GetCurrentProcess();
            var before = Sample();
            var slices = new List<double>();
            long last = Stopwatch.GetTimestamp();
            void CheckSlice()
            {
                long now = Stopwatch.GetTimestamp();
                slices.Add(Stopwatch.GetElapsedTime(last, now).TotalMilliseconds);
                last = now;
            }
            dispatcher.Hooks.OperationCompleted += (_, args) =>
            {
                if (args.Operation.Priority == DispatcherPriority.ContextIdle) CheckSlice();
            };
            var clock = Stopwatch.StartNew();
            bool inputRan = false;
            dispatcher.BeginInvoke(DispatcherPriority.Input, () => inputRan = true);
            EditorWindow.Prewarm(settings, history);
            EditorWindow.Prewarm(settings, history);
            double returned = clock.Elapsed.TotalMilliseconds;
            Assert.False(inputRan); // No re-entrant message pump.
            Assert.Empty(app.Windows);
            dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            Assert.True(inputRan);
            var shell = Assert.IsType<EditorWindow>(Assert.Single(app.Windows.Cast<Window>()));
            Assert.Empty(shell.BaseTiles.Children);
            Assert.Equal(IntPtr.Zero, new WindowInteropHelper(shell).Handle);
            output.WriteLine($"Prewarm returned in {returned:F2} ms, ready in {clock.Elapsed.TotalMilliseconds:F2} ms");
            Assert.True(slices.Count >= 3);
            output.WriteLine($"Idle intervals (ms) {string.Join(", ", slices.Select(ms => ms.ToString("F2")))}");
            var warm = Sample();
            for (int i = 0; i < 5; i++)
            {
                EditorWindow.Prewarm(settings, history);
                dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                Assert.Same(shell, Assert.Single(app.Windows.Cast<Window>()));
            }
            MemoryCleanup.Reclaim(process.PrivateMemorySize64, process.WorkingSet64,
                MemoryCleanup.Compact, () => { });
            var idle = Sample();
            Assert.Same(shell, Assert.Single(app.Windows.Cast<Window>()));
            output.WriteLine($"Idle resources (private MiB, resident MiB, threads) before {before}, warm {warm}, idle {idle}");
            // Bound growth on repeated requests. Driver pools vary by GPU, and
            // the test host itself already owns a runtime and worker threads.
            Assert.InRange(shellStartup.ReadyMs, 0, 1000);
            Assert.InRange(returned, 0, 250);
            if (System.Windows.Media.RenderOptions.ProcessRenderMode == RenderMode.SoftwareOnly)
            {
                Assert.True(idle.Private <= before.Private + 100);
                Assert.True(idle.Threads <= before.Threads + 24);
            }
            Assert.True(idle.Private <= warm.Private + 16);
            Assert.True(idle.Threads <= warm.Threads + 4);

            (long Private, long Resident, int Threads) Sample()
            {
                process.Refresh();
                return (process.PrivateMemorySize64 >> 20, process.WorkingSet64 >> 20, process.Threads.Count);
            }
        }
        finally
        {
            app.Shutdown();
            if (!app.Dispatcher.HasShutdownStarted) app.Dispatcher.InvokeShutdown();
        }
    }
}
