using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace WinShot.Core;

internal static class PackageIdentity
{
    private const int NoPackage = 15700;
    private const int InsufficientBuffer = 122;
    private static readonly AsyncLocal<bool?> Override = new();
    private static readonly Lazy<string?> FullName = new(ReadFullName);
    private static readonly Lazy<string?> FamilyName = new(() => ReadName(GetCurrentPackageFamilyName));

    internal static bool? PackagedOverrideForTests
    {
        get => Override.Value;
        set => Override.Value = value;
    }

    internal static bool IsPackaged => PackagedOverrideForTests ?? (PackageFullName is not null);
    internal static string? PackageFullName => FullName.Value;
    // A Store install can coexist with a portable install. Scope the local IPC
    // to the package family so they never forward previews or edits to each other.
    // The portable install's sparse Explorer package still targets the desktop tray.
    internal static string InstanceSuffix => FamilyName.Value is { } name &&
        !name.StartsWith("WinShot.Explorer_", StringComparison.OrdinalIgnoreCase) ? "." + name : "";

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetCurrentPackageFullName(ref uint length, StringBuilder? name);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetCurrentPackageFamilyName(ref uint length, StringBuilder? name);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetPackagePathByFullName(string fullName, ref uint length, StringBuilder? path);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int PackageFamilyNameFromFullName(string fullName, ref uint length, StringBuilder? name);

    internal static string? TrayApplicationId(string host)
    {
        if (InstanceSuffix is { Length: > 0 } suffix) return suffix[1..] + "!WinShot";

        // Explorer's COM surrogate can launch the editor outside its package.
        // Resolve the registered package from the actual install directory in that case.
        var folder = Path.GetDirectoryName(host)!;
        if (!File.Exists(Path.Combine(folder, "AppxManifest.xml"))) return null;
        string fullName = Path.GetFileName(folder);
        uint length = 0;
        if (GetPackagePathByFullName(fullName, ref length, null) != InsufficientBuffer) return null;
        var path = new StringBuilder(checked((int)length));
        if (GetPackagePathByFullName(fullName, ref length, path) != 0 ||
            !string.Equals(folder, path.ToString(), StringComparison.OrdinalIgnoreCase)) return null;
        length = 0;
        if (PackageFamilyNameFromFullName(fullName, ref length, null) != InsufficientBuffer) return null;
        var family = new StringBuilder(checked((int)length));
        return PackageFamilyNameFromFullName(fullName, ref length, family) == 0 ? family + "!WinShot" : null;
    }

    private delegate int GetPackageName(ref uint length, StringBuilder? name);

    private static string? ReadFullName() => ReadName(GetCurrentPackageFullName);

    private static string? ReadName(GetPackageName getName)
    {
        uint length = 0;
        int error = getName(ref length, null);
        if (error == NoPackage) return null;
        if (error is not (InsufficientBuffer or 0)) throw new Win32Exception(error);

        var name = new StringBuilder(checked((int)length));
        error = getName(ref length, name);
        if (error != 0) throw new Win32Exception(error);
        return name.ToString();
    }
}
