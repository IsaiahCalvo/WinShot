using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Overlay;
using WinShot.Pin;
using WinShot.Scrolling;
using WinShot.Recording;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public sealed class RoundedCornersCleanlinessTests
{
    private static readonly SD.Color LightGray = SD.Color.FromArgb(230, 235, 242);
    private static readonly SD.Color DarkDesktop = SD.Color.FromArgb(24, 26, 32);
    private static readonly SD.Color SampleColor = SD.Color.FromArgb(219, 177, 133);
    private const BindingFlags PrivateInstance = BindingFlags.Instance | BindingFlags.NonPublic;

    [Theory]
    [InlineData(96)]
    [InlineData(120)]
    [InlineData(144)]
    [InlineData(192)]
    public void QuickAccessUsesSmoothCleanCornersInBothThemesAndHoverStates(int dpi) => Sta(() =>
    {
        var inputs = new[]
        {
            (QuickAccessOverlayTheme.Light, false), (QuickAccessOverlayTheme.Light, true),
            (QuickAccessOverlayTheme.Dark, false), (QuickAccessOverlayTheme.Dark, true),
        };
        var frames = new List<SD.Bitmap>();
        try
        {
            foreach (var (theme, hovered) in inputs)
            {
                using var card = FastQuickActionsWindow.CreateForTheme(SampleImage(), new SettingsService(), theme);
                _ = card.Handle;
                typeof(FastQuickActionsWindow).GetMethod("BuildLayout", PrivateInstance)!
                    .Invoke(card, [SampleImageForLayout(card), dpi]);
                typeof(FastQuickActionsWindow).GetField("_hoverAmount", PrivateInstance)!
                    .SetValue(card, hovered ? 1d : 0d);
                AssertNativeLayered(card);
                using var face = RenderFace(card);

                var frame = card.CopyLayeredSurface();
                frames.Add(frame);
                int radius = (int)typeof(FastQuickActionsWindow).GetField("_cornerRadius", PrivateInstance)!
                    .GetValue(card)!;
                AssertCorners(frame, radius);
                foreach (var desktop in new[] { SD.Color.White, LightGray, DarkDesktop })
                    AssertCornerComposite(frame, face, desktop, radius);
            }

            string? proofFolder = Environment.GetEnvironmentVariable("WINSHOT_CORNER_PROOF");
            if (!string.IsNullOrEmpty(proofFolder) && dpi is 96 or 144)
            {
                Directory.CreateDirectory(proofFolder);
                SaveProof(frames, LightGray, proofFolder, dpi, "light-gray");
                SaveProof(frames, DarkDesktop, proofFolder, dpi, "dark");
            }
        }
        finally
        {
            foreach (var frame in frames)
                frame.Dispose();
        }
    });

    [Fact]
    public void RoundedPinAndRecordingBarPresentPerPixelSurfaces() => Sta(() =>
    {
        var settings = new SettingsService();
        settings.Current.PinnedRoundedCorners = true;
        settings.Current.PinnedBorder = false;
        using var pin = new FastPinWindow(SampleImage(), settings);
        AssertNativeLayered(pin);
        using var pinSurface = pin.CopyLayeredSurface();
        AssertCorners(pinSurface, PinWindowGeometry.CornerRadius(pin.DeviceDpi));
        // Control-free pins draw a full-bleed image, even on the fractional edge.
        AssertCornerComposite(pinSurface, null, LightGray, PinWindowGeometry.CornerRadius(pin.DeviceDpi));

        using var bar = new FastRecordingControlBar(showTimer: false);
        bar.Opacity = 0.55;
        AssertNativeLayered(bar);
        using var barSurface = bar.CopyLayeredSurface();
        AssertCorners(barSurface, bar.Height / 2f);
        using var face = RenderFace(bar);
        AssertCornerComposite(barSurface, face, LightGray, bar.Height / 2f);
        Assert.Equal(1, ((WF.Form)bar).Opacity);
    });

    [Fact]
    public void ScrollHudAndPreviewKeepNativeCornersAndPaintCleanEdges() => Sta(() =>
    {
        var region = new SD.Rectangle(200, 200, 600, 400);
        using var bar = new ScrollControlsBar(region);
        using var preview = new ScrollPreviewPanel(region);
        foreach (WF.Form form in new WF.Form[] { bar, preview })
        {
            form.Show();
            Assert.Null(form.Region);
            Assert.Equal(0, GetWindowRgnBox(form.Handle, out _));
            Assert.NotEqual(0, GetWindowLong(form.Handle, -20) & LayeredCardForm.LayeredStyle);
            if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
            {
                Assert.Equal(0, DwmGetWindowAttribute(form.Handle, PopupChrome.WindowCornerPreference,
                    out int preference, sizeof(int)));
                Assert.Equal(PopupChrome.Round, preference);
            }
            using var pixels = new SD.Bitmap(form.Width, form.Height);
            form.DrawToBitmap(pixels, form.ClientRectangle);
            foreach (int x in new[] { 0, form.Width - 1 })
                foreach (int y in new[] { 0, form.Height - 1 })
                    Assert.Equal(ThemePalette.Elevated.ToArgb(), pixels.GetPixel(x, y).ToArgb());
        }
    });

    [Fact]
    public void ToastRetainsNativeControlsAndRequestsDwmRounding() => Sta(() =>
    {
        using var toast = new ToastWindow("Saved", "Screenshot saved", null, null);
        nint handle = toast.Handle;
        Assert.NotEmpty(toast.Controls);
        Assert.Null(toast.Region);
        Assert.Equal(0, GetWindowRgnBox(handle, out _));
        Assert.Equal(0, GetWindowLong(handle, -20) & LayeredCardForm.LayeredStyle);
        Assert.False(PopupChrome.TryApplyNativeCorners(0));
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
        {
            Assert.True(PopupChrome.TryApplyNativeCorners(handle));
            Assert.Equal(0, DwmGetWindowAttribute(handle, PopupChrome.WindowCornerPreference,
                out int preference, sizeof(int)));
            Assert.Equal(PopupChrome.Round, preference);
        }
        else
            Assert.False(PopupChrome.TryApplyNativeCorners(handle));
    });

    private static SD.Bitmap SampleImage()
    {
        var image = new SD.Bitmap(320, 200);
        using var graphics = SD.Graphics.FromImage(image);
        graphics.Clear(SampleColor);
        return image;
    }

    private static SD.Bitmap SampleImageForLayout(FastQuickActionsWindow card) =>
        (SD.Bitmap)typeof(FastQuickActionsWindow).GetField("_image", PrivateInstance)!.GetValue(card)!;

    private static SD.Bitmap RenderFace(WF.Form card)
    {
        var face = new SD.Bitmap(card.Width, card.Height, PixelFormat.Format32bppPArgb);
        using var graphics = SD.Graphics.FromImage(face);
        graphics.Clear(card.BackColor);
        using var args = new WF.PaintEventArgs(graphics, card.ClientRectangle);
        card.GetType().GetMethod("OnPaint", PrivateInstance)!.Invoke(card, [args]);
        return face;
    }

    private static void AssertNativeLayered(LayeredCardForm card)
    {
        nint handle = card.Handle;
        Assert.Empty(card.Controls);
        Assert.Null(card.Region);
        Assert.Equal(0, GetWindowRgnBox(handle, out _));
        Assert.Equal(LayeredCardForm.LayeredStyle, GetWindowLong(handle, -20) & (LayeredCardForm.LayeredStyle | 0x20));
        Assert.True(card.PresentCard(), "UpdateLayeredWindow did not present the card's DIB.");
    }

    private static void AssertCorners(SD.Bitmap image, float radius)
    {
        Assert.Equal(PixelFormat.Format32bppPArgb, image.PixelFormat);
        Assert.Equal(255, image.GetPixel(image.Width / 2, image.Height / 2).A);
        int partial = 0;
        int span = (int)Math.Ceiling(radius);
        for (int y = 0; y < span; y++)
        for (int x = 0; x < span; x++)
        {
            int alpha = image.GetPixel(x, y).A;
            Assert.Equal(alpha, image.GetPixel(image.Width - 1 - x, y).A);
            Assert.Equal(alpha, image.GetPixel(x, image.Height - 1 - y).A);
            Assert.Equal(alpha, image.GetPixel(image.Width - 1 - x, image.Height - 1 - y).A);
            if (x > 0) Assert.True(alpha >= image.GetPixel(x - 1, y).A);
            if (y > 0) Assert.True(alpha >= image.GetPixel(x, y - 1).A);
            if (alpha is > 0 and < 255) partial++;
        }
        Assert.True(partial >= 4, "Rounded edges must contain partially covered pixels.");
        Assert.Equal(0, image.GetPixel(0, 0).A);
    }

    private static void AssertCornerComposite(SD.Bitmap frame, SD.Bitmap? face, SD.Color desktop,
        float radius)
    {
        using var composite = Composite(frame, desktop);
        int borderSpan = (int)Math.Ceiling(radius);
        for (int y = 0; y < borderSpan; y++)
        for (int x = 0; x < borderSpan; x++)
        {
            double distance = Math.Sqrt(Math.Pow(Math.Max(0, radius - x - 0.5), 2) +
                Math.Pow(Math.Max(0, radius - y - 0.5), 2));
            double coverage = Math.Clamp(radius + 0.5 - distance, 0, 1);
            AssertPixel(x, y);
            AssertPixel(frame.Width - x - 1, y);
            AssertPixel(x, frame.Height - y - 1);
            AssertPixel(frame.Width - x - 1, frame.Height - y - 1);

            void AssertPixel(int px, int py)
            {
                SD.Color expectedFace = face?.GetPixel(px, py) ?? SampleColor;
                SD.Color pixel = composite.GetPixel(px, py);
                bool Matches(int actual, int background, int foreground) =>
                    Math.Abs(actual - (background * (1 - coverage) + foreground * coverage)) <= 3;
                Assert.True(Matches(pixel.R, desktop.R, expectedFace.R) &&
                    Matches(pixel.G, desktop.G, expectedFace.G) &&
                    Matches(pixel.B, desktop.B, expectedFace.B),
                    $"Corner ({px}, {py}) over {desktop.Name}: actual {pixel.Name}, alpha {frame.GetPixel(px, py).A}, " +
                    $"face {expectedFace.Name}, expected coverage {coverage:F3}.");
            }
        }
    }

    private static SD.Bitmap Composite(SD.Bitmap frame, SD.Color desktop)
    {
        var result = new SD.Bitmap(frame.Width, frame.Height, PixelFormat.Format24bppRgb);
        using var graphics = SD.Graphics.FromImage(result);
        graphics.Clear(desktop);
        graphics.DrawImageUnscaled(frame, 0, 0);
        return result;
    }

    private static void SaveProof(List<SD.Bitmap> frames, SD.Color desktop, string folder, int dpi, string name)
    {
        const int gap = 16;
        const int zoom = 4;
        int crop = dpi / 6;
        int w = frames[0].Width, h = frames[0].Height;
        int zoomTile = crop * 2 * zoom;
        using var full = new SD.Bitmap(w * 2 + gap * 3, h * 2 + gap * 3);
        using var corners = new SD.Bitmap(zoomTile * 2 + gap * 5, zoomTile * 2 + gap * 5);
        using var fullGraphics = SD.Graphics.FromImage(full);
        using var zoomGraphics = SD.Graphics.FromImage(corners);
        fullGraphics.Clear(desktop);
        zoomGraphics.Clear(desktop);
        zoomGraphics.InterpolationMode = InterpolationMode.NearestNeighbor;
        zoomGraphics.PixelOffsetMode = PixelOffsetMode.Half;

        for (int i = 0; i < frames.Count; i++)
        {
            using var flat = Composite(frames[i], desktop);
            fullGraphics.DrawImageUnscaled(flat, gap + (i % 2) * (w + gap), gap + (i / 2) * (h + gap));
            for (int corner = 0; corner < 4; corner++)
            {
                int col = corner % 2, row = corner / 2;
                var source = new SD.Rectangle(col * (w - crop), row * (h - crop), crop, crop);
                var dest = new SD.Rectangle(
                    gap + (i % 2) * (zoomTile + gap * 2) + col * (crop * zoom + gap),
                    gap + (i / 2) * (zoomTile + gap * 2) + row * (crop * zoom + gap),
                    crop * zoom, crop * zoom);
                zoomGraphics.DrawImage(flat, dest, source, SD.GraphicsUnit.Pixel);
            }
        }

        full.Save(Path.Combine(folder, $"quick-access-{dpi}dpi-{name}.png"), ImageFormat.Png);
        corners.Save(Path.Combine(folder, $"quick-access-{dpi}dpi-{name}-corners-4x.png"), ImageFormat.Png);
    }

    private static void Sta(Action action)
    {
        ExceptionDispatchInfo? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception exception) { failure = ExceptionDispatchInfo.Capture(exception); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(20)));
        failure?.Throw();
    }

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    private static extern int GetWindowLong(nint window, int index);

    [DllImport("user32.dll")]
    private static extern int GetWindowRgnBox(nint window, out SD.Rectangle bounds);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(nint window, int attribute, out int value, int size);
}
