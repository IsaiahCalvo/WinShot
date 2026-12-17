using WinShot.Core;
using WinShot.Recording;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

internal static class ScreenColorPreview
{
    internal static SD.Rectangle Bounds(SD.Size client, SD.Point pointer, double scale)
    {
        var size = LabelSize(client, scale, showDetails: false);
        int width = size.Width;
        int height = size.Height;
        int gap = RecordingMonitorDpi.Px(17, scale);
        var lens = ScreenColorZoom.Arrange(pointer, scale).Bounds;
        int rightOfLens = lens.Right + gap;
        int leftOfLens = lens.Left - gap - width;
        int left = rightOfLens + width <= client.Width ? rightOfLens : leftOfLens;
        int top = pointer.Y + gap + height <= client.Height ? pointer.Y + gap : pointer.Y - gap - height;
        if (left < 0)
        {
            left = pointer.X - width / 2;
            int stackGap = RecordingMonitorDpi.Px(8, scale);
            int spaceBelow = client.Height - lens.Bottom;
            top = spaceBelow >= stackGap + height || spaceBelow >= lens.Top
                ? lens.Bottom + stackGap
                : lens.Top - stackGap - height;
        }
        return new SD.Rectangle(Math.Clamp(left, 0, client.Width - width),
            Math.Clamp(top, 0, client.Height - height), width, height);
    }

    internal static SD.Size LabelSize(SD.Size client, double scale, bool showDetails) => new(
        Math.Min(client.Width, RecordingMonitorDpi.Px(119, scale)),
        Math.Min(client.Height, RecordingMonitorDpi.Px(showDetails ? 52 : 33, scale)));

    internal static void Draw(SD.Graphics graphics, SD.Size client, SD.Point pointer, SD.Color color, double scale)
        => DrawLabel(graphics, Bounds(client, pointer, scale), color, scale);

    internal static void DrawLabel(SD.Graphics graphics, SD.Rectangle bounds, SD.Color color, double scale,
        string? details = null)
    {
        if (bounds.Width <= 1 || bounds.Height <= 1)
            return;

        var state = graphics.Save();
        try
        {
            graphics.SmoothingMode = SD.Drawing2D.SmoothingMode.AntiAlias;
            bounds.Width--;
            bounds.Height--;
            using var path = GdiPaths.RoundedRect(bounds, RecordingMonitorDpi.Px(8, scale));
            using var background = new SD.SolidBrush(ThemePalette.WindowBg);
            using var border = new SD.Pen(ThemePalette.SurfaceHover);
            graphics.FillPath(background, path);
            graphics.DrawPath(border, path);

            int swatchSize = RecordingMonitorDpi.Px(22, scale);
            int padding = RecordingMonitorDpi.Px(6, scale);
            int detailsHeight = details is null ? 0 : RecordingMonitorDpi.Px(19, scale);
            var row = SD.Rectangle.FromLTRB(bounds.Left, bounds.Top + detailsHeight, bounds.Right, bounds.Bottom);
            const WF.TextFormatFlags textFlags = WF.TextFormatFlags.SingleLine | WF.TextFormatFlags.VerticalCenter |
                WF.TextFormatFlags.NoPadding | WF.TextFormatFlags.PreserveGraphicsClipping;
            if (details is not null)
            {
                using var detailFont = ThemePalette.UiFontPx(ThemePalette.PxForPt(ThemePalette.TextCaptionPt, scale));
                var header = SD.Rectangle.FromLTRB(bounds.Left + padding, bounds.Top + 2, bounds.Right - padding, row.Top);
                WF.TextRenderer.DrawText(graphics, details, detailFont, header, ThemePalette.TextSecondary,
                    textFlags | WF.TextFormatFlags.EndEllipsis);
            }
            var swatch = new SD.Rectangle(bounds.Left + padding,
                row.Top + (row.Height - swatchSize) / 2, swatchSize, swatchSize);
            using var swatchPath = GdiPaths.RoundedRect(swatch, RecordingMonitorDpi.Px(5, scale));
            using var fill = new SD.SolidBrush(SD.Color.FromArgb(color.R, color.G, color.B));
            graphics.FillPath(fill, swatchPath);
            graphics.DrawPath(border, swatchPath);

            var text = SD.Rectangle.FromLTRB(swatch.Right + padding, row.Top, bounds.Right, row.Bottom);
            using var font = ThemePalette.UiFontPx(ThemePalette.PxForPt(10, scale), SD.FontStyle.Bold);
            WF.TextRenderer.DrawText(graphics, ScreenColorFormats.Hex(color), font, text, ThemePalette.TextPrimary,
                textFlags);
        }
        finally
        {
            graphics.Restore(state);
        }
    }
}
