using System.IO;

namespace WinShot.Recording;

/// <summary>
/// What the export buttons say and when the trim-only path is on offer.
///
/// The editor always re-encoded, even when the only thing the user had done was move the trim
/// handles — so a lossless cut cost a full transcode and a generation of quality. Trimming
/// alone can be done with the source's own encoding, which is both faster and lossless, but
/// only when there is a trim to make; hence one place that decides.
/// </summary>
public static class VideoExportLabels
{
    /// <summary>Below this the handles have not really moved — a fraction of a frame is not an
    /// edit, and offering a "trim" that changes nothing would be a lie.</summary>
    public const double TrimEpsilonSeconds = 0.05;

    public static bool HasTrim(double startSeconds, double endSeconds, double durationSeconds)
    {
        if (!double.IsFinite(startSeconds) || !double.IsFinite(endSeconds) || durationSeconds <= 0)
            return false;
        return startSeconds > TrimEpsilonSeconds ||
               endSeconds < durationSeconds - TrimEpsilonSeconds;
    }

    /// <summary>The primary button stops promising a trim it is not making.</summary>
    public static string PrimaryLabel(bool hasTrim) => hasTrim ? "Trim & convert" : "Convert";

    public static string PrimaryHelp(bool hasTrim) => hasTrim
        ? "Trims and re-encodes the video at the chosen size and quality."
        : "Re-encodes the video at the chosen size and quality.";
}

/// <summary>Centered even-aligned aspect-ratio crop calculation for MP4 export (matches GifEditorWindow).</summary>
public readonly record struct VideoCropRect(int X, int Y, uint Width, uint Height, bool IsCropped)
{
    public static VideoCropRect Calculate(uint sourceWidth, uint sourceHeight, double? targetAspect)
    {
        uint srcW = Math.Max(2u, sourceWidth & ~1u);
        uint srcH = Math.Max(2u, sourceHeight & ~1u);
        if (targetAspect is not double aspect || !double.IsFinite(aspect) || aspect <= 0)
            return new VideoCropRect(0, 0, srcW, srcH, IsCropped: false);

        double current = srcW / (double)srcH;
        if (Math.Abs(current - aspect) < 0.005)
            return new VideoCropRect(0, 0, srcW, srcH, IsCropped: false);

        uint cropW = srcW;
        uint cropH = srcH;
        if (current > aspect)
            cropW = (uint)Math.Max(2, ((int)Math.Round(srcH * aspect)) & ~1);
        else
            cropH = (uint)Math.Max(2, ((int)Math.Round(srcW / aspect)) & ~1);

        cropW = Math.Min(srcW, Math.Max(2u, cropW));
        cropH = Math.Min(srcH, Math.Max(2u, cropH));
        int x = (int)((srcW - cropW) / 2);
        int y = (int)((srcH - cropH) / 2);
        bool cropped = cropW < srcW || cropH < srcH;
        return new VideoCropRect(x, y, cropW, cropH, IsCropped: cropped);
    }

    public static double? ParsePresetIndex(int index) => index switch
    {
        1 => 1.0,
        2 => 16.0 / 9.0,
        3 => 4.0 / 3.0,
        4 => 9.0 / 16.0,
        _ => null,
    };
}

/// <summary>Where an export lands.</summary>
public static class VideoExportDestination
{
    public const int BesideOriginal = 0;
    public const int SaveFolder = 1;
    public const int ChooseFolder = 2;
    public const int SaveAs = 3;

    /// <summary>
    /// The folder an export should be written to. Anything missing falls back to the source's
    /// own folder, which is guaranteed to exist because the file being edited is in it — an
    /// export must never fail because a save folder was moved.
    /// </summary>
    public static string Resolve(
        int destinationIndex,
        string sourcePath,
        string? saveFolder,
        string? chosenFolder,
        Func<string, bool> folderExists)
    {
        string beside = Path.GetDirectoryName(sourcePath) ?? "";
        string? wanted = destinationIndex switch
        {
            SaveFolder => saveFolder,
            ChooseFolder => chosenFolder,
            _ => beside,
        };

        return !string.IsNullOrWhiteSpace(wanted) && folderExists(wanted)
            ? wanted
            : beside;
    }

    /// <summary>
    /// The name to write under. Kept separate from the folder so "replace the original" can
    /// ask for the source's own name and get exactly it back.
    /// </summary>
    public static string EditedFileName(string sourcePath) =>
        $"{Path.GetFileNameWithoutExtension(sourcePath)} (edited){Path.GetExtension(sourcePath)}";
}
