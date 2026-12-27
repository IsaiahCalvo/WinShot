using System.Globalization;
using System.IO;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Capture;

internal sealed class ScreenColorHistory(string? filePath = null)
{
    private const int Limit = 8;
    private readonly string _path = filePath ?? Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "WinShot", "recent-screen-colors.txt");
    private List<SD.Color>? _colors;
    private bool _pendingSave;

    internal IReadOnlyList<SD.Color> Recent => _colors ??= Load();

    internal IReadOnlyList<SD.Color> Remember(SD.Color color, bool save = true)
    {
        var colors = _colors ??= Load();
        if (colors.Count == 0 || colors[0].ToArgb() != color.ToArgb())
        {
            colors.RemoveAll(entry => entry.ToArgb() == color.ToArgb());
            colors.Insert(0, color);
            if (colors.Count > Limit)
                colors.RemoveAt(Limit);
            _pendingSave = true;
        }
        if (save)
            SavePending();
        return colors;
    }

    internal void SavePending()
    {
        if (!_pendingSave || _colors is not { } colors)
            return;

        try
        {
            string temporaryPath = _path + ".tmp";
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            File.WriteAllLines(temporaryPath, colors.Select(ScreenColorFormats.Hex));
            File.Move(temporaryPath, _path, overwrite: true);
            _pendingSave = false;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Error("Could not save recent screen colors", ex);
        }

    }

    private List<SD.Color> Load()
    {
        var colors = new List<SD.Color>(Limit);
        try
        {
            foreach (string line in File.ReadLines(_path))
            {
                if (line.Length != 7 || line[0] != '#' ||
                    !int.TryParse(line.AsSpan(1), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out int rgb))
                    continue;

                var color = SD.Color.FromArgb(unchecked((int)0xFF000000) | rgb);
                if (colors.Contains(color))
                    continue;
                colors.Add(color);
                if (colors.Count == Limit)
                    break;
            }
        }
        catch (FileNotFoundException) { }
        catch (DirectoryNotFoundException) { }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Error("Could not load recent screen colors", ex);
        }
        return colors;
    }
}
