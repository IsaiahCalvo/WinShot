using System.Drawing.Drawing2D;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Core;

/// <summary>
/// One recipe for the app's rounded popup cards: the window Region and the painted
/// hairline border derive from the same corner radius, so the border follows the
/// curve instead of being clipped square at the corners (the old
/// DrawRectangle-over-CreateRoundRectRgn combo lost its border wherever the
/// region curved away).
/// </summary>
public static class PopupChrome
{
    /// <summary>Translucent light hairline shared by every dark popup card.</summary>
    public static readonly SD.Color Hairline = ThemePalette.BorderStrong;

    internal static void AttachEntrance(WF.Form popup)
    {
        if (!Motion.AnimationsEnabled())
            return;

        popup.Opacity = 0;
        IDisposable? entrance = null;
        popup.Shown += (_, _) => entrance = Motion.Run(Motion.EnterDurationMs, Motion.EaseOutCubic, amount =>
        {
            if (!popup.IsDisposed)
                popup.Opacity = amount;
        });
        popup.Disposed += (_, _) => entrance?.Dispose();
    }

    /// <summary>Rounds a popup's outline. Takes a Control, not a Form: the quick-actions
    /// context menu is a ToolStripDropDown and wants the same corners as the cards.</summary>
    public static void ApplyRegion(WF.Control popup, int cornerRadius)
    {
        if (popup.Width <= 0 || popup.Height <= 0)
            return;
        using var path = GdiPaths.RoundedRect(new SD.Rectangle(0, 0, popup.Width, popup.Height), cornerRadius);
        popup.Region?.Dispose();
        popup.Region = new SD.Region(path);
    }

    public static void DrawBorder(SD.Graphics g, SD.Size clientSize, int cornerRadius)
        => DrawBorder(g, clientSize, cornerRadius, Hairline);

    /// <summary>Anti-aliased 1px hairline that follows the rounded corner. Inset by half
    /// a pixel so the region edge doesn't shave the stroke.</summary>
    public static void DrawBorder(SD.Graphics g, SD.Size clientSize, int cornerRadius, SD.Color color)
    {
        if (clientSize.Width <= 1 || clientSize.Height <= 1)
            return;

        GraphicsState state = g.Save();
        try
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            using var pen = new SD.Pen(color, 1f);
            using var path = RoundedRectF(
                new SD.RectangleF(0.5f, 0.5f, clientSize.Width - 1f, clientSize.Height - 1f),
                Math.Max(0.5f, cornerRadius - 0.5f));
            g.DrawPath(pen, path);
        }
        finally { g.Restore(state); }
    }

    // GDI+ samples opposite arcs differently, particularly on very small pills.
    // Rasterize the 1px ring once at layout size and mirror identical coverage
    // into all four corners. The interior may be transparent or an opaque face.
    internal static SD.Bitmap RenderHairline(SD.Size size, float radius, SD.Color stroke, SD.Color? face = null)
    {
        int w = size.Width, h = size.Height;
        var frame = new SD.Bitmap(w, h, SD.Imaging.PixelFormat.Format32bppPArgb);
        SD.Color fill = face ?? SD.Color.Transparent;
        using (var g = SD.Graphics.FromImage(frame))
        using (var pen = new SD.Pen(stroke))
        {
            g.Clear(fill);
            g.DrawRectangle(pen, 0, 0, w - 1, h - 1);
        }
        SD.Color edge = frame.GetPixel(w / 2, 0);
        radius = Math.Min(radius, Math.Min(w, h) / 2f);
        for (int y = 0; y < (int)radius; y++)
        for (int x = 0; x < (int)radius; x++)
        {
            float dx = radius - x - 0.5f, dy = radius - y - 0.5f;
            float depth = radius - MathF.Sqrt(dx * dx + dy * dy);
            if (depth >= 1.5f) continue;
            float outer = Math.Clamp(depth + 0.5f, 0f, 1f);
            float inner = Math.Max(0f, depth - 0.5f);
            int Blend(int a, int b) => (int)MathF.Round(a + (b - a) * inner);
            var pixel = face.HasValue
                ? SD.Color.FromArgb((int)MathF.Round(255 * outer), Blend(edge.R, fill.R),
                    Blend(edge.G, fill.G), Blend(edge.B, fill.B))
                : SD.Color.FromArgb((int)MathF.Round(stroke.A * (outer - inner)), stroke);
            frame.SetPixel(x, y, pixel);
            frame.SetPixel(w - 1 - x, y, pixel);
            frame.SetPixel(x, h - 1 - y, pixel);
            frame.SetPixel(w - 1 - x, h - 1 - y, pixel);
        }
        return frame;
    }

    private static GraphicsPath RoundedRectF(SD.RectangleF bounds, float radius)
    {
        float d = Math.Max(1f, Math.Min(radius * 2f, Math.Min(bounds.Width, bounds.Height)));
        var path = new GraphicsPath();
        path.AddArc(bounds.Left, bounds.Top, d, d, 180, 90);
        path.AddArc(bounds.Right - d, bounds.Top, d, d, 270, 90);
        path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
        path.AddArc(bounds.Left, bounds.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }
}
