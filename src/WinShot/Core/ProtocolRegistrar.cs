using Microsoft.Win32;

namespace WinShot.Core;

/// <summary>
/// Registers the winshot:// URL protocol under HKCU (no elevation required).
/// The shell launches "WinShot.exe winshot://command"; CommandServer routes it.
/// </summary>
public static class ProtocolRegistrar
{
    private const string ClassesKeyPath = @"Software\Classes\winshot";

    /// <summary>Idempotent: re-registers only when the command no longer points at this exe.</summary>
    public static void EnsureRegistered()
    {
        if (PackageIdentity.IsPackaged) return; // The manifest owns shell registration.
        try
        {
            string? exe = Environment.ProcessPath;
            if (string.IsNullOrEmpty(exe))
            {
                Log.Error("Cannot register winshot:// protocol: process path is unknown");
                return;
            }

            string command = $"\"{exe}\" \"%1\"";

            // Fast path: already registered for this exe location.
            using (var existing = Registry.CurrentUser.OpenSubKey(ClassesKeyPath + @"\shell\open\command"))
            {
                if (existing?.GetValue(null) as string == command)
                    return;
            }

            using var root = Registry.CurrentUser.CreateSubKey(ClassesKeyPath);
            root.SetValue(null, "URL:WinShot Protocol");
            root.SetValue("URL Protocol", "");

            using (var icon = root.CreateSubKey("DefaultIcon"))
                icon.SetValue(null, $"\"{exe}\",0");

            using (var cmd = root.CreateSubKey(@"shell\open\command"))
                cmd.SetValue(null, command);

            Log.Info($"Registered winshot:// protocol handler -> {exe}");
        }
        catch (Exception ex)
        {
            Log.Error("Failed to register winshot:// protocol", ex);
        }
    }

    private const string OpenWithProgId = "WinShot.Image";

    public static void EnsureOpenWithRegistered()
    {
        if (PackageIdentity.IsPackaged) return; // The manifest owns shell registration.
        try
        {
            if (Environment.ProcessPath is not string exe) return;
            using var classes = Registry.CurrentUser.CreateSubKey(@"Software\Classes");
            if (RegisterFileHandlers(classes, exe))
                SHChangeNotify(0x08000000, 0, IntPtr.Zero, IntPtr.Zero); // SHCNE_ASSOCCHANGED
        }
        catch (Exception ex)
        {
            Log.Error("Failed to register WinShot file handlers", ex);
        }
    }

    [System.Runtime.InteropServices.DllImport("shell32.dll")]
    private static extern void SHChangeNotify(int eventId, uint flags, IntPtr first, IntPtr second);

    internal static bool RegisterFileHandlers(RegistryKey classes, string exe)
    {
        bool changed = false;
        string command = $"\"{exe}\" \"%1\"";
        string icon = $"\"{exe}\",0";
        const string app = @"Applications\WinShot.exe";

        // Repair each value independently, including upgrades with an unchanged ProgID.
        void Set(string path, string? name, string value)
        {
            using var key = classes.CreateSubKey(path);
            if (key.GetValue(name) as string == value) return;
            key.SetValue(name, value);
            changed = true;
        }

        Set(OpenWithProgId, null, "WinShot Image");
        Set(OpenWithProgId + @"\DefaultIcon", null, icon);
        Set(OpenWithProgId + @"\shell\open\command", null, command);
        Set(app, "FriendlyAppName", "WinShot");
        Set(app + @"\shell\open\command", null, command);

        foreach (string extension in CommandServer.EditableExtensions)
        {
            Set(app + @"\SupportedTypes", extension, "");
            using var key = classes.CreateSubKey(extension + @"\OpenWithProgids");
            if (key.GetValue(OpenWithProgId) is byte[] { Length: 0 } &&
                key.GetValueKind(OpenWithProgId) == RegistryValueKind.None) continue;
            key.SetValue(OpenWithProgId, Array.Empty<byte>(), RegistryValueKind.None);
            changed = true;
        }

        foreach (string type in new[] { "image", ".mp4", ".winshot" })
        {
            string verb = $@"SystemFileAssociations\{type}\shell\EditWithWinShot";
            Set(verb, null, "Edit with WinShot");
            Set(verb, "Icon", icon);
            Set(verb + @"\command", null, command);
        }
        return changed;
    }
}
