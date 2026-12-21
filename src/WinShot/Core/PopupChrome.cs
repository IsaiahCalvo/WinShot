using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Core;

public static class PopupChrome
{
    /// <summary>Translucent light hairline shared by every dark popup card.</summary>
    public static readonly SD.Color Hairline = ThemePalette.BorderStrong;

    internal const int WindowCornerPreference = 33;
    internal const int Round = 2;

    internal static void AttachNativeCorners(WF.Control popup)
    {
        popup.HandleCreated += (_, _) => TryApplyNativeCorners(popup.Handle);
        if (popup.IsHandleCreated)
            TryApplyNativeCorners(popup.Handle);
    }

    internal static bool TryApplyNativeCorners(nint window)
    {
        if (window == 0 || !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
            return false;
        int preference = Round;
        return DwmSetWindowAttribute(window, WindowCornerPreference, ref preference, sizeof(int)) >= 0;
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint window, int attribute, ref int value, int size);

    internal static void DrawFace(SD.Graphics graphics, SD.Rectangle bounds, int radius, SD.Color color)
    {
        var state = graphics.Save();
        try
        {
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using var fill = new SD.SolidBrush(color);
            using var path = GdiPaths.RoundedRect(bounds, radius);
            graphics.FillPath(fill, path);
        }
        finally { graphics.Restore(state); }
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
