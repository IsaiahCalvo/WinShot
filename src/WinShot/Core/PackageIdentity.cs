using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace WinShot.Core;

internal static class PackageIdentity
{
    private const int NoPackage = 15700;
    private const int InsufficientBuffer = 122;
    private static readonly AsyncLocal<bool?> Override = new();
    private static readonly Lazy<string?> FullName = new(ReadFullName);

    internal static bool? PackagedOverrideForTests
    {
        get => Override.Value;
        set => Override.Value = value;
    }

    internal static bool IsPackaged => PackagedOverrideForTests ?? (PackageFullName is not null);
    internal static string? PackageFullName => FullName.Value;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetCurrentPackageFullName(ref uint length, StringBuilder? name);

    private static string? ReadFullName()
    {
        uint length = 0;
        int error = GetCurrentPackageFullName(ref length, null);
        if (error == NoPackage) return null;
        if (error is not (InsufficientBuffer or 0)) throw new Win32Exception(error);

        var name = new StringBuilder(checked((int)length));
        error = GetCurrentPackageFullName(ref length, name);
        if (error != 0) throw new Win32Exception(error);
        return name.ToString();
    }
}
