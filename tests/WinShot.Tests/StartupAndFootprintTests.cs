using System.Diagnostics;
using System.IO;
using System.Windows;
using WinShot.Core;
using Xunit;
using Xunit.Abstractions;

namespace WinShot.Tests;

// Don't run a compiler alongside time-sensitive window and capture smoke tests.
[CollectionDefinition(nameof(ReleasePublishCollection), DisableParallelization = true)]
public sealed class ReleasePublishCollection { }

[Collection(nameof(ReleasePublishCollection))]
public class StartupAndFootprintTests(ITestOutputHelper output)
{
    [Fact]
    public void TrayStartupLeavesThemeUnloadedUntilFirstWindow()
    {
        string project = Path.Combine(TestPaths.RepoRoot(), "src", "WinShot");
        Assert.DoesNotContain("Theme.xaml", File.ReadAllText(Path.Combine(project, "App.xaml")));
        string app = File.ReadAllText(Path.Combine(project, "App.xaml.cs"));
        int start = app.IndexOf("protected override void OnStartup(", StringComparison.Ordinal);
        int end = app.IndexOf("\n    }", start, StringComparison.Ordinal);
        Assert.DoesNotContain("ThemeResources.EnsureLoaded", app[start..end]);

        // ThemedWindowTests owns the process's one WPF Application. Exercise the
        // same dictionary loader on its own STA without creating a second one.
        _ = System.IO.Packaging.PackUriHelper.UriSchemePack;
        _ = Application.ResourceAssembly;
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                var resources = new ResourceDictionary();
                Assert.Null(ThemeResources.Find(resources));
                ThemeResources.EnsureLoaded(resources);
                var theme = Assert.Single(resources.MergedDictionaries);
                Assert.NotNull(theme["WindowBgBrush"]);
                ThemeResources.EnsureLoaded(resources);
                Assert.Same(theme, Assert.Single(resources.MergedDictionaries));
            }
            catch (Exception ex) { failure = ex; }
            finally { System.Windows.Threading.Dispatcher.CurrentDispatcher.InvokeShutdown(); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    [Fact]
    public void GeneratedSettingsPreserveExistingJson()
    {
        var settings = new Settings
        {
            ShowTrayIcon = false,
            HotkeyCaptureRegion = "Ctrl+Alt+F13",
            ShortcutBindings = { ["settings"] = "Alt+F10" },
            EditorPinnedTools = { new PinnedToolSetting { Kind = "Arrow", StrokeWidth = 3.5 } },
        };
        string legacy = System.Text.Json.JsonSerializer.Serialize(settings,
            new System.Text.Json.JsonSerializerOptions { WriteIndented = true });
        var metadata = SettingsJsonContext.Default.Settings;
        var loaded = System.Text.Json.JsonSerializer.Deserialize(legacy, metadata);
        Assert.NotNull(loaded);
        Assert.Equal(legacy, System.Text.Json.JsonSerializer.Serialize(loaded, metadata));
    }

    [Fact]
    public async Task ReleasePublishContainsOnlyRuntimeFilesAndRequiredAssets()
    {
        string root = TestPaths.RepoRoot();
        string project = Path.Combine(root, "src", "WinShot");
        string temp = Path.Combine(root, "artifacts", "publish-test-" + Guid.NewGuid().ToString("N"));
        string build = Path.Combine(temp, "bin");
        string publish = Path.Combine(temp, "publish");
        try
        {
            // An isolated output avoids stale symbols and conflicts with other test runs.
            var start = new ProcessStartInfo("dotnet")
            {
                WorkingDirectory = root,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                ArgumentList =
                {
                    "publish", Path.Combine(project, "WinShot.csproj"), "-c", "Release",
                    "-r", "win-x64", "--self-contained", "false", "-v:q",
                    "-p:PublishReadyToRun=true", "-p:OutputPath=" + build,
                    "-p:IntermediateOutputPath=" + Path.Combine(temp, "obj") + "/", "-o", publish,
                },
            };
            using var process = Process.Start(start)!;
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            await process.WaitForExitAsync();
            Assert.True(process.ExitCode == 0, await stdout + await stderr);

            var exe = Path.Combine(publish, "WinShot.exe");
            var host = Path.Combine(publish, "WinShot.Host.exe");
            Assert.Equal(exe, StartupRegistration.PreferredExecutable(exe));
            using var native = Process.Start(new ProcessStartInfo("powershell.exe")
            {
                UseShellExecute = false, CreateNoWindow = true,
                ArgumentList = { "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                    Path.Combine(root, "tools", "build-host.ps1"), "-OutputDir", publish },
            })!;
            await native.WaitForExitAsync();
            Assert.Equal(0, native.ExitCode);
            Assert.Equal(host, StartupRegistration.PreferredExecutable(exe));
            Assert.True(StartupRegistration.MatchesExecutable($"\"{host}\"", exe));
            Assert.True(StartupRegistration.MatchesExecutable(exe, exe));
            Assert.False(StartupRegistration.MatchesExecutable(Path.Combine(temp, "WinShot.exe"), exe));

            var files = new DirectoryInfo(publish).GetFiles("*", SearchOption.AllDirectories);
            long bytes = files.Sum(file => file.Length);
            output.WriteLine($"{files.Length} files, {bytes:N0} bytes ({bytes / 1048576d:F3} MiB)");
            // Allow about 20% growth over the 7,323,496-byte ReadyToRun publish (6.984 MiB).
            const long maxPublishBytes = 8_800_000;
            Assert.InRange(bytes, 1, maxPublishBytes);
            string[] retiredLibraries =
            [
                "ScreenRecorderLib.dll", "ScreenRecorderLib.xml",
                "SkiaSharp.dll", "libSkiaSharp.dll", "Microsoft.Windows.SDK.NET.dll", "WinRT.Runtime.dll",
                "Vortice.Direct3D11.dll", "Vortice.DirectX.dll", "Vortice.Mathematics.dll", "Vortice.DXGI.dll",
                "SharpGen.Runtime.dll", "SharpGen.Runtime.COM.dll", "zxing.dll",
                "System.Text.Json.dll", "System.IO.Pipelines.dll", "System.Text.Encodings.Web.dll",
            ];
            var buildFiles = new DirectoryInfo(build).GetFiles("*", SearchOption.AllDirectories);
            Assert.Contains(buildFiles, file => file.Name == "WinShot.dll");
            Assert.Contains(files, file => file.Name == "winshot_ffi.dll");
            foreach (string name in retiredLibraries)
                Assert.DoesNotContain(buildFiles.Concat(files), file => file.Name.Equals(name, StringComparison.OrdinalIgnoreCase));
            Assert.DoesNotContain(files, file => file.Extension.Equals(".pdb", StringComparison.OrdinalIgnoreCase));
            Assert.All(Directory.GetDirectories(publish), dir =>
                Assert.Contains(Path.GetFileName(dir), new[] { "licenses", "Theme", "en" }));
            Assert.True(File.Exists(Path.Combine(publish, "WinShot.exe")));

            await VerifyHostForwarding(publish, exe, host);

            void CheckAsset(string source, string relative) =>
                Assert.Equal(File.ReadAllBytes(source), File.ReadAllBytes(Path.Combine(publish, relative)));
            CheckAsset(Path.Combine(root, "THIRD_PARTY_NOTICES.md"), "THIRD_PARTY_NOTICES.md");
            CheckAsset(Path.Combine(root, "LICENSE"), Path.Combine("licenses", "WinShot.txt"));
            foreach (string file in Directory.GetFiles(Path.Combine(project, "Theme", "Icons"), "*.svg"))
                CheckAsset(file, Path.GetRelativePath(project, file));
        }
        finally
        {
            if (Directory.Exists(temp)) Directory.Delete(temp, recursive: true);
        }
    }

    // Run both published entry points against a private worker pipe. No real
    // capture, hotkeys or changes to the signed-in user's file associations.
    private static async Task VerifyHostForwarding(string folder, string exe, string host)
    {
        string id = $"WinShot.Tests.{Guid.NewGuid():N}";
        using var ready = new EventWaitHandle(false, EventResetMode.AutoReset, id);
        var received = System.Threading.Channels.Channel.CreateUnbounded<string>();
        using var worker = new CommandServer(id, (line, acknowledge) =>
        {
            acknowledge?.Invoke();
            return received.Writer.TryWrite(line);
        });
        worker.Start();
        Process Launch(string binary, params string[] args)
        {
            var start = new ProcessStartInfo(binary) { UseShellExecute = false, WorkingDirectory = folder };
            foreach (string arg in args) start.ArgumentList.Add(arg);
            start.Environment["WINSHOT_TEST_MODE"] = "1";
            start.Environment["WINSHOT_PIPE_NAME"] = id;
            start.Environment["WINSHOT_HOST_INSTANCE"] = @"Local\" + id + ".Instance";
            start.Environment["WINSHOT_SETTINGS_PATH"] = Path.Combine(folder, "settings.json");
            start.Environment["WINSHOT_NO_TRAY"] = "1";
            start.Environment["WINSHOT_READY_EVENT"] = id;
            return Process.Start(start)!;
        }
        using var tray = Launch(host);
        try
        {
            Assert.True(ready.WaitOne(10000));
            NativeHostArchitectureTests.CheckTrayCallbacks(tray);
            Assert.Equal("tray-double-click", await received.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5)));
            foreach (var binary in new[] { exe, host })
            foreach (var name in new[] { "still #1.png", "clip #2.mp4" })
            {
                string file = Path.Combine(folder, name);
                File.WriteAllBytes(file, []);
                using var client = Launch(binary, name.EndsWith(".png") ? [name] : ["--open", name]);
                await client.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(10));
                Assert.Equal(0, client.ExitCode);
                Assert.Equal("edit:" + file, await received.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(10)));
            }
            using var quit = Launch(host, "--quit");
            await tray.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(10));
            Assert.Equal(0, tray.ExitCode);
        }
        finally
        {
            if (!tray.HasExited) { tray.Kill(true); tray.WaitForExit(); }
        }
    }
}
