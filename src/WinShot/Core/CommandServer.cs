using System.IO;
using System.IO.Pipes;
using System.Text;

namespace WinShot.Core;

/// <summary>
/// The per-invocation overrides carried by a <c>winshot://</c> URL's query string —
/// <c>?then=</c> replaces the after-capture set for this capture only, <c>delayed=</c>
/// counts down first. <see cref="None"/> means "do exactly what the settings say".
/// </summary>
public sealed record CaptureCommandOptions(PostCaptureSet? Then, int DelaySeconds)
{
    public static readonly CaptureCommandOptions None = new(null, 0);
}

/// <summary>
/// Single-instance command routing over the "WinShot.Commands" named pipe.
/// A second WinShot process (e.g. launched via winshot://) forwards its command with
/// <see cref="TrySendToRunningInstance"/> and exits; the primary instance runs a
/// <see cref="CommandServer"/> that raises <see cref="CommandReceived"/> for each line.
/// The event fires on the accept-loop thread — callers marshal to the UI thread.
/// </summary>
public sealed class CommandServer : IDisposable
{
    public const string PipeName = "WinShot.Commands";
    internal static string TrayPipeName => PipeName + PackageIdentity.InstanceSuffix;
    internal static string WorkerPipeName =>
        Environment.GetEnvironmentVariable("WINSHOT_PIPE_NAME") ?? PipeName + ".Worker" + PackageIdentity.InstanceSuffix;

    internal static IEnumerable<string> WorkerArguments(string[] args)
    {
        if (args.Length < 2) return [];
        if (args[1] == "--quit") return ["exit"];
        if (args[1] == "--action" && args.Length == 3) return [args[2]];
        return ParseArguments(args[1..]);
    }

    private static readonly Dictionary<string, string> CommandAliases = new(StringComparer.OrdinalIgnoreCase)
    {
        ["color-picker"] = "pick-color",
    };

    private static readonly HashSet<string> ValidCommands = new(StringComparer.OrdinalIgnoreCase)
    {
        "capture-area",
        "capture-window",
        "capture-fullscreen",
        "capture-display",
        "capture-previous",
        "capture-window-background",
        "all-in-one",
        "record",
        "record-display",
        "ocr",
        "measure",
        "pick-color",
        "scrolling",
        "scroll-horizontal",
        "scroll-up",
        "history",
        "settings",
        "self-timer",
        "self-timer-region",
        "load-clipboard",
        "open-image",
        "restore-last",
        "exit",
    };

    // Shared with Explorer registration. Some formats require a Windows imaging codec.
    internal static readonly IReadOnlySet<string> EditableExtensions = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        ".png", ".jpg", ".jpeg", ".jfif", ".bmp", ".gif", ".tif", ".tiff", ".webp",
        ".ico", ".heic", ".heif", ".avif", ".mp4", ".winshot",
    };
    private const int ListenerCount = 4;

    private readonly object _gate = new();
    private CancellationTokenSource? _cts;
    private readonly string _pipeName;
    private readonly Func<string, Action?, bool>? _admitWorkerCommand;

    public CommandServer() : this(PipeName) { }
    internal CommandServer(string pipeName, Func<string, Action?, bool>? admitWorkerCommand = null)
    {
        _pipeName = pipeName;
        _admitWorkerCommand = admitWorkerCommand;
    }
    internal Task Completion { get; private set; } = Task.CompletedTask;

    public event Action<string>? CommandReceived;

    /// <summary>Starts the background accept loop. Safe to call once; later calls are no-ops.</summary>
    public void Start()
    {
        lock (_gate)
        {
            if (_cts is not null) return;
            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            Completion = Task.WhenAll(Enumerable.Range(0, ListenerCount).Select(_ => RunAsync(token)));
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_cts is not { } source) return;
            _cts = null;
            source.Cancel();
            // The listener may still be registering cancellation on a pending read.
            _ = Completion.ContinueWith(_ => source.Dispose(), CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }
    }

    /// <summary>
    /// Tries to hand a command to an already-running WinShot instance.
    /// Returns false when no instance is listening (2.5 s connect timeout).
    /// </summary>
    public static bool TrySendToRunningInstance(string command) => TrySendToRunningInstance(command, TrayPipeName);

    internal static bool TrySendToRunningInstance(string command, string pipeName)
    {
        // Retry connection only. Retrying after writing could open the same file twice.
        for (int attempt = 0; attempt < 5; attempt++)
        {
            using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.Out, PipeOptions.CurrentUserOnly);
            try { client.Connect(500); }
            catch (Exception ex) when (ex is TimeoutException or IOException)
            {
                if (attempt < 4) Thread.Sleep(30);
                continue;
            }
            catch (UnauthorizedAccessException ex)
            {
                Log.Error("Cannot connect to WinShot", ex);
                return false;
            }
            try
            {
                if (command.StartsWith("edit:", StringComparison.Ordinal) &&
                    GetNamedPipeServerProcessId(client.SafePipeHandle, out uint pid))
                    AllowSetForegroundWindow(pid);
                client.Write(Encoding.UTF8.GetBytes(command + "\n"));
                return true;
            }
            catch (IOException ex)
            {
                Log.Error("Failed to send command to running WinShot instance", ex);
                return false;
            }
        }
        return false;
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    private static extern bool GetNamedPipeServerProcessId(Microsoft.Win32.SafeHandles.SafePipeHandle pipe, out uint pid);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool AllowSetForegroundWindow(uint pid);

    /// <summary>
    /// Probes whether a primary instance is actually listening on the pipe, independent of
    /// the single-instance mutex. Used so a stale/abandoned mutex (e.g. left by a crashed
    /// instance) doesn't leave WinShot permanently unlaunchable.
    /// </summary>
    public static bool IsInstanceRunning()
    {
        try
        {
            using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
            client.Connect(400);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static bool IsOpenFlag(string arg) =>
        arg.Equals("--open", StringComparison.OrdinalIgnoreCase) ||
        arg.Equals("--edit", StringComparison.OrdinalIgnoreCase);

    // Only the first argument can be an automation verb. Never execute a filename
    // fragment such as "exit" as a separate command. Prefer complete arguments;
    // only reconstruct a split name when a token ends in a supported extension.
    internal static IEnumerable<string> ParseArguments(string[] args)
    {
        int first = 0;
        for (int i = 0; i < args.Length; ++i)
        {
            string arg = args[i].Trim().Trim('"');
            if (IsOpenFlag(arg))
            {
                first = i + 1;
                continue;
            }
            if (i == 0 && arg.StartsWith("winshot:", StringComparison.OrdinalIgnoreCase))
            {
                if (ParseCommand(arg) is string verb) yield return WithQuery(verb, arg);
                yield break;
            }
            if (Path.IsPathRooted(arg)) first = i;
            if (EditableExtensions.Contains(Path.GetExtension(arg)))
            {
                if ((first < i && TryParseEditCommand(string.Join(" ", args, first, i - first + 1), out var edit)) ||
                    TryParseEditCommand(arg, out edit))
                    yield return edit!;
                first = i + 1;
                continue;
            }
            if (i == 0 && ParseCommand(arg) is string command)
            {
                yield return WithQuery(command, arg);
                yield break;
            }
        }
    }

    /// <summary>
    /// Maps "winshot://capture-area", "winshot://capture-area?copy=1",
    /// "--capture-area", or bare "capture-area" to the canonical command name;
    /// unknown input returns null.
    /// </summary>
    public static string? ParseCommand(string arg)
    {
        if (string.IsNullOrWhiteSpace(arg)) return null;

        string s = arg.Trim().Trim('"');

        // Explorer "Open with" hands us a bare image path (or a second instance forwards
        // it as edit:<path>) — resolve it before the URL munging below can eat legal
        // path characters like '?' or '#'.
        if (TryParseEditCommand(s, out string? edit))
            return edit;

        if (s.StartsWith("winshot://", StringComparison.OrdinalIgnoreCase))
            s = s["winshot://".Length..];
        else if (s.StartsWith("winshot:", StringComparison.OrdinalIgnoreCase))
            s = s["winshot:".Length..];

        int queryStart = s.IndexOfAny(['?', '#']);
        if (queryStart >= 0)
            s = s[..queryStart];

        s = s.TrimStart('-');
        s = s.Trim('/');

        // Parameterized automation command (scroll-region:x,y,w,h[,auto][,save]) — the
        // args ride in the command itself, so it bypasses the fixed-name table.
        if (s.StartsWith("scroll-region:", StringComparison.OrdinalIgnoreCase))
            return s;

        if (CommandAliases.TryGetValue(s, out string? aliased))
            return aliased;

        return ValidCommands.TryGetValue(s, out string? command) ? command : null;
    }

    /// <summary>
    /// The query half of a <c>winshot://</c> URL: what to do with the capture
    /// (<c>?then=copy,save,edit,pin,thumbnail</c>) and how long to wait before taking it
    /// (<c>?delayed=10</c>). Both are per-invocation overrides — nothing here is persisted,
    /// so a scripted capture cannot quietly change what the user's own hotkeys do.
    /// </summary>
    public static CaptureCommandOptions ParseOptions(string arg)
    {
        if (string.IsNullOrWhiteSpace(arg))
            return CaptureCommandOptions.None;

        string s = arg.Trim().Trim('"');
        int queryStart = QueryStart(s);
        if (queryStart < 0 || queryStart == s.Length - 1)
            return CaptureCommandOptions.None;

        PostCaptureSet? then = null;
        int delaySeconds = 0;
        foreach (string pair in s[(queryStart + 1)..].Split(['&', ';'], StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = pair.IndexOf('=');
            string key = (eq < 0 ? pair : pair[..eq]).Trim();
            string value = eq < 0 ? string.Empty : Uri.UnescapeDataString(pair[(eq + 1)..].Trim());

            if (key.Equals("then", StringComparison.OrdinalIgnoreCase))
                then = PostCaptureSet.TryParseThen(value) ?? then;
            else if (key.Equals("delayed", StringComparison.OrdinalIgnoreCase) ||
                     key.Equals("delay", StringComparison.OrdinalIgnoreCase))
                delaySeconds = ClampDelay(value);
        }
        return then is null && delaySeconds == 0 ? CaptureCommandOptions.None : new(then, delaySeconds);
    }

    /// <summary>
    /// Re-attaches the raw URL's query to an already-resolved command name. A second
    /// WinShot process forwards the resolved command (so a relative "Open with" path is
    /// made absolute against the right working directory) — without this the primary
    /// instance would receive the verb and lose the <c>?then=</c> that came with it.
    /// </summary>
    public static string WithQuery(string command, string? rawArg)
    {
        if (string.IsNullOrWhiteSpace(rawArg))
            return command;

        string s = rawArg.Trim().Trim('"');
        int queryStart = QueryStart(s);
        return queryStart < 0 || queryStart == s.Length - 1 ? command : command + "?" + s[(queryStart + 1)..];
    }

    /// <summary>
    /// Where a <c>winshot://</c> URL's query begins, or -1 when the argument has none.
    /// A file path is not a URL: '#' and '?' are legal in a Windows file name, so an
    /// argument that resolves to an <c>edit:&lt;path&gt;</c> command has no query at all —
    /// the same guard <see cref="ParseCommand"/> runs before its own URL munging.
    /// Without it, "Open with" on <c>note#1.png</c> while WinShot was already running was
    /// forwarded as <c>edit:…note#1.png?1.png</c>, which the running instance could not
    /// parse back into a path, and the file opened nowhere.
    /// </summary>
    private static int QueryStart(string trimmed) =>
        TryParseEditCommand(trimmed, out _) ? -1 : trimmed.IndexOfAny(['?', '#']);

    /// <summary>
    /// A delay is seconds, and a capture nobody is waiting for is a bug rather than a
    /// feature: anything unparseable, negative or past a minute is refused rather than
    /// parking the app in a countdown a script cannot cancel.
    /// </summary>
    private static int ClampDelay(string value) =>
        int.TryParse(value, out int seconds) && seconds > 0 ? Math.Min(seconds, 60) : 0;

    /// <summary>Maps an existing image-file path (bare or "edit:"-prefixed) to
    /// "edit:&lt;full path&gt;"; anything else returns false.</summary>
    private static bool TryParseEditCommand(string s, out string? command)
    {
        command = null;
        if (s.StartsWith("edit:", StringComparison.OrdinalIgnoreCase))
            s = s["edit:".Length..];
        else if (s.Length > 6 && char.IsWhiteSpace(s[6]) && IsOpenFlag(s[..6]))
            s = s[7..];
        string path = s.Trim().Trim('"');
        if (!EditableExtensions.Contains(Path.GetExtension(path)))
            return false;
        try
        {
            path = Path.GetFullPath(path);
            if (!File.Exists(path))
                return false;
        }
        catch
        {
            return false; // not a well-formed path — let the command table have a go
        }
        command = "edit:" + path;
        return true;
    }

    // One command per connection. Bound both the read time and the buffer so a
    // half-written command cannot monopolize the pipe or grow ReadLine forever.
    private static async Task<string?> ReadCommandAsync(Stream stream, CancellationToken token, bool worker)
    {
        int maxChars = 32768 + 5 + (worker ? 128 : 0); // Long path plus worker request id and physical bounds.
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(1));
        using var reader = new StreamReader(stream, new UTF8Encoding(false, true),
            detectEncodingFromByteOrderMarks: false, leaveOpen: true);
        var buffer = new char[512];
        var line = new StringBuilder();
        while (true)
        {
            int count = await reader.ReadAsync(buffer.AsMemory(), deadline.Token).ConfigureAwait(false);
            if (count == 0) return null; // a broken writer never committed its command
            int end = Array.FindIndex(buffer, 0, count, c => c is '\r' or '\n');
            int length = end < 0 ? count : end;
            if (line.Length + length > maxChars || Array.IndexOf(buffer, '\0', 0, length) >= 0)
                return null;
            line.Append(buffer, 0, length);
            if (end >= 0) return line.ToString().TrimStart('\uFEFF').Trim();
        }
    }

    private async Task RunAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                using var server = new NamedPipeServerStream(
                    _pipeName, _admitWorkerCommand is null ? PipeDirection.In : PipeDirection.InOut,
                    maxNumberOfServerInstances: ListenerCount, PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly, 4096, 1);

                await server.WaitForConnectionAsync(token).ConfigureAwait(false);

                string? line;
                try
                {
                    line = await ReadCommandAsync(server, token, _admitWorkerCommand is not null).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is IOException or DecoderFallbackException or OperationCanceledException)
                {
                    continue; // disconnected, malformed, timed out or shutting down
                }
                if (!token.IsCancellationRequested && !string.IsNullOrWhiteSpace(line))
                {
                    try
                    {
                        if (_admitWorkerCommand is null)
                            CommandReceived?.Invoke(line);
                        else if (line[0] != '\u0001')
                            _admitWorkerCommand(line, null); // Existing write-only clients.
                        else if (line.Length == 1 || !_admitWorkerCommand(line[1..], () => server.WriteByte(1)))
                            server.WriteByte(0);
                    }
                    catch (IOException) when (_admitWorkerCommand is not null) { }
                    catch (Exception ex)
                    {
                        Log.Error("Command handler threw", ex);
                    }
                }
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (Exception ex)
            {
                Log.Error("Command pipe accept loop error", ex);
                try
                {
                    await Task.Delay(250, token).ConfigureAwait(false); // avoid a tight failure loop
                }
                catch (OperationCanceledException)
                {
                    break;
                }
            }
        }
    }
}
