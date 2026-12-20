using System.Diagnostics;
using System.Runtime.CompilerServices;
using Xunit;

namespace WinShot.Tests;

internal static class IsolatedWpfTest
{
    // WPF permits one Application per process. Run the selected test in a fresh
    // host on the same hidden desktop so it cannot inherit a dead dispatcher.
    internal static async Task RunAsync<T>(Func<Task> body, [CallerMemberName] string method = "")
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        const string marker = "WINSHOT_ISOLATED_WPF_TEST";
        string test = $"{typeof(T).FullName}.{method}";
        if (Environment.GetEnvironmentVariable(marker) == test)
        {
            await body();
            return;
        }

        var start = new ProcessStartInfo("dotnet")
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            ArgumentList = { "vstest", typeof(T).Assembly.Location, $"--Tests:{test}" },
        };
        start.Environment[marker] = test;
        using var child = Process.Start(start)!;
        var stdout = child.StandardOutput.ReadToEndAsync();
        var stderr = child.StandardError.ReadToEndAsync();
        try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
        catch (TimeoutException)
        {
            if (!child.HasExited) child.Kill(entireProcessTree: true);
            throw;
        }
        string report = await stdout + await stderr;
        Assert.True(child.ExitCode == 0 && report.Contains("Passed!", StringComparison.Ordinal), report);
    }
}
