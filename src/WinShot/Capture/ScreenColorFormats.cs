using SD = System.Drawing;

namespace WinShot.Capture;

internal static class ScreenColorFormats
{
    internal static string Hex(SD.Color color) => $"#{color.R:X2}{color.G:X2}{color.B:X2}";

    internal static string Rgb(SD.Color color) => $"rgb({color.R}, {color.G}, {color.B})";

    internal static string Cmyk(SD.Color color)
    {
        int max = Math.Max(color.R, Math.Max(color.G, color.B));
        if (max == 0) return "cmyk(0%, 0%, 0%, 100%)";

        // Cancel the common 1/255 factor. Integer arithmetic gives exact
        // half-up rounding even for RGB8 values on a percentage boundary.
        static int Percent(int numerator, int denominator) =>
            (200 * numerator + denominator) / (2 * denominator);
        return FormattableString.Invariant(
            $"cmyk({Percent(max - color.R, max)}%, {Percent(max - color.G, max)}%, {Percent(max - color.B, max)}%, {Percent(255 - max, 255)}%)");
    }

    internal static string Hsl(SD.Color color)
    {
        int hue = (int)Math.Round(color.GetHue(), MidpointRounding.AwayFromZero) % 360;
        int saturation = (int)Math.Round(color.GetSaturation() * 100, MidpointRounding.AwayFromZero);
        int lightness = (int)Math.Round(color.GetBrightness() * 100, MidpointRounding.AwayFromZero);
        return $"hsl({hue}, {saturation}%, {lightness}%)";
    }
}
