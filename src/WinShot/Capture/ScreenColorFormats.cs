using SD = System.Drawing;

namespace WinShot.Capture;

internal static class ScreenColorFormats
{
    internal static string Hex(SD.Color color) => $"#{color.R:X2}{color.G:X2}{color.B:X2}";

    internal static string Rgb(SD.Color color) => $"rgb({color.R}, {color.G}, {color.B})";

    internal static string Hsl(SD.Color color)
    {
        int hue = (int)Math.Round(color.GetHue(), MidpointRounding.AwayFromZero) % 360;
        int saturation = (int)Math.Round(color.GetSaturation() * 100, MidpointRounding.AwayFromZero);
        int lightness = (int)Math.Round(color.GetBrightness() * 100, MidpointRounding.AwayFromZero);
        return $"hsl({hue}, {saturation}%, {lightness}%)";
    }
}
