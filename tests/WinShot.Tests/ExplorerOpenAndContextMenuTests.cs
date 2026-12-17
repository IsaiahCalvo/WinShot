using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Windows;
using System.Windows.Threading;
using Microsoft.Win32;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Recording;
using Xunit;

namespace WinShot.Tests;

public class ExplorerOpenAndContextMenuTests : IDisposable
{
    private readonly string _dir = Directory.CreateDirectory(Path.Combine(AppContext.BaseDirectory,
        "Explorer tests #" + Guid.NewGuid().ToString("N"))).FullName;

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    private string MakeFile(string name)
    {
        string path = Path.Combine(_dir, name);
        File.WriteAllBytes(path, []);
        return path;
    }

    [Theory]
    [InlineData(".png")]
    [InlineData(".jpg")]
    [InlineData(".jpeg")]
    [InlineData(".jfif")]
    [InlineData(".webp")]
    [InlineData(".bmp")]
    [InlineData(".gif")]
    [InlineData(".mp4")]
    [InlineData(".winshot")]
    [InlineData(".ico")]
    [InlineData(".heic")]
    [InlineData(".heif")]
    [InlineData(".avif")]
    [InlineData(".tif")]
    [InlineData(".tiff")]
    public void ParseExplorerFile(string extension)
    {
        string file = MakeFile("Test #1" + extension.ToUpperInvariant());
        // '?' is valid in the extended Windows prefix, not a normal file name.
        foreach (string path in new[] { file, @"\\?\" + file })
        {
            string expected = "edit:" + path;
            foreach (string arg in new[] { path, $"\"{path}\"", expected, $"--open \"{path}\"", "--edit " + path })
            {
                Assert.Equal(expected, CommandServer.ParseCommand(arg));
                Assert.Equal(expected, CommandServer.WithQuery(expected, arg));
                Assert.Equal(CaptureCommandOptions.None, CommandServer.ParseOptions(arg));
            }
            Assert.Equal(expected, Assert.Single(CommandServer.ParseArguments(["--open", path])));
        }
    }

    [Fact]
    public void StartupAndForwardHandleMixedSelectionsAndFailedDelivery()
    {
        string first = MakeFile("has spaces #1.png"), second = MakeFile("other.gif");
        string[] args = ["--edit", .. first.Split(' '), "bad.txt", "--open", second];
        string[] expected = ["edit:" + first, "edit:" + second];
        Assert.Equal(expected, CommandServer.ParseArguments(args));
        var sent = new List<string>();
        Assert.False(Program.ForwardCommands(args, command => { sent.Add(command); return sent.Count > 1; }));
        Assert.Equal(expected, sent);
        Assert.False(Program.ForwardCommands(["--open", "exit"], _ => true));
        Assert.Equal("capture-area?then=pin", Assert.Single(CommandServer.ParseArguments(["winshot://capture-area?then=pin"])));
        Assert.Equal("capture-area?source=a.png", Assert.Single(CommandServer.ParseArguments(["winshot://capture-area?source=a.png"])));
    }

    [Fact]
    public async Task ConnectionRetriesWhilePrimaryStarts()
    {
        string name = "WinShot.Test." + Guid.NewGuid().ToString("N");
        using var primary = new CommandServer(name);
        var received = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        primary.CommandReceived += message => received.TrySetResult(message);
        string command = "edit:" + MakeFile("early.png");
        var sending = Task.Factory.StartNew(() => CommandServer.TrySendToRunningInstance(command, name),
            CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        await Task.Delay(650);
        primary.Start();
        Assert.True(await sending);
        Assert.Equal(command, await received.Task.WaitAsync(TimeSpan.FromSeconds(5)));
    }

    [Fact]
    public async Task BurstReachesPrimaryWhileOneClientStalls()
    {
        string name = "WinShot.Test." + Guid.NewGuid().ToString("N");
        using var primary = new CommandServer(name);
        var received = new ConcurrentQueue<string>();
        primary.CommandReceived += received.Enqueue;
        primary.Start();
        using var idle = new NamedPipeClientStream(".", name, PipeDirection.Out);
        idle.Connect(3000);
        string[] files = Enumerable.Range(0, 32).Select(i => MakeFile($"{i}.png")).ToArray();
        var results = await Task.WhenAll(files.Select(file => Task.Factory.StartNew(
            () => Program.ForwardCommands([file], command => CommandServer.TrySendToRunningInstance(command, name)),
            CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)));
        Assert.All(results, result => Assert.True(result));
        Assert.True(SpinWait.SpinUntil(() => received.Count == files.Length, 5000));
        primary.Dispose();
        await primary.Completion.WaitAsync(TimeSpan.FromSeconds(3));
        Assert.Equal(files.Select(path => "edit:" + path).Order(), received.Order());
    }

    [Fact]
    public void FileAssociationsRepairStaleEntriesAndLeaveDefaultsAlone()
    {
        string root = @"Software\WinShot.Tests." + Guid.NewGuid().ToString("N");
        try
        {
            using var classes = Registry.CurrentUser.CreateSubKey(root);
            const string exe = @"C:\WinShot test\WinShot.exe";
            const string app = @"Applications\WinShot.exe";
            string command = $"\"{exe}\" \"%1\"";
            object? Read(string path, string? name = null)
            {
                using var key = classes.OpenSubKey(path);
                return key?.GetValue(name);
            }
            Assert.True(ProtocolRegistrar.RegisterFileHandlers(classes, exe));
            Assert.False(ProtocolRegistrar.RegisterFileHandlers(classes, exe));
            classes.DeleteSubKeyTree(app);
            Assert.True(ProtocolRegistrar.RegisterFileHandlers(classes, exe));
            Assert.Equal(command, Read(@"WinShot.Image\shell\open\command"));
            Assert.Equal(command, Read(app + @"\shell\open\command"));
            Assert.Equal("WinShot", Read(app, "FriendlyAppName"));
            foreach (string ext in CommandServer.EditableExtensions)
            {
                Assert.Equal("", Read(app + @"\SupportedTypes", ext));
                Assert.NotNull(Read(ext + @"\OpenWithProgids", "WinShot.Image"));
                Assert.Null(Read(ext));
            }
            foreach (string type in new[] { "image", ".mp4", ".winshot" })
            {
                string verb = $@"SystemFileAssociations\{type}\shell\EditWithWinShot";
                Assert.Equal("Edit with WinShot", Read(verb));
                Assert.Equal($"\"{exe}\",0", Read(verb, "Icon"));
                Assert.Equal(command, Read(verb + @"\command"));
            }
        }
        finally { Registry.CurrentUser.DeleteSubKeyTree(root, false); }
    }

    [Fact]
    public async Task EditorTypesAndProjectAnnotationSurviveOpening()
    {
        // WPF allows only one Application per process. Keep its theme and dispatcher
        // independent of the other window fixtures on the hidden test desktop.
        const string marker = "WINSHOT_TEST_FILE_EDITORS";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(EditorTypesAndProjectAnnotationSurviveOpening)}" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(60)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            Assert.True(child.ExitCode == 0 && report.Contains("Passed!"), report);
            return;
        }
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var dispatcher = Dispatcher.CurrentDispatcher;
            dispatcher.InvokeAsync(async () =>
            {
                try
                {
                    _ = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                    ThemeResources.EnsureLoaded();
                    using var bitmap = new System.Drawing.Bitmap(80, 60);
                    var settings = new SettingsService();
                    var history = new HistoryService(settings);
                    string png = MakeFile("sample.png"), gif = MakeFile("sample.gif"), project = MakeFile("sample.winshot");
                    bitmap.Save(png, System.Drawing.Imaging.ImageFormat.Png);
                    bitmap.Save(gif, System.Drawing.Imaging.ImageFormat.Gif);
                    var doc = new ProjectDocument { Annotations = { AnnotationData.ForEmoji(new Point(5, 6), "X") } };
                    ProjectSerializer.Save(project, bitmap, doc, []);
                    foreach (string path in new[] { png, gif, MakeFile("sample.mp4"), project })
                    {
                        Window editor = await App.CreateFileEditorAsync(path, settings, history);
                        try
                        {
                            if (path == gif) Assert.IsType<GifEditorWindow>(editor);
                            else if (path.EndsWith(".mp4")) Assert.IsType<VideoEditorWindow>(editor);
                            else
                            {
                                var image = Assert.IsType<EditorWindow>(editor);
                                if (path == project)
                                {
                                    var child = Assert.Single(image.AnnotationCanvas.Children.Cast<FrameworkElement>());
                                    Assert.IsType<AnnotationData>(child.Tag);
                                }
                            }
                        }
                        finally { editor.Close(); }
                    }
                }
                catch (Exception ex) { failure = ex; }
                finally
                {
                    Application.Current?.Shutdown();
                    if (!dispatcher.HasShutdownStarted) dispatcher.InvokeShutdown();
                }
            });
            Dispatcher.Run();
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(30)));
        Assert.Null(failure);
    }
}
