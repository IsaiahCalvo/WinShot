using System.Diagnostics;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using WinShot.Core;
using WF = System.Windows.Forms;

namespace WinShot;

internal static class EntryPoint
{
    [STAThread]
    private static void Main(string[] args)
    {
        long start = Stopwatch.GetTimestamp();
        bool worker = args.FirstOrDefault() == "--worker";
        string pipe = worker ? CommandServer.WorkerPipeName : CommandServer.TrayPipeName;
        // Benchmark the normal shell without touching the signed-in user's instance.
        bool isolated = Environment.GetEnvironmentVariable("WINSHOT_TEST_MODE") == "1" &&
            Environment.GetEnvironmentVariable("WINSHOT_PIPE_NAME") is { Length: > 0 };
        if (!worker && Environment.GetEnvironmentVariable("WINSHOT_HOST_FALLBACK") != "1" &&
            Environment.ProcessPath is { } exe)
        {
            if (!isolated && !PackageIdentity.IsPackaged && args is (["--register-shell"] or ["--install-desktop"]))
            {
                ProtocolRegistrar.EnsureRegistered();
                ProtocolRegistrar.EnsureOpenWithRegistered();
                if (args[0] == "--install-desktop")
                {
                    var settings = new SettingsService();
                    settings.Load();
                    StartupRegistration.Reconcile(settings.Current.LaunchAtStartup ||
                        StartupRegistration.IsEnabled() == true);
                }
                return;
            }
            string host = StartupRegistration.PreferredExecutable(exe);
            if (host != exe && LaunchHost(host, args)) return;
        }
        if (isolated) pipe = Environment.GetEnvironmentVariable("WINSHOT_PIPE_NAME")!;
        if ((worker || isolated) && Environment.GetEnvironmentVariable("WINSHOT_SETTINGS_PATH") is { Length: > 0 } path)
        {
            SettingsService.DirOverride = Path.GetDirectoryName(Path.GetFullPath(path));
            Log.DirOverride = Path.Combine(SettingsService.Dir, "Logs");
        }
        using var mutex = new Mutex(true, worker || isolated ? pipe + ".Instance" :
            "WinShot-SingleInstance" + PackageIdentity.InstanceSuffix, out bool ownsMutex);
        try
        {
            if ((worker || isolated) && !ownsMutex)
            {
                foreach (var command in worker ? CommandServer.WorkerArguments(args) : CommandServer.ParseArguments(args))
                    CommandServer.TrySendToRunningInstance(command, pipe);
                return;
            }
            Start(args, ownsMutex, start, pipe, worker, isolated);
        }
        finally
        {
            if (ownsMutex) mutex.ReleaseMutex();
        }
    }

    // Explorer, URL handlers and old shortcuts all point to WinShot.exe.
    // Keep the caller's working directory and argument boundaries for relative files.
    internal static bool LaunchHost(string host, string[] args)
    {
        try
        {
            if (PackageIdentity.TrayApplicationId(host) is { } appId)
            {
                ActivatePackagedHost(appId, args);
                return true;
            }
            var start = new ProcessStartInfo(host) { UseShellExecute = false };
            foreach (var arg in args) start.ArgumentList.Add(arg);
            using var process = Process.Start(start);
            return process is not null;
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or COMException)
        {
            Log.Error("Native host unavailable, starting managed tray", ex);
            return false;
        }
    }

    [ComImport, Guid("2e941141-7f97-4756-ba1d-9decde894a3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IApplicationActivationManager
    {
        void ActivateApplication([MarshalAs(UnmanagedType.LPWStr)] string appId,
            [MarshalAs(UnmanagedType.LPWStr)] string arguments, uint options, out uint processId);
    }

    private static void ActivatePackagedHost(string appId, string[] args)
    {
        var type = Type.GetTypeFromCLSID(new Guid("45ba127d-10a8-46ea-8ab7-56ea9078943c"), throwOnError: true)!;
        var manager = (IApplicationActivationManager)Activator.CreateInstance(type)!;
        try { manager.ActivateApplication(appId, PackagedArguments(args), 0, out _); }
        finally { Marshal.ReleaseComObject(manager); }
    }

    internal static string PackagedArguments(string[] args)
    {
        // Shell activation chooses a new working directory. Resolve file names
        // before leaving the caller, then keep each path in its own argv element.
        var commands = CommandServer.ParseArguments(args).ToArray();
        if (commands.Length > 0 && commands.All(c => c.StartsWith("edit:", StringComparison.Ordinal)))
            args = ["--open", .. commands.Select(c => c[5..])];
        return string.Join(' ', args.Select(arg => "\"" + Regex.Replace(arg, "(\\\\*)(\"|$)",
            match => match.Groups[1].Value + match.Groups[1].Value +
                (match.Groups[2].Value == "\"" ? "\\\"" : "")) + "\""));
    }

    private static void Start(string[] args, bool ownsMutex, long start, string pipe, bool worker, bool isolated)
    {
        if (!ownsMutex)
        {
            Forward(args);
            return;
        }

        Run(start, LoadSettingsAsync(), pipe, worker, isolated);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Forward(string[] args) => Program.Forward(args);

    private static Task<SettingsService> LoadSettingsAsync() =>
        Task.Run(() =>
        {
            var settings = new SettingsService();
            settings.Load();
            return settings;
        });

    // Defer resolving the WinForms shell until settings I/O is in flight.
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Run(long start, Task<SettingsService> loading, string pipe, bool worker, bool isolated) =>
        new Program { IsWorker = worker, Isolated = isolated }.Run(start, loading, pipe, Program.RunApplication);
}

// Keep the first JITted method independent of WPF. The shell and the hotkey
// message window live on the same STA as the eventual Application dispatcher.
internal sealed class Program
{
    internal bool IsWorker { get; init; }
    internal bool Isolated { get; init; }
    internal SettingsService Settings { get; private set; } = null!;
    internal WF.NotifyIcon Tray { get; private set; } = null!;
    internal HotkeyManager Hotkeys { get; private set; } = null!;
    internal List<string> FailedHotkeys { get; private set; } = null!;
    internal long ReadyMs { get; private set; }

    internal static void Forward(string[] args)
    {
        if (args.Length == 0) return;
        if (!ForwardCommands(args, CommandServer.TrySendToRunningInstance))
            Log.Error("WinShot could not open the requested file or deliver the command to the running instance.");
    }

    internal static bool ForwardCommands(string[] args, Func<string, bool> send)
    {
        bool any = false, delivered = true;
        foreach (string command in CommandServer.ParseArguments(args))
        {
            any = true;
            delivered &= send(command);
        }
        return any && delivered;
    }

    internal void Run(long start, Task<SettingsService> loading, string pipeName, Action<Program> runApplication)
    {
        using var server = new CommandServer(pipeName, IsWorker ? AdmitWorkerCommand : null);
        if (!IsWorker) server.CommandReceived += Receive;
        server.Start();

        // WinForms controls (the Fast* selectors, scrolling chrome) route UI-thread exceptions
        // through their own NativeWindow callback, which would otherwise pop the default .NET
        // "Unhandled exception" dialog — e.g. on a transient graphics-device error (0x8007001F),
        // common over RDP. Catch + log + continue instead; a capture overlay must never crash
        // the whole app. Must be set before any WinForms window is created on this thread.
        try { WF.Application.SetUnhandledExceptionMode(WF.UnhandledExceptionMode.CatchException); }
        catch (Exception ex) { Log.Error("Could not set WinForms unhandled-exception mode", ex); }
        WF.Application.ThreadException += (_, args) =>
            Log.Error("Unhandled WinForms UI exception (continuing)", args.Exception);

        if (IsWorker)
        {
            Settings = loading.GetAwaiter().GetResult();
            ReadyMs = (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            runApplication(this);
            return;
        }

        using var tray = new WF.NotifyIcon { Icon = TrayIconFactory.Create(), Text = "WinShot" };
        Tray = tray;
        tray.DoubleClick += OnDoubleClick;
        tray.MouseUp += OnMouseUp;
        using var hotkeys = new HotkeyManager();
        Hotkeys = hotkeys;
        Settings = loading.GetAwaiter().GetResult();
        tray.Visible = Settings.Current.ShowTrayIcon;
        FailedHotkeys = hotkeys.RegisterAll(Settings.Current, Dispatch);
        ReadyMs = (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        if (Isolated && Environment.GetEnvironmentVariable("WINSHOT_READY_EVENT") is string name &&
            EventWaitHandle.TryOpenExisting(name, out var ready))
            using (ready) ready.Set();
        runApplication(this);
    }

    // Windows queues hotkeys while WPF initializes on this STA. A nested
    // message pump can deliver one early, and the pipe already has a reader.
    // Never hold the queue lock while running a command (it may open a dialog).
    private readonly Queue<(string Command, bool Hotkey, HostFrame? Frame)> _pending = new();
    private App? _app;
    private bool _openMenu;
    private int _queuedWorkerCommands;
    private bool _workerRetiring;
    private readonly Queue<Guid> _admitted = new();

    // Acceptance and idle retirement are mutually exclusive. Keep the worker alive
    // from the pipe acknowledgement until the dispatcher starts the command.
    private bool AdmitWorkerCommand(string command, Action? acknowledge)
    {
        lock (_pending)
        {
            if (_workerRetiring)
            {
                if (Isolated && Environment.GetEnvironmentVariable("WINSHOT_WORKER_RETIRING_EVENT") is { } name &&
                    EventWaitHandle.TryOpenExisting(name + ".Rejected", out var rejected))
                    using (rejected) rejected.Set();
                return false;
            }
            Guid id = default;
            HostFrame? frame = null;
            if (acknowledge != null && command.StartsWith('{'))
            {
                var parts = command.Split('|', 3);
                if (parts.Length != 3 || !Guid.TryParseExact(parts[0], "B", out id) || id == Guid.Empty) return false;
                if (_admitted.Contains(id)) { acknowledge(); return true; }
                frame = HostFrame.Open(id, parts[1]);
                command = parts[2];
            }
            _queuedWorkerCommands++;
            if (_app is { } app) QueueWorkerCommand(app, command, frame);
            else _pending.Enqueue((command, false, frame));
            if (id != default)
            {
                _admitted.Enqueue(id);
                if (_admitted.Count > 128) _admitted.Dequeue();
            }
            acknowledge?.Invoke();
            return true;
        }
    }

    private void QueueWorkerCommand(App app, string command, HostFrame? frame) => app.Dispatcher.BeginInvoke(() =>
    {
        lock (_pending) _queuedWorkerCommands--;
        app.RunWorkerCommand(command, frame);
    });

    internal bool TryRetireWorker()
    {
        lock (_pending)
        {
            if (_queuedWorkerCommands != 0) return false;
            _workerRetiring = true;
            return true;
        }
    }

    private void Receive(string command) => Route(command, false);
    private void Dispatch(string command) => Route(command, true);
    private void OnDoubleClick(object? sender, EventArgs args) => Dispatch("capture-area");
    private void OnMouseUp(object? sender, WF.MouseEventArgs args)
    {
        if (args.Button == WF.MouseButtons.Right) _openMenu = true;
    }

    private void Route(string command, bool hotkey)
    {
        App? app;
        lock (_pending)
        {
            app = _app;
            if (app is null)
            {
                _pending.Enqueue((command, hotkey, null));
                return;
            }
        }
        if (hotkey) app.DispatchHotkey(command);
        else app.OnCommandReceived(command);
    }

    internal void Attach(App app)
    {
        if (!IsWorker)
        {
            Tray.DoubleClick -= OnDoubleClick;
            Tray.MouseUp -= OnMouseUp;
        }
        lock (_pending)
        {
            _app = app;
            foreach (var item in _pending)
                if (IsWorker) QueueWorkerCommand(app, item.Command, item.Frame);
                else app.Dispatcher.BeginInvoke(() => Route(item.Command, item.Hotkey));
            _pending.Clear();
        }
        if (_openMenu)
            app.Dispatcher.BeginInvoke(() =>
            {
                app.EnsureTrayMenu();
                Tray.ContextMenuStrip?.Show(WF.Cursor.Position);
            });
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static void RunApplication(Program? startup)
    {
        App app = startup is null ? new App() : new App(startup);
        // App.xaml contains only this shutdown policy. Avoid parsing BAML
        // until the first themed window requests its resource dictionary.
        app.ShutdownMode = System.Windows.ShutdownMode.OnExplicitShutdown;
        app.Run();
    }
}
