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

    private void Configure(string gesture)
    {
        var config = new Settings { HasCompletedFirstRun = true, SaveFolder = Folder };
        foreach (var property in typeof(Settings).GetProperties())
            if (property.Name.StartsWith("Hotkey") && property.PropertyType == typeof(string))
                property.SetValue(config, "");
        config.HotkeyHistory = gesture;
        config.ShortcutBindings["unlock-pins"] = "Ctrl+Shift+Alt+F23";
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
        Process process = null!;
        for (int i = 0; i < 5; ++i)
        {
            var start = StartInfo(exe);
            var sw = Stopwatch.StartNew();
            process = Launch(start);
            Assert.True(ready.WaitOne(15000), $"No readiness signal from {exe}");
            times.Add(sw.Elapsed.TotalMilliseconds);
            if (i == 4) break;
            if (exe == Native) StopHost(process, removed);
            else
            {
                Assert.True(CommandServer.TrySendToRunningInstance("exit", id));
                CleanExit(process);
            }
        }
        Report($"{Path.GetFileName(exe)} {new FileInfo(exe).Length / 1024d:F2} KiB, ready ms {string.Join(", ", times.Select(t => t.ToString("F2")))}, median {times.Order().ElementAt(2):F2}");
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
    public void IsolatedStartupHotkeyReloadWorkerReuseAndExit()
    {
        Build();
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Ready");
        using var handled = new EventWaitHandle(false, EventResetMode.AutoReset, id + ".Handled");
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
        Sample(host, "After worker exit");
        Assert.True(host.PrivateMemorySize64 < 10 * 1048576);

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
    private static extern nint FindWindowEx(nint parent, nint after, string cls, string? title);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint hwnd, out int pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint GetProp(nint hwnd, string key);
    [DllImport("user32.dll")] private static extern bool PostMessage(nint hwnd, uint msg, nint w, nint l);
    [DllImport("user32.dll")] private static extern bool RegisterHotKey(nint hwnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(nint hwnd, int id);
    [DllImport("kernel32.dll")] private static extern bool GetNamedPipeServerProcessId(SafePipeHandle handle, out int pid);
}
