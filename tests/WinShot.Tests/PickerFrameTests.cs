using System.Diagnostics;
using System.IO;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public class PickerFrameTests
{
    [Fact]
    public void ReusesTheDrawingSurfaceAndPresentsChangingFramesOnTheHiddenDesktop()
    {
        Exception? failure = null;
        var worker = new Thread(() =>
        {
            try { Verify(); }
            catch (Exception ex) { failure = ex; }
        });
        worker.SetApartmentState(ApartmentState.STA);
        worker.Start();
        worker.Join();
        if (failure is not null)
            ExceptionDispatchInfo.Capture(failure).Throw();
    }

    private static void Verify()
    {
        // This HWND is never shown. Bounds and paints are exercised without moving the pointer.
        var window = new WF.NativeWindow();
        window.CreateHandle(new WF.CreateParams { ExStyle = 0x80000, Width = 1, Height = 1 });
        try
        {
            using var frame = new AlphaOverlayWindow.ReusableFrame();
            var large = new SD.Size(240, 96);
            var small = new SD.Size(180, 70);
            var graphics = frame.Begin(large);
            Assert.NotNull(graphics);
            Assert.Same(graphics, frame.Begin(small));
            Assert.True(frame.Present(window.Handle, small, new SD.Point(20, 30)));
            Assert.True(GetWindowRect(window.Handle, out var rect));
            Assert.Equal(180, rect.Right - rect.Left);
            Assert.Equal(70, rect.Bottom - rect.Top);

            // Both cases paint the same changing colors before submitting a window frame.
            // Timing is diagnostic. The assertions concern correctness and allocations.
            Measure(false, 24);
            Measure(true, 24);
            var old = Measure(false, 180);
            var current = Measure(true, 180);
            Assert.True(current.Bytes < old.Bytes, $"old {old.Bytes}, current {current.Bytes}");
            if (Environment.GetEnvironmentVariable("WINSHOT_PICKER_FRAME_BENCH") is { Length: > 0 } path)
                File.WriteAllText(path, FormattableString.Invariant(
                    $"180 hidden submissions per path, alternating frame sizes and different colors\nOld preview: {old.Milliseconds:F3} ms, {old.Bytes} managed bytes\nReusable preview: {current.Milliseconds:F3} ms, {current.Bytes} managed bytes\n"));

            (double Milliseconds, long Bytes) Measure(bool reuse, int count)
            {
                long bytes = GC.GetAllocatedBytesForCurrentThread();
                long start = Stopwatch.GetTimestamp();
                for (int i = 0; i < count; i++)
                {
                    var size = i % 2 == 0 ? small : large;
                    var bounds = new SD.Rectangle(6, 5, 119, 33);
                    var color = SD.Color.FromArgb(i, 160, 90);
                    if (reuse)
                    {
                        ScreenColorPreview.DrawLabel(frame.Begin(size)!, bounds, color, 1);
                        Assert.True(frame.Present(window.Handle, size, SD.Point.Empty));
                    }
                    else
                    {
                        using var bitmap = new SD.Bitmap(size.Width, size.Height, SD.Imaging.PixelFormat.Format32bppPArgb);
                        using (var surface = SD.Graphics.FromImage(bitmap))
                            ScreenColorPreview.DrawLabel(surface, bounds, color, 1);
                        Assert.True(AlphaOverlayWindow.PresentFrame(window.Handle, bitmap, SD.Point.Empty));
                    }
                }
                return (Stopwatch.GetElapsedTime(start).TotalMilliseconds, GC.GetAllocatedBytesForCurrentThread() - bytes);
            }
        }
        finally { window.DestroyHandle(); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowRect { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(nint window, out WindowRect rect);
}
