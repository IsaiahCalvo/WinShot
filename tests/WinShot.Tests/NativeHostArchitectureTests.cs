using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using WinShot.Core;
using Xunit;
using Xunit.Abstractions;

namespace WinShot.Tests;

[Collection(nameof(ReleasePublishCollection))]
public sealed class NativeHostArchitectureTests(ITestOutputHelper output) : IDisposable
{
    private readonly string id = $"WinShot.Tests.{Guid.NewGuid():N}";
    private readonly string root = TestPaths.RepoRoot();
    private readonly List<Process> owned = [];
    private string Folder => Path.Combine(AppContext.BaseDirectory, id);
    private string SettingsPath => Path.Combine(Folder, "settings.json");
    private string Native => Path.Combine(Folder, "WinShot.Host.exe");
    private string Managed => Environment.GetEnvironmentVariable("WINSHOT_TEST_MSIX") is not null
        ? Path.Combine(Folder, "WinShot.exe")
        : Path.Combine(root, "src", "WinShot", "bin", "x64", "Release",
            "net8.0-windows", "win-x64", "WinShot.exe");

    private void Report(string line)
    {
        output.WriteLine(line);
        if (Environment.GetEnvironmentVariable("WINSHOT_BENCHMARK_LOG") is string log)
            File.AppendAllText(log, line + Environment.NewLine);
    }

    private void Build()
    {
        Directory.CreateDirectory(Folder);
        if (Environment.GetEnvironmentVariable("WINSHOT_TEST_MSIX") is { } path)
        {
            ZipFile.ExtractToDirectory(path, Folder);
        }
        else if (Environment.GetEnvironmentVariable("WINSHOT_TEST_NATIVE_HOST") is { } built)
            File.Copy(built, Native);
        else BuildNativeHost();
        var host = FileVersionInfo.GetVersionInfo(Native);
        Assert.Equal("Kal Voe", host.CompanyName);
        Assert.Equal("Copyright \u00a9 2026 Kal Voe", host.LegalCopyright);
        Assert.True(File.Exists(Managed), Managed);
    }

    private void BuildNativeHost()
    {
        var start = new ProcessStartInfo("powershell.exe")
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardError = true, RedirectStandardOutput = true,
            ArgumentList = { "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                Path.Combine(root, "tools", "build-host.ps1"), "-OutputDir", Folder },
        };
        using var build = Process.Start(start)!;
        var stdout = build.StandardOutput.ReadToEndAsync();
        var stderr = build.StandardError.ReadToEndAsync();
        if (!build.WaitForExit(120000)) build.Kill(true);
        Assert.True(build.ExitCode == 0, stdout.GetAwaiter().GetResult() + stderr.GetAwaiter().GetResult());
    }

    private void Configure(string gesture, Action<Settings>? customize = null)
    {
        var config = new Settings { HasCompletedFirstRun = true, SaveFolder = Folder };
        foreach (var property in typeof(Settings).GetProperties())
            if (property.Name.StartsWith("Hotkey") && property.PropertyType == typeof(string))
                property.SetValue(config, "");
        config.HotkeyHistory = gesture;
        config.ShortcutBindings["unlock-pins"] = "Ctrl+Shift+Alt+F23";
        customize?.Invoke(config);
        string json = JsonSerializer.Serialize(config, SettingsJsonContext.Default.Settings);
        File.WriteAllText(SettingsPath + ".tmp", json);
        File.Move(SettingsPath + ".tmp", SettingsPath, true);
    }

    private ProcessStartInfo StartInfo(string exe, params string[] args)
    {
        var start = new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Folder };
        foreach (var arg in args) start.ArgumentList.Add(arg);
        start.Environment["WINSHOT_SETTINGS_PATH"] = SettingsPath;
        start.Environment["WINSHOT_HOST_INSTANCE"] = @"Local\" + id;
        if (Environment.GetEnvironmentVariable("WINSHOT_TEST_MSIX") is null)
            start.Environment["WINSHOT_WORKER_EXE"] = Managed;
        if (exe == Managed)
            start.Environment["WINSHOT_HOST_FALLBACK"] = "1"; // Measure the managed tray directly.
        start.Environment["WINSHOT_PIPE_NAME"] = id;
        start.Environment["WINSHOT_READY_EVENT"] = id + ".Ready";
        start.Environment["WINSHOT_HANDLED_EVENT"] = id + ".Handled";
        start.Environment["WINSHOT_TRAY_REMOVED_EVENT"] = id + ".Removed";
        start.Environment["WINSHOT_WORKER_IDLE_MS"] = "1500";
        start.Environment["WINSHOT_TEST_MODE"] = "1";
        start.Environment.Remove("WINSHOT_NO_TRAY");
        return start;
    }

    private Process Launch(ProcessStartInfo info)
    {
        var process = Process.Start(info)!;
        owned.Add(process);
        return process;
    }

    private static void CleanExit(Process process)
    {
        Assert.True(process.WaitForExit(15000), $"Process {process.Id} did not exit");
        Assert.Equal(0, process.ExitCode);
    }

    private void Sample(Process p, string label)
    {
        p.Refresh();
        Report($"{label} private {p.PrivateMemorySize64} bytes ({p.PrivateMemorySize64 / 1048576d:F3} MiB), working set {p.WorkingSet64 / 1048576d:F3} MiB, threads {p.Threads.Count}, handles {p.HandleCount}");
    }

    private Process Measure(string exe, EventWaitHandle ready, EventWaitHandle removed)
    {
        var times = new List<double>();
        var processStartTimes = new List<double>();
        var remainingTimes = new List<double>();
        Process process = null!;
        for (int i = 0; i < 5; ++i)
        {
            var start = StartInfo(exe);
            var sw = Stopwatch.StartNew();
            process = Launch(start);
            double started = sw.Elapsed.TotalMilliseconds;
            Assert.True(ready.WaitOne(15000), $"No readiness signal from {exe}");
            double elapsed = sw.Elapsed.TotalMilliseconds;
            times.Add(elapsed);
            processStartTimes.Add(started);
            remainingTimes.Add(elapsed - started);
            if (exe == Native)
            {
                nint hwnd = HostWindow(process);
                var phases = new[] { "Pipe", "Window", "Settings" }
                    .Select(phase => $"{phase} {(long)GetProp(hwnd, "WinShot.Start." + phase) / 1000d:F3}");
                Report($"Host entry to ready phases (ms) {string.Join(", ", phases)}");
            }
            if (i == 4) break;
            if (exe == Native) StopHost(process, removed);
            else
            {
                Assert.True(CommandServer.TrySendToRunningInstance("exit", id));
                CleanExit(process);
            }
        }
        Report($"{Path.GetFileName(exe)} {new FileInfo(exe).Length / 1024d:F2} KiB, ready ms {string.Join(", ", times.Select(t => t.ToString("F2")))}, median {times.Order().ElementAt(2):F2}");
        Report($"Process.Start median {processStartTimes.Order().ElementAt(2):F2} ms, remaining to ready median {remainingTimes.Order().ElementAt(2):F2} ms");
        Thread.Sleep(6000); // Includes the normal three-second editor standby delay.
        Sample(process, Path.GetFileName(exe));
        return process;
    }

    private static nint HostWindow(Process host)
    {
        nint hwnd = 0;
        while ((hwnd = FindWindowEx(0, hwnd, "WinShot.Host", null)) != 0)
        {
            GetWindowThreadProcessId(hwnd, out int pid);
            if (pid == host.Id) return hwnd;
        }
        throw new InvalidOperationException("Missing hidden host window");
    }

    [Fact]
    public void CaptureParityNativeTrayOpensAllFourGroups()
    {
        Build();
        Configure("Ctrl+Alt+Shift+F22");
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        using var removed = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Removed");
        var host = Launch(StartInfo(Native));
        Assert.True(ready.WaitOne(15000));
        var hwnd = HostWindow(host);
        Assert.True(PostMessage(hwnd, 0x8001, 1, 0x205));
        nint popup = 0;
        Assert.True(SpinWait.SpinUntil(() =>
        {
            popup = 0;
            while ((popup = FindWindowEx(0, popup, "#32768", null)) != 0)
            {
                GetWindowThreadProcessId(popup, out int pid);
                if (pid == host.Id && GetWindowRect(popup, out var area) && area.Bottom - area.Top > 100)
                    return true;
            }
            return false;
        }, 5000));
        try
        {
            var menu = SendMessageW(popup, 0x01E1, 0, 0); // MN_GETHMENU
            uint[] actions = [1,2,3,4,5,6,7,0,8,9,10,11,12,0,13,14,15,0,16,17];
            Assert.Equal(actions.Length, GetMenuItemCount(menu));
            for (int i = 0; i < actions.Length; ++i)
                Assert.Equal(actions[i], GetMenuItemID(menu, i));
            if (Environment.GetEnvironmentVariable("WINSHOT_PARITY_DIR") is { } folder)
            {
                Assert.True(GetWindowRect(popup, out var bounds));
                using var image = new System.Drawing.Bitmap(bounds.Right - bounds.Left, bounds.Bottom - bounds.Top);
                using var g = System.Drawing.Graphics.FromImage(image);
                nint dc = g.GetHdc();
                try { Assert.True(PrintWindow(popup, dc, 0)); }
                finally { g.ReleaseHdc(dc); }
                image.Save(Path.Combine(folder, "host.png"), System.Drawing.Imaging.ImageFormat.Png);
            }
        }
        finally { PostMessage(hwnd, 0x1f, 0, 0); }
        StopHost(host, removed);
    }

    [DllImport("user32.dll")] private static extern bool PrintWindow(nint hwnd, nint dc, uint flags);
    [DllImport("user32.dll")] private static extern nint SendMessageW(nint hwnd, uint message, nint w, nint l);
    [DllImport("user32.dll")] private static extern int GetMenuItemCount(nint menu);
    [DllImport("user32.dll")] private static extern uint GetMenuItemID(nint menu, int position);

    internal static void CheckTrayCallbacks(Process host)
    {
        const uint tray = 0x8001;
        var hwnd = HostWindow(host);
        Assert.True(PostMessage(hwnd, tray, 1, 0x205)); // WM_RBUTTONUP
        bool MenuOpen()
        {
            nint popup = 0;
            while ((popup = FindWindowEx(0, popup, "#32768", null)) != 0)
            {
                GetWindowThreadProcessId(popup, out int pid);
                if (pid == host.Id) return true;
            }
            return false;
        }
        Assert.True(SpinWait.SpinUntil(MenuOpen, 5000), "Native menu did not open");
        Assert.True(PostMessage(hwnd, 0x1f, 0, 0)); // WM_CANCELMODE
        Assert.True(SpinWait.SpinUntil(() => !MenuOpen(), 5000), "Native menu did not close");
        Assert.True(PostMessage(hwnd, tray, 1, 0x203)); // WM_LBUTTONDBLCLK
    }

    private void StopHost(Process host, EventWaitHandle removed, bool cli = false)
    {
        nint hwnd = HostWindow(host);
        bool added = GetProp(hwnd, "WinShot.TrayAdded") != 0;
        if (cli) CleanExit(Launch(StartInfo(Native, "--quit")));
        else Assert.True(PostMessage(hwnd, 0x10, 0, 0));
        CleanExit(host);
        if (added) Assert.True(removed.WaitOne(1000), "Shell did not confirm NIM_DELETE");
        Report(added ? "Shell confirmed tray add/delete" : "No tray service on hidden desktop");
    }

    private static bool Free(uint vk)
    {
        if (!RegisterHotKey(0, 319, 7 | 0x4000, vk)) return false;
        Assert.True(UnregisterHotKey(0, 319));
        return true;
    }

    private void CheckAllBindings()
    {
        var settings = new Settings { HasCompletedFirstRun = true, SaveFolder = Folder };
        var keys = new List<uint>();
        string Next()
        {
            uint key = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".Select(c => (uint)c)
                .First(vk => !keys.Contains(vk) && Free(vk));
            keys.Add(key);
            return $"Alt+Control+Shift+{(char)key}";
        }
        foreach (var p in typeof(Settings).GetProperties())
            if (p.Name.StartsWith("Hotkey") && p.PropertyType == typeof(string))
                p.SetValue(settings, Next());
        foreach (var binding in StartupBindings.BindableCommands())
            settings.ShortcutBindings[binding.Id] = Next();
        File.WriteAllText(SettingsPath, JsonSerializer.Serialize(settings, SettingsJsonContext.Default.Settings));
        Assert.True(SpinWait.SpinUntil(() => keys.All(vk => !Free(vk)), 5000));
        Report($"{keys.Count} configured shortcuts registered");
        Configure("Control+Shift+Alt+F24");
        Assert.True(SpinWait.SpinUntil(() => keys.All(Free) && !Free(0x87), 5000));
    }

    private Process Worker()
    {
        using var client = new NamedPipeClientStream(".", id, PipeDirection.Out, PipeOptions.CurrentUserOnly);
        client.Connect(10000);
        Assert.True(GetNamedPipeServerProcessId(client.SafePipeHandle, out int pid));
        var process = Process.GetProcessById(pid);
        // Keep the process handle alive to read its exit code even after the
        // native parent closes its handle on the next command.
        _ = process.SafeHandle;
        Assert.Equal(Managed, process.MainModule!.FileName, ignoreCase: true);
        owned.Add(process);
        return process;
    }

    [Fact]
    public async Task StalledAcknowledgementRetriesSameRequestAndCannotBlockQuit()
    {
        Build();
        Configure("");
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        NamedPipeServerStream Listener() => new(id, PipeDirection.InOut, 4, PipeTransmissionMode.Byte,
            PipeOptions.CurrentUserOnly | PipeOptions.Asynchronous);
        using var hung = Listener();
        using var recovery = Listener();
        using var timeout = new CancellationTokenSource(5000);
        var host = Launch(StartInfo(Native));
        Assert.True(ready.WaitOne(3000));
        nint window = HostWindow(host);
        Assert.True(PostMessage(window, 0x312, 1, 0));
        await hung.WaitForConnectionAsync(timeout.Token);
        using var reader = new StreamReader(hung);
        var request = await reader.ReadLineAsync(timeout.Token);
        Assert.StartsWith("\u0001{", request);
        var watch = Stopwatch.StartNew();
        await recovery.WaitForConnectionAsync(timeout.Token);
        using var second = new StreamReader(recovery);
        Assert.Equal(request, await second.ReadLineAsync(timeout.Token));
        Assert.InRange(watch.ElapsedMilliseconds, 0, 1800);
        Report($"Stalled worker retry {watch.Elapsed.TotalMilliseconds:F2} ms");
        watch.Restart();
        Assert.True(PostMessage(window, 0x10, 0, 0));
        await host.WaitForExitAsync(timeout.Token);
        Assert.Equal(0, host.ExitCode);
        Assert.InRange(watch.ElapsedMilliseconds, 0, 1000);
        Report($"Quit with two stalled connections {watch.Elapsed.TotalMilliseconds:F2} ms");
    }

    [Fact]
    public void ReloadReclaimsBlockedShortcutWithoutChangingOtherBindings()
    {
        Build();
        Configure("Ctrl+Shift+Alt+F22");
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        using var removed = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Removed");
        Assert.True(RegisterHotKey(0, 318, 7, 0x85));
        Process host;
        try
        {
            host = Launch(StartInfo(Native));
            Assert.True(ready.WaitOne(3000));
            Assert.False(Free(0x86));
        }
        finally { Assert.True(UnregisterHotKey(0, 318)); }
        var watch = Stopwatch.StartNew();
        Configure("Ctrl+Shift+Alt+F22");
        Assert.True(SpinWait.SpinUntil(() => !Free(0x85), 2500));
        Assert.False(Free(0x86));
        Report($"Shortcut reclaimed {watch.Elapsed.TotalMilliseconds:F2} ms");
        StopHost(host, removed);
    }

    [Fact]
    public void ColdHostHandsFrameToWorkerBeforeBootAndSavesExactPixels()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        Build();
        Configure("", s =>
        {
            s.FreezeScreen = true;
            s.SettingsSchemaVersion = PostCaptureMigration.MatrixSchemaVersion;
            s.HotkeyCaptureFullscreen = "Ctrl+Shift+Alt+F22";
            s.ScreenshotSave = true;
            s.ScreenshotCopy = s.ScreenshotShowOverlay = s.HistoryEnabled = s.PlaySounds = false;
            s.HideDesktopIconsDuringCapture = s.DownscaleHiDpi = false;
        });
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        using var removed = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Removed");
        var info = StartInfo(Native);
        info.Environment["WINSHOT_TEST_FREEZE"] = "1";
        var host = Launch(info);
        Assert.True(ready.WaitOne(3000));
        var window = HostWindow(host);
        long start = Stopwatch.GetTimestamp();
        Assert.True(PostMessage(window, 0x312, 1, 0));
        Assert.True(SpinWait.SpinUntil(() => GetProp(window, "WinShot.Frozen") != 0, 2000));
        Report($"Hotkey to synthetic host frame {Stopwatch.GetElapsedTime(start, GetProp(window, "WinShot.Frozen")).TotalMilliseconds:F3} ms");
        Assert.True(SpinWait.SpinUntil(() =>
        {
            try
            {
                string? path = Directory.GetFiles(Folder, "*.png").SingleOrDefault();
                if (path == null) return false;
                using var image = new System.Drawing.Bitmap(path);
                return image.GetPixel(0,0).ToArgb() == unchecked((int)0xff204060) &&
                    image.GetPixel(image.Width-1,image.Height-1).ToArgb() == unchecked((int)0xff204060);
            }
            catch (Exception ex) when (ex is IOException or ArgumentException or OutOfMemoryException) { return false; }
        }, 10000));
        var worker = Worker();
        StopHost(host, removed);
        CleanExit(worker);
    }

    [Fact]
    public async Task DuplicateRequestAcknowledgesTwiceButRunsOnce()
    {
        Build();
        Configure("");
        using var handled = new Semaphore(0, int.MaxValue, id + ".Handled");
        var worker = Launch(StartInfo(Managed, "--worker"));
        using var timeout = new CancellationTokenSource(6000);
        var line = System.Text.Encoding.UTF8.GetBytes($"\u0001{Guid.NewGuid():B}||hotkey:pins-unlock\n");
        for (int i = 0; i < 2; i++)
        {
            using var pipe = new NamedPipeClientStream(".", id, PipeDirection.InOut,
                PipeOptions.CurrentUserOnly | PipeOptions.Asynchronous);
            await pipe.ConnectAsync(timeout.Token);
            await pipe.WriteAsync(line, timeout.Token);
            byte[] ack = new byte[1];
            await pipe.ReadExactlyAsync(ack, timeout.Token);
            Assert.Equal(1, ack[0]);
        }
        Assert.True(handled.WaitOne(3000));
        CleanExit(worker);
        Assert.False(handled.WaitOne(0));
    }

    [Fact]
    public void FiftyReplacementsAndCancellationsParkEverySelector()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        Build();
        Configure("", s => s.FreezeScreen = false);
        var info = StartInfo(Managed, "--worker", "--action", "capture-area");
        info.Environment["WINSHOT_WORKER_IDLE_MS"] = "15000";
        var worker = Launch(info);
        for (int i = 0; i < 50; i++)
        {
            var first = WaitForWindow(worker, IsSelector);
            Assert.True(CommandServer.TrySendToRunningInstance("hotkey:all-in-one", id));
            var replacement = WaitForWindow(worker, hwnd => hwnd != first && IsSelector(hwnd) && !IsSelector(first));
            Assert.True(PostMessage(replacement, 0x100, 0x1b, 0));
            Assert.True(SpinWait.SpinUntil(() => !IsSelector(replacement) &&
                GetLayeredWindowAttributes(replacement, out _, out byte alpha, out _) && alpha == 0, 3000));
            if (i < 49) Assert.True(CommandServer.TrySendToRunningInstance("hotkey:capture-area", id));
        }
        Assert.True(CommandServer.TrySendToRunningInstance("--quit", id));
        CleanExit(worker);
    }

    [Fact]
    public void IsolatedStartupHotkeyReloadWorkerReuseAndExit()
    {
        Build();
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        using var handled = new Semaphore(0, int.MaxValue, id + ".Handled");
        using var removed = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Removed");
        const uint f22 = 0x85, f23 = 0x86, f24 = 0x87;
        Assert.True(Free(f22) && Free(f23) && Free(f24));
        Configure("Ctrl+Shift+Alt+F22");
        var baseline = Measure(Managed, ready, removed);
        Assert.True(CommandServer.TrySendToRunningInstance("exit", id));
        CleanExit(baseline);
        var host = Measure(Native, ready, removed);
        Assert.False(Free(f22));
        Assert.False(Free(f23));
        Assert.True(Free(f24));
        File.WriteAllText(SettingsPath, "{\"HotkeyHistory\":\"Ctrl+Alt+Shift+F24\", \"other\":[01]}");
        Thread.Sleep(400);
        Assert.False(Free(f22));
        Assert.True(Free(f24));
        Configure("Control+Shift+Alt+F24");
        Assert.True(SpinWait.SpinUntil(() => Free(f22) && !Free(f24), 5000));
        CheckAllBindings();

        // Probe real OS registrations above. Inject only the resulting WM_HOTKEY
        // on our hidden window, never a keystroke into the interactive session.
        var window = HostWindow(host);
        void Unlock() => Assert.True(PostMessage(window, 0x312, 2, (nint)((f23 << 16) | 7)));
        Unlock();
        var worker = Worker();
        Assert.True(handled.WaitOne(10000), "Worker did not execute the startup hotkey");
        Sample(worker, "Managed worker after first action");
        var latency = new List<double>();
        for (int i = 0; i < 11; i++)
        {
            var sw = Stopwatch.StartNew();
            Unlock();
            Assert.True(handled.WaitOne(3000));
            latency.Add(sw.Elapsed.TotalMilliseconds);
        }
        Report($"Warm WM_HOTKEY to completed worker action median {latency.Order().ElementAt(5):F3} ms");
        Assert.Equal(worker.Id, Worker().Id);
        CleanExit(worker);
        Thread.Sleep(1300); // Sample after the one-shot host working-set trim.
        Sample(host, "After worker exit");
        Assert.True(host.PrivateMemorySize64 <= 6 * 1048576);
        var cpu = host.TotalProcessorTime;
        Thread.Sleep(2000);
        host.Refresh();
        Report($"Host CPU over 2 seconds idle: {(host.TotalProcessorTime - cpu).TotalMilliseconds:F3} ms");

        string file = Path.Combine(Folder, "image #1 ü.png");
        using (var bitmap = new System.Drawing.Bitmap(32, 32)) bitmap.Save(file, System.Drawing.Imaging.ImageFormat.Png);
        CleanExit(Launch(StartInfo(Native, "--open", file)));
        var editor = Worker();
        Assert.True(SpinWait.SpinUntil(() => { editor.Refresh(); return editor.MainWindowHandle != 0; }, 10000));
        Thread.Sleep(2500);
        Assert.False(editor.HasExited);
        Configure("Ctrl+Shift+Alt+F22");
        Assert.True(SpinWait.SpinUntil(() => !Free(f22) && Free(f24), 5000));
        Assert.True(editor.CloseMainWindow());
        CleanExit(editor);
        Assert.Equal("Ctrl+Shift+Alt+F22", JsonSerializer.Deserialize(File.ReadAllText(SettingsPath),
            SettingsJsonContext.Default.Settings)!.HotkeyHistory);

        CleanExit(Launch(StartInfo(Native, Path.GetFileName(file))));
        var rawEditor = Worker();
        Assert.True(SpinWait.SpinUntil(() => { rawEditor.Refresh(); return rawEditor.MainWindowHandle != 0; }, 10000));
        Assert.True(rawEditor.CloseMainWindow());
        CleanExit(rawEditor);

        CleanExit(Launch(StartInfo(Native, "winshot://history")));
        var history = Worker();
        Assert.True(SpinWait.SpinUntil(() => { history.Refresh(); return history.MainWindowHandle != 0; }, 10000));
        StopHost(host, removed, cli: true);
        CleanExit(history);
        Assert.True(Free(f22) && Free(f23) && Free(f24));
        Assert.All(owned, p => Assert.True(p.HasExited));
    }

    [Fact]
    public void CaptureCancelParksSelectorsAndThenExits()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        string? baseline = Environment.GetEnvironmentVariable("WINSHOT_TEST_BASELINE_WORKER");
        bool defaultTimeout = Environment.GetEnvironmentVariable("WINSHOT_TEST_DEFAULT_WORKER_IDLE") == "1";
        Build();
        Configure("", s => s.FreezeScreen = false);
        string[] commands = defaultTimeout || baseline is not null ? ["capture-area"] :
            ["capture-area", "capture-window", "all-in-one", "record"];
        foreach (string command in commands)
        {
            var info = StartInfo(baseline ?? Managed, "--worker", "--action", command);
            if (defaultTimeout) info.Environment.Remove("WINSHOT_WORKER_IDLE_MS");
            var worker = Launch(info);
            var window = WaitForWindow(worker, hwnd => IsSelector(hwnd));
            Assert.False(worker.WaitForExit(2300), $"{command} exited while the selector was open");
            var timer = Stopwatch.StartNew();
            // Escape on the selected hidden-desktop HWND, without touching system input.
            Assert.True(PostMessage(window, 0x100, 0x1b, 0));
            Assert.True(SpinWait.SpinUntil(() => IsWindowVisible(window) && ExStyle(window, 0x20) &&
                GetLayeredWindowAttributes(window, out _, out byte alpha, out uint flags) && (flags & 2) != 0 && alpha == 0,
                5000), $"{command} did not park the selector after cancel");
            if (baseline is not null)
            {
                Assert.False(worker.WaitForExit(20000));
                Sample(worker, $"Baseline {command} still running after cancel");
                Assert.True(CommandServer.TrySendToRunningInstance("--quit", id));
            }
            else if (defaultTimeout)
            {
                Assert.True(worker.WaitForExit(25000));
                Assert.InRange(timer.Elapsed.TotalMilliseconds, 18000, 25000);
            }
            CleanExit(worker);
            Report($"{command} cancel to clean exit {timer.Elapsed.TotalMilliseconds:F2} ms");
        }
    }

    private static bool IsSelector(nint hwnd) => ExStyle(hwnd, 0x80000) && !ExStyle(hwnd, 0x20) &&
        GetWindowRect(hwnd, out var bounds) && bounds.Right - bounds.Left >= 600 && bounds.Bottom - bounds.Top >= 400;

    [Fact]
    public void ActiveQuickAccessAndPinHoldWorkerButStandbyCardDoesNot()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        Build();
        Configure("", s =>
        {
            s.PlaySounds = false;
            s.ScreenshotCopy = false;
            s.ScreenshotShowOverlay = true;
            s.HistoryEnabled = true;
        });
        string fixture = Path.Combine(Folder, "capture.png");
        using (var bitmap = new System.Drawing.Bitmap(96, 96))
            bitmap.Save(fixture, System.Drawing.Imaging.ImageFormat.Png);
        var info = StartInfo(Managed, "--worker", "--action", "capture-fullscreen");
        info.Environment["WINSHOT_TEST_CAPTURE_FILE"] = fixture;
        var cardWorker = Launch(info);
        var card = WaitForWindow(cardWorker, hwnd => ExStyle(hwnd, 0x80000) && !ExStyle(hwnd, 0x20));
        Assert.False(cardWorker.WaitForExit(2300), "Visible Quick Access card did not hold the worker");
        nint standby = WaitForWindow(cardWorker, hwnd => hwnd != card && ExStyle(hwnd, 0x80000) && !ExStyle(hwnd, 0x20));
        Assert.True(PostMessage(card, 0x10, 0, 0));
        Assert.True(SpinWait.SpinUntil(() => !IsWindowVisible(card), 5000));
        Assert.True(IsWindowVisible(standby), "Standby HWND must still be visible to Win32");
        CleanExit(cardWorker);
        Assert.False(IsWindow(standby));

        string history = Path.Combine(Folder, "History");
        Directory.CreateDirectory(history);
        File.Copy(fixture, Path.Combine(history, "test-pin.png"));
        var pin = Launch(StartInfo(Managed, "--worker", "--action", "hotkey:pin-last"));
        nint pinWindow = WaitForWindow(pin, hwnd => ExStyle(hwnd, 0x80000) && !ExStyle(hwnd, 0x20));
        Assert.False(pin.WaitForExit(2300), "Visible pin did not hold the worker");
        Assert.True(PostMessage(pinWindow, 0x10, 0, 0));
        CleanExit(pin);
    }

    [Fact]
    public void ActiveRecordingWithoutControlsHoldsWorker()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        Build();
        Configure("", s =>
        {
            s.RememberLastSelection = true;
            s.LastRecordingRegion = "100,100,240,160";
            s.ShowRecordingControls = false;
            s.ShowRecordingTimer = false;
            s.DimScreenWhileRecording = false;
        });
        var info = StartInfo(Managed, "--worker", "--action", "record");
        info.Environment["TEMP"] = Folder;
        info.Environment["TMP"] = Folder;
        var worker = Launch(info);
        nint selector = WaitForWindow(worker, IsSelector);
        // The HUD starts with no focus. Tab through the six settings cells to Record GIF.
        // Queue keys in order, as Windows does, then verify the recorder actually starts.
        void Key(nint key) => Assert.True(PostMessage(selector, 0x100, key, 0));
        for (int i = 0; i < 7; i++) Key(0x09);
        Key(0x0d);
        string log = Path.Combine(Folder, "Logs", "winshot.log");
        bool RecordingStarted()
        {
            try
            {
                using var stream = new FileStream(log, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                using var reader = new StreamReader(stream);
                return reader.ReadToEnd().Contains("Recording started (GIF)", StringComparison.Ordinal);
            }
            catch (IOException) { return false; } // The worker may still be creating the log.
        }
        Assert.True(SpinWait.SpinUntil(RecordingStarted, 8000), "The GIF recorder did not start");
        Assert.False(worker.WaitForExit(2300), "An active recording without controls did not hold the worker");
        Assert.True(CommandServer.TrySendToRunningInstance("--quit", id));
        CleanExit(worker);
    }

    [Fact]
    public void RetiringWorkerHandsOffHotkeyOnceAndRelaunchesAfterExit()
    {
        Build();
        Configure("Ctrl+Shift+Alt+F22");
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        using var handled = new Semaphore(0, int.MaxValue, id + ".Handled");
        using var retiring = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Retiring");
        using var rejected = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Retiring.Rejected");
        using var resume = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Retiring.Continue");
        using var removed = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Removed");
        var info = StartInfo(Native);
        info.Environment["WINSHOT_WORKER_RETIRING_EVENT"] = id + ".Retiring";
        var host = Launch(info);
        Assert.True(ready.WaitOne(15000));
        nint window = HostWindow(host);
        void Hotkey() => Assert.True(PostMessage(window, 0x312, 2, 0));
        Hotkey();
        var first = Worker();
        Assert.True(handled.WaitOne(10000));
        Assert.True(retiring.WaitOne(5000));

        Hotkey();
        Assert.True(rejected.WaitOne(3000), "Host did not reach the retiring worker");
        Assert.False(handled.WaitOne(0), "Retiring worker executed the new hotkey");
        resume.Set();
        CleanExit(first);
        Assert.True(handled.WaitOne(10000), "Host lost the hotkey during retirement");
        var second = Worker();
        Assert.NotEqual(first.Id, second.Id);
        Assert.False(handled.WaitOne(400), "Host delivered the same hotkey twice");
        resume.Set();
        CleanExit(second);

        Hotkey();
        Assert.True(handled.WaitOne(10000), "Host lost the first hotkey after exit");
        var third = Worker();
        Assert.NotEqual(second.Id, third.Id);
        Assert.False(handled.WaitOne(400), "Host delivered the same hotkey twice");
        resume.Set();
        CleanExit(third);
        StopHost(host, removed);
    }

    private static nint WaitForWindow(Process process, Func<nint, bool> match)
    {
        nint found = 0;
        Assert.True(SpinWait.SpinUntil(() =>
        {
            nint current = 0;
            while ((current = FindWindowEx(0, current, null, null)) != 0)
            {
                GetWindowThreadProcessId(current, out int pid);
                if (pid != process.Id || !IsWindowVisible(current) || !match(current)) continue;
                found = current;
                return true;
            }
            return false;
        }, 10000), $"No matching visible window for {process.Id}");
        return found;
    }

    private static bool ExStyle(nint hwnd, int flag) => (GetWindowLongPtr(hwnd, -20) & flag) != 0;

    public void Dispose()
    {
        foreach (var p in owned)
        {
            if (!p.HasExited) { p.Kill(true); p.WaitForExit(5000); }
            p.Dispose();
        }
        if (Directory.Exists(Folder)) Directory.Delete(Folder, true);
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern nint FindWindowEx(nint parent, nint after, string? cls, string? title);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint hwnd);
    [DllImport("user32.dll")] private static extern bool IsWindow(nint hwnd);
    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint hwnd, out Rect bounds);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(nint hwnd, int index);
    [DllImport("user32.dll")] private static extern bool GetLayeredWindowAttributes(nint hwnd, out uint key, out byte alpha, out uint flags);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint hwnd, out int pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint GetProp(nint hwnd, string key);
    [DllImport("user32.dll")] private static extern bool PostMessage(nint hwnd, uint msg, nint w, nint l);
    [DllImport("user32.dll")] private static extern bool RegisterHotKey(nint hwnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(nint hwnd, int id);
    [DllImport("kernel32.dll")] private static extern bool GetNamedPipeServerProcessId(SafePipeHandle handle, out int pid);
}
