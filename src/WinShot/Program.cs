using System.Diagnostics;
using System.Runtime.CompilerServices;
using WinShot.Core;
using WF = System.Windows.Forms;

namespace WinShot;

internal static class EntryPoint
{
    [STAThread]
    private static void Main(string[] args)
    {
        long start = Stopwatch.GetTimestamp();
        using var mutex = new Mutex(true, "WinShot-SingleInstance", out bool ownsMutex);
        try
        {
            Start(args, ownsMutex, start);
        }
        finally
        {
            if (ownsMutex) mutex.ReleaseMutex();
        }
    }

    private static void Start(string[] args, bool ownsMutex, long start)
    {
        if (!ownsMutex)
        {
            Forward(args);
            return;
        }

        Run(start, LoadSettingsAsync());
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
    private static void Run(long start, Task<SettingsService> loading) =>
        new Program().Run(start, loading, CommandServer.PipeName, Program.RunApplication);
}

// Keep the first JITted method independent of WPF. The shell and the hotkey
// message window live on the same STA as the eventual Application dispatcher.
internal sealed class Program
{
    internal SettingsService Settings { get; private set; } = null!;
    internal WF.NotifyIcon Tray { get; private set; } = null!;
    internal HotkeyManager Hotkeys { get; private set; } = null!;
    internal List<string> FailedHotkeys { get; private set; } = null!;
    internal long ReadyMs { get; private set; }

    internal static void Forward(string[] args)
    {
        if (args.Length == 0)
        {
            RunApplication(null);
            return;
        }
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
        using var server = new CommandServer(pipeName);
        server.CommandReceived += Receive;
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
        runApplication(this);
    }

    // Windows queues hotkeys while WPF initializes on this STA. A nested
    // message pump can deliver one early, and the pipe already has a reader.
    // Never hold the queue lock while running a command (it may open a dialog).
    private readonly Queue<(string Command, bool Hotkey)> _pending = new();
    private App? _app;
    private bool _openMenu;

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
                _pending.Enqueue((command, hotkey));
                return;
            }
        }
        if (hotkey) app.DispatchHotkey(command);
        else app.OnCommandReceived(command);
    }

    internal void Attach(App app)
    {
        Tray.DoubleClick -= OnDoubleClick;
        Tray.MouseUp -= OnMouseUp;
        lock (_pending)
        {
            _app = app;
            foreach (var item in _pending)
                app.Dispatcher.BeginInvoke(() => Route(item.Command, item.Hotkey));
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
