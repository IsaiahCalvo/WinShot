using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Pin;
using WinShot.Recording;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;
using WF = System.Windows.Forms;
using W = System.Windows;

namespace WinShot.Tests;

public sealed class StabilityAndLeakTests(ITestOutputHelper output)
{
    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetGuiResources(IntPtr process, int flags);

    private static (int Gdi, int User) Counts()
    {
        using var process = Process.GetCurrentProcess();
        return (GetGuiResources(process.Handle, 0), GetGuiResources(process.Handle, 1));
    }

    private static void Sta(Action test)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try { test(); }
            catch (Exception ex) { failure = ex; }
            finally { Dispatcher.CurrentDispatcher.InvokeShutdown(); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(120)), "STA timed out");
        if (failure != null) ExceptionDispatchInfo.Capture(failure).Throw();
    }

    private static void PumpUntil(Func<bool> done)
    {
        var clock = Stopwatch.StartNew();
        do
        {
            WF.Application.DoEvents();
            if (done()) return;
            Thread.Sleep(5);
        } while (clock.Elapsed < TimeSpan.FromSeconds(8));
        Assert.Fail("Window did not settle");
    }

    private static T Field<T>(object owner, string name) =>
        (T)owner.GetType().GetField(name, BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(owner)!;

    private void Measure(string name, int iterations, Action cycle, int allowance = 0)
    {
        cycle();
        cycle();
        // Let delayed WinForms accessibility and WPF layout work finish before
        // sampling process-wide counts, including after the final window.
        static void Settle()
        {
            var clock = Stopwatch.StartNew();
            PumpUntil(() => clock.ElapsedMilliseconds >= 350);
        }
        static void Drain()
        {
            Settle();
            GC.Collect();
            GC.WaitForPendingFinalizers();
            GC.Collect();
            Settle();
        }
        Drain();
        var before = Counts();
        for (int i = 0; i < iterations; ++i) cycle();
        var immediate = Counts();
        Drain();
        var after = Counts();
        output.WriteLine($"{name} x{iterations} GDI/USER {before} -> {immediate} -> {after}, delta ({after.Gdi - before.Gdi}, {after.User - before.User})");
        Assert.True(before.Gdi > 0 && before.User > 0);
        Assert.True(after.Gdi <= before.Gdi + allowance && after.User <= before.User + allowance,
            $"{name} GDI/USER increased from {before} to {after} (allowance {allowance})");
    }

    [Fact]
    public void PinCycles() => Sta(() => Measure("Pin", 15, () =>
    {
        var source = new SD.Bitmap(240, 150);
        using var pin = new FastPinWindow(source);
        // Force toolbar rasterization in warm-up as well as every measured cycle,
        // even on a hidden desktop whose pointer never enters the pin.
        typeof(FastPinWindow).GetField("_chromeAlpha", BindingFlags.NonPublic | BindingFlags.Instance)!
            .SetValue(pin, 1d);
        pin.Show();
        pin.Refresh();
        WF.Application.DoEvents();
        pin.Close();
        PumpUntil(() => pin.IsDisposed);
        Assert.Throws<ArgumentException>(() => source.Width);
        Assert.False(Field<WF.Timer>(pin, "_lockedHoverTimer").Enabled);
        Assert.False(Field<WF.Timer>(pin, "_readoutTimer").Enabled);
        Assert.False(Field<WF.Timer>(pin, "_tooltipTimer").Enabled);
        Assert.False(FastPinWindow.AnyOpen);
        Assert.Equal(0, FrameClock.ForCurrentThread().Count);
    }, 2));

    [Fact]
    public void ToastCycles() => Sta(() => Measure("Toast", 15, () =>
    {
        using var toast = new ToastWindow("Test", "Body", null, null, ToastSeverity.Success,
            extras: new ToastExtras { ToggleText = "Toggle", Toggle = () => Task.FromResult("Updated") });
        toast.Show();
        WF.Application.DoEvents();
        toast.Close();
        PumpUntil(() => toast.IsDisposed);
        Assert.False(Field<WF.Timer>(toast, "_dismiss").Enabled);
        Assert.Equal(0, FrameClock.ForCurrentThread().Count);
        Assert.Equal(IntPtr.Zero, Field<IntPtr>(toast, "_keyHook"));
        Assert.Equal(IntPtr.Zero, ToastWindow.LiveHandle);
    }));

    [Fact]
    public void SvgCachedHits() => Sta(() =>
    {
        using var host = new WF.Form();
        host.Show();
        const string asset = "quick-access-lock.svg";
        var icon = SvgIcons.Get(asset, 24, SD.Color.Black);
        Assert.NotNull(icon);
        // Force eviction with distinct real rasterizations. A borrower of an
        // evicted icon must still be able to paint it.
        for (int i = 0; i < 270; i++)
            Assert.NotNull(SvgIcons.Get(asset, 16, SD.Color.FromArgb(255, i % 256, i / 256, 1)));
        Assert.Equal(24, icon.Width);
        Assert.NotSame(icon, SvgIcons.Get(asset, 24, SD.Color.Black));
        icon = SvgIcons.Get(asset, 24, SD.Color.Black);
        Measure("SVG", 1, () =>
        {
            var clock = Stopwatch.StartNew();
            for (int i = 0; i < 10000; ++i)
                Assert.Same(icon, SvgIcons.Get(asset, 24, SD.Color.Black));
            output.WriteLine($"10000 cached SVG hits in {clock.Elapsed.TotalMilliseconds:F2} ms");
            Assert.True(clock.Elapsed < TimeSpan.FromSeconds(1));
        });
    });

    [Fact]
    public Task CommandBurstAndRestart() =>
        IsolatedWpfTest.RunAsync<StabilityAndLeakTests>(CheckCommandBurstAndRestartAsync);

    private async Task CheckCommandBurstAndRestartAsync()
    {
        string name = "WinShot.Test." + Guid.NewGuid().ToString("N");
        using var server = new CommandServer(name);
        for (int i = 0; i < 20; ++i)
        {
            server.Start();
            server.Dispose();
            await server.Completion.WaitAsync(TimeSpan.FromSeconds(3));
        }
        var before = Counts();
        const int expectedCommands = 9;
        var received = new System.Collections.Concurrent.ConcurrentQueue<string>();
        var burstDelivered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int delivered = 0;
        server.CommandReceived += command =>
        {
            received.Enqueue(command);
            if (Interlocked.Increment(ref delivered) == expectedCommands)
                burstDelivered.TrySetResult();
        };
        server.Start();
        using var idle = new NamedPipeClientStream(".", name, PipeDirection.Out, PipeOptions.Asynchronous);
        await idle.ConnectAsync(3000);
        async Task Send(string message)
        {
            using var client = new NamedPipeClientStream(".", name, PipeDirection.Out, PipeOptions.Asynchronous);
            await client.ConnectAsync(5000);
            if (message.Length == 0)
                return;
            await client.WriteAsync(System.Text.Encoding.UTF8.GetBytes(message));
            if (message is "history\n" or "settings\n")
                client.WaitForPipeDrain();
        }
        // ConnectAsync blocks a thread pool thread on Windows. Keep the fan-out
        // bounded so the in-process listener can still schedule its own continuation.
        for (int burst = 0; burst < 8; burst++)
            await Task.WhenAll(Send(""), Send("bad\0data\n"), Send("history\n"));
        await Send("record"); // disconnect before the line terminator
        await Send("settings\n");
        await burstDelivered.Task.WaitAsync(TimeSpan.FromSeconds(3));
        server.Dispose();
        await server.Completion.WaitAsync(TimeSpan.FromSeconds(3));
        Assert.Equal(8, received.Count(s => s == "history"));
        Assert.Single(received, s => s == "settings");
        Assert.Equal(expectedCommands, received.Count);
        var after = Counts();
        output.WriteLine($"Command burst GDI/USER {before} -> {after}, delta ({after.Gdi - before.Gdi}, {after.User - before.User})");
    }

    [Fact]
    public async Task EditorCycles()
    {
        // WPF allows only one Application in a test host. ThemedWindowTests owns the
        // suite's instance. Inherit the hidden desktop but isolate this dispatcher.
        const string marker = "WINSHOT_EDITOR_LEAK_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true,
                CreateNoWindow = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    "--Tests:WinShot.Tests.StabilityAndLeakTests.EditorCycles", "--Logger:console;verbosity=detailed" }
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(150)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            output.WriteLine(report);
            Assert.True(child.ExitCode == 0 && report.Contains("Editor x5 GDI/USER"), report);
            return;
        }
        Sta(() =>
        {
            var app = new W.Application { ShutdownMode = W.ShutdownMode.OnExplicitShutdown };
            ThemeResources.EnsureLoaded();
            var settings = new SettingsService();
            var history = new HistoryService(settings);
            Measure("Editor", 5, () =>
            {
                var source = new SD.Bitmap(320, 200);
                var editor = new EditorWindow(source, settings, history) { ShowInTaskbar = false };
                typeof(EditorWindow).GetField("_prewarm", BindingFlags.NonPublic | BindingFlags.Instance)!
                    .SetValue(editor, true); // suppress settings writes
                editor.Show();
                PumpUntil(() => editor.InitialCaptureReady.IsCompleted);
                var undo = Field<List<EditorAction>>(editor, "_undoStack");
                var redo = Field<Stack<EditorAction>>(editor, "_redoStack");
                var backup = new SD.Bitmap(10, 10);
                undo.Add(new EditorAction(() => { }, () => { }, backup.Dispose));
                redo.Push(new EditorAction(() => { }, () => { }));
                editor.Close();
                WF.Application.DoEvents();
                Assert.Empty(undo);
                Assert.Empty(redo);
                Assert.Empty(Field<List<SD.Bitmap>>(editor, "_owned"));
                Assert.Throws<ArgumentException>(() => source.Width);
                Assert.Throws<ArgumentException>(() => backup.Width);
                Assert.Empty(editor.BaseTiles.Children);
            }, 3);
            app.Shutdown();
        });
    }

    [Fact]
    public async Task ScrollFailureReleasesFrameAndRejectedPreview()
    {
        using var frame = new SD.Bitmap(256, 200);
        SD.Bitmap? preview = null;
        using var result = await ScrollingCaptureService.RunAsync(new SD.Rectangle(0, 0, 256, 200),
            ScrollDirection.Vertical, () => false, _ => throw new IOException("Status closed"),
            _ => { }, CancellationToken.None,
            preview: image => { preview = image; throw new IOException("Preview closed"); },
            frameSource: _ => frame);
        using (preview)
        {
            Assert.Null(result);
            Assert.NotNull(preview);
            Assert.Throws<ArgumentException>(() => frame.Width);
            Assert.Throws<ArgumentException>(() => preview.Width);
        }
    }

    [Fact]
    public void RecordingShutdownSurvivesFailingTraySubscriber() => Sta(() =>
    {
        var settings = new SettingsService();
        var controller = new RecordingController(settings, new HistoryService(settings));
        typeof(RecordingController).GetMethod("StartElapsedTimer", BindingFlags.Instance | BindingFlags.NonPublic)!
            .Invoke(controller, [true]);
        var timer = Field<DispatcherTimer>(controller, "_trayTimer");
        Assert.True(timer.IsEnabled);
        controller.RecordingElapsedChanged += _ => throw new InvalidOperationException("Tray gone");
        controller.Shutdown();
        Assert.False(timer.IsEnabled);
        Assert.False(controller.BlocksStartupRecovery);
    });
}
