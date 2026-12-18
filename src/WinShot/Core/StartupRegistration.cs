using System.Diagnostics;
using System.IO;
using System.Xml.Linq;
using Microsoft.Win32;

namespace WinShot.Core;

/// <summary>
/// The desktop installer uses a logon task. Portable installs use the Run key.
/// Only one should launch the tray. Store packages use WinRT exclusively.
/// </summary>
public static class StartupRegistration
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValueName = "WinShot";
    private const string AutostartTaskName = "WinShot Autostart";

    internal static string PreferredExecutable(string exe)
    {
        string host = Path.Combine(Path.GetDirectoryName(exe)!, "WinShot.Host.exe");
        return File.Exists(host) ? host : exe;
    }

    public static string? LaunchCommand => Environment.ProcessPath is { } exe
        ? $"\"{(PackageIdentity.IsPackaged ? exe : PreferredExecutable(exe))}\"" : null;

    internal static bool MatchesExecutable(string? command, string exe)
    {
        string? path = command?.Trim().Trim('"');
        return string.Equals(path, exe, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(path, Path.Combine(Path.GetDirectoryName(exe)!, "WinShot.Host.exe"),
                StringComparison.OrdinalIgnoreCase);
    }

    // Return null when Windows cannot report state. Keep the saved preference
    // for packaged installs, where only WinRT owns the startup task.
    public static bool? IsEnabled()
    {
        if (PackageIdentity.IsPackaged || Environment.ProcessPath is not { } exe) return null;
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath);
            if (MatchesExecutable(key?.GetValue(RunValueName) as string, exe)) return true;
            return ReadTask() is { Enabled: true } task && MatchesExecutable(task.Command, exe);
        }
        catch (Exception ex)
        {
            Log.Error("Could not read startup state", ex);
            return null;
        }
    }

    public static bool Apply(bool enabled)
    {
        try
        {
            if (PackageIdentity.IsPackaged)
                return Task.Run(() => ApplyPackagedAsync(enabled)).GetAwaiter().GetResult();
            return UpdateDesktop(enabled, reconcile: false);
        }
        catch (Exception ex)
        {
            Log.Error("Failed to update launch-at-startup registration", ex);
            return false;
        }
    }

    public static void Reconcile(bool enabled)
    {
        if (!enabled || PackageIdentity.IsPackaged) return;
        try
        {
            if (!UpdateDesktop(true, reconcile: true))
                Log.Error("Failed to reconcile launch-at-startup registration", null);
        }
        catch (Exception ex) { Log.Error("Failed to reconcile startup", ex); }
    }

    private static bool UpdateDesktop(bool enabled, bool reconcile)
    {
        if (LaunchCommand is not { } command) return false;
        using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath);
        if (key is null) return false;
        var task = ReadTask();
        if (task is not null)
        {
            if (!enabled)
            {
                if (!RunSchtasks("/delete", out _, "/f")) return false;
            }
            else
            {
                // Preserve the installer's triggers and power settings, and respect
                // a task disabled externally unless the user checks the box again.
                if (!task.Value.Command.Equals(command.Trim('"'), StringComparison.OrdinalIgnoreCase) &&
                    !RunSchtasks("/change", out _, "/tr", command)) return false;
                if (!task.Value.Enabled && !reconcile && !RunSchtasks("/change", out _, "/enable")) return false;
            }
        }
        if (!enabled || task is not null)
            key.DeleteValue(RunValueName, throwOnMissingValue: false);
        else if (!string.Equals(key.GetValue(RunValueName) as string, command, StringComparison.OrdinalIgnoreCase))
            key.SetValue(RunValueName, command);
        return true;
    }

    // Windows.ApplicationModel.StartupTaskState (windows.applicationmodel.h)
    private enum StartupState { Disabled, DisabledByUser, Enabled, DisabledByPolicy, EnabledByPolicy }

    private static async Task<bool> ApplyPackagedAsync(bool enabled)
    {
        using var factory = NativeWinRt.Factory("Windows.ApplicationModel.StartupTask",
            "ee5b60bd-a148-41a7-b26e-e8b88a1e62f8"); // IStartupTaskStatics
        using var id = new NativeWinRt.HString("WinShotStartupTask");
        using var task = await NativeWinRt.ResultAsync(factory.Object(7, id.Value)); // GetAsync
        var state = task.Get<StartupState>(8); // IStartupTask.State
        if (state is StartupState.DisabledByUser or StartupState.DisabledByPolicy)
        {
            Log.Info($"Windows controls WinShot startup ({state}).");
            return false;
        }

        if (enabled)
        {
            if (state is StartupState.Enabled or StartupState.EnabledByPolicy) return true;
            using var request = task.Object(6); // RequestEnableAsync
            state = (StartupState)await NativeWinRt.StatusAsync(request);
            if (state is StartupState.Enabled or StartupState.EnabledByPolicy) return true;
        }
        else if (state != StartupState.EnabledByPolicy)
        {
            task.Call(7); // Disable
            state = task.Get<StartupState>(8);
            if (state == StartupState.Disabled) return true;
        }

        Log.Info($"Windows declined the startup change ({state}).");
        return false;
    }

    private static (string Command, bool Enabled)? ReadTask()
    {
        if (!RunSchtasks("/query", out string xml, "/xml")) return null;
        XElement root = XElement.Parse(xml);
        XNamespace ns = root.Name.Namespace;
        var action = root.Element(ns + "Actions")?.Element(ns + "Exec");
        return (action?.Element(ns + "Command")?.Value.Trim('"') ?? "",
            (bool?)root.Element(ns + "Settings")?.Element(ns + "Enabled") ?? true);
    }

    private static bool RunSchtasks(string operation, out string output, params string[] args)
    {
        output = "";
        var psi = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "schtasks.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            ArgumentList = { operation, "/tn", AutostartTaskName },
        };
        foreach (var arg in args) psi.ArgumentList.Add(arg);
        using var process = Process.Start(psi);
        if (process is null) return false;
        var stdout = process.StandardOutput.ReadToEndAsync();
        var stderr = process.StandardError.ReadToEndAsync();
        if (!process.WaitForExit(5000))
        {
            process.Kill();
            throw new TimeoutException("Task Scheduler did not respond.");
        }
        output = stdout.GetAwaiter().GetResult();
        stderr.GetAwaiter().GetResult();
        return process.ExitCode == 0;
    }
}
