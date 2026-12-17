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
            foreach (string name in retiredLibraries)
                Assert.DoesNotContain(buildFiles.Concat(files), file => file.Name.Equals(name, StringComparison.OrdinalIgnoreCase));
            Assert.DoesNotContain(files, file => file.Extension.Equals(".pdb", StringComparison.OrdinalIgnoreCase));
            Assert.All(Directory.GetDirectories(publish), dir =>
                Assert.Contains(Path.GetFileName(dir), new[] { "licenses", "Theme", "en" }));
            Assert.True(File.Exists(Path.Combine(publish, "WinShot.exe")));

            void CheckAsset(string source, string relative) =>
                Assert.Equal(File.ReadAllBytes(source), File.ReadAllBytes(Path.Combine(publish, relative)));
            CheckAsset(Path.Combine(root, "THIRD_PARTY_NOTICES.md"), "THIRD_PARTY_NOTICES.md");
            foreach (string file in Directory.GetFiles(Path.Combine(root, "licenses"), "*.txt"))
                CheckAsset(file, Path.GetRelativePath(root, file));
            foreach (string file in Directory.GetFiles(Path.Combine(project, "Theme", "Icons"), "*.svg"))
                CheckAsset(file, Path.GetRelativePath(project, file));
        }
        finally
        {
            if (Directory.Exists(temp)) Directory.Delete(temp, recursive: true);
        }
    }
}
