using System.IO;
using Microsoft.Win32;
using WinShot.Core;
using Xunit;

namespace WinShot.Tests;

public sealed class StorePackagingComplianceTests : IDisposable
{
    [Fact]
    public void AppAndInstallerSharePublisherAndCopyright()
    {
        var app = System.Diagnostics.FileVersionInfo.GetVersionInfo(typeof(AppInfo).Assembly.Location);
        Assert.Equal("Kal Voe", app.CompanyName);
        Assert.Equal("Copyright © 2026 Kal Voe", app.LegalCopyright);
        var installer = File.ReadAllText(Path.Combine(TestPaths.RepoRoot(), "installer", "WinShot.iss"));
        Assert.Contains("#define MyAppPublisher \"Kal Voe\"", installer);
        Assert.Contains("AppPublisher={#MyAppPublisher}", installer);
        Assert.Contains("VersionInfoCompany={#MyAppPublisher}", installer);
        Assert.Contains("AppCopyright=Copyright © 2026 {#MyAppPublisher}", installer);
    }

    private readonly bool? _previous = PackageIdentity.PackagedOverrideForTests;
    public void Dispose() => PackageIdentity.PackagedOverrideForTests = _previous;

    [Fact]
    public void TestHostHasNoPackageIdentity()
    {
        Assert.Null(PackageIdentity.PackagedOverrideForTests);
        Assert.Null(PackageIdentity.PackageFullName);
        Assert.False(PackageIdentity.IsPackaged);
        Assert.False(UpdateService.IsStoreManaged);
    }

    [Fact]
    public async Task StoreRejectsInstallerBeforeNetworkOrFileAccess()
    {
        PackageIdentity.PackagedOverrideForTests = true;
        Assert.True(UpdateService.IsStoreManaged);
        Assert.Equal("ms-windows-store://pdp/?productid=9PK17F2DXD2F", UpdateService.StoreUpdatesUri);
        var result = await UpdateService.CheckAsync(new CancellationToken(true));
        Assert.Null(result.DownloadUrl);
        Assert.Contains("Microsoft Store", result.Message);
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() =>
            UpdateService.DownloadAndLaunchAsync("https://github.com/IsaiahCalvo/WinShot/releases/download/v0/Setup.exe",
                "0", new CancellationToken(true)));
        Assert.Contains("Microsoft Store", error.Message);
    }

    [Fact]
    public async Task PortableInstallKeepsUpdaterValidationAndLoginCommand()
    {
        PackageIdentity.PackagedOverrideForTests = false;
        Assert.False(UpdateService.IsStoreManaged);
        Assert.Equal($"\"{Environment.ProcessPath}\"", StartupRegistration.LaunchCommand);
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() =>
            UpdateService.DownloadAndLaunchAsync("https://example.invalid/Setup.exe", "0"));
        Assert.Contains("matching WinShot GitHub release installer", error.Message);
    }

    // Check the early return before invoking each method, so removing a guard
    // fails the test before the test host can register itself on this machine.
    private static void RequireGuard(string file, string method, string guard)
    {
        string source = File.ReadAllText(Path.Combine(TestPaths.RepoRoot(), "src", "WinShot", "Core", file));
        int start = source.IndexOf("public static void " + method + "(", StringComparison.Ordinal);
        Assert.True(start >= 0);
        Assert.StartsWith(guard, source[(source.IndexOf('{', start) + 1)..].TrimStart());
    }

    [Fact]
    public void ManifestOwnsProtocolAndFileHandlers()
    {
        PackageIdentity.PackagedOverrideForTests = true;
        RequireGuard("ProtocolRegistrar.cs", "EnsureRegistered", "if (PackageIdentity.IsPackaged) return;");
        RequireGuard("ProtocolRegistrar.cs", "EnsureOpenWithRegistered", "if (PackageIdentity.IsPackaged) return;");
        static object?[] Commands() => new[] { @"winshot", @"WinShot.Image", @"Applications\WinShot.exe" }
            .Select(key => Registry.GetValue($@"HKEY_CURRENT_USER\Software\Classes\{key}\shell\open\command", "", null))
            .ToArray();
        var before = Commands();
        ProtocolRegistrar.EnsureRegistered();
        ProtocolRegistrar.EnsureOpenWithRegistered();
        Assert.Equal(before, Commands());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void StoreReconcileSkipsScheduledTaskAndRunKey(bool enabled)
    {
        PackageIdentity.PackagedOverrideForTests = true;
        RequireGuard("StartupRegistration.cs", "Reconcile", "if (!enabled || PackageIdentity.IsPackaged) return;");
        static object? ReadRun() => Registry.GetValue(
            @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run", "WinShot", null);
        var before = ReadRun();
        StartupRegistration.Reconcile(enabled);
        Assert.Equal(before, ReadRun());
    }
}
