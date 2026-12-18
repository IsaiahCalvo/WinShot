using System.IO;
using System.Text;

namespace WinShot.Core;

/// <summary>
/// The notices that legally have to travel with the binary. <c>THIRD_PARTY_NOTICES.md</c> and
/// the full licence texts are copied next to WinShot.exe by the build, so the installer
/// carries them and the About pane can show them offline.
/// </summary>
public static class ThirdPartyNotices
{
    public const string FileName = "THIRD_PARTY_NOTICES.md";

    /// <summary>Folder holding the WinShot and bundled runtime licenses.</summary>
    public static string LicensesDirectory => Path.Combine(AppContext.BaseDirectory, "licenses");

    public static string FilePath => Path.Combine(AppContext.BaseDirectory, FileName);

    /// <summary>Read the distributed notices for the About pane.</summary>
    public static string Read()
    {
        try
        {
            if (!File.Exists(FilePath))
            {
                return "The notices file did not ship with this build. " +
                       "It is in the repository at THIRD_PARTY_NOTICES.md.";
            }
            return File.ReadAllText(FilePath, Encoding.UTF8);
        }
        catch (Exception ex)
        {
            Log.Error("Third-party notices could not be read", ex);
            return "The notices file could not be read. The details are in the log.";
        }
    }
}
