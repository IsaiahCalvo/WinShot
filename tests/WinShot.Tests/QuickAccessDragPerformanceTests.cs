using System.Diagnostics;
using System.Drawing.Imaging;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using WinShot.Core;
using WinShot.Overlay;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public class QuickAccessDragPerformanceTests(ITestOutputHelper output)
{
    [Fact]
    public void WarmedCardStartupAndFiveMoreCaptures() => Sta(() =>
    {
        var settings = new SettingsService();
        settings.Current.OverlayAutoClose = false;
        settings.Current.OverlayMoveToActiveScreen = false;
        FastQuickActionsWindow.Warm(settings);
        // Allow the same idle replenishment the tray dispatcher runs between captures.
        var dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        var totals = new double[6];
        SD.Bitmap[]? icons = null;
        for (int i = 0; i < totals.Length; i++)
        {
            using var image = i % 2 == 0 ? Capture(3840, 2160, PixelFormat.Format32bppRgb) : Capture(1920, 1080);
            dispatcher.Invoke(() => { }, System.Windows.Threading.DispatcherPriority.SystemIdle);
            var spare = Assert.IsType<FastQuickActionsWindow>(typeof(FastQuickActionsWindow)
                .GetField("_spare", BindingFlags.NonPublic | BindingFlags.Static)!.GetValue(null));
            Assert.Null(spare.Region);
            Assert.Equal(0, GetWindowRgnBox(spare.Handle, out _));
            using var parkedFrame = spare.CopyLayeredSurface();
            Assert.Equal(0, parkedFrame.GetPixel(spare.Width / 2, spare.Height / 2).A);

            Assert.True(spare.IsHandleCreated);
            var preview = Field<DragPreview>(spare, "_dragPreview");
            var firstButton = Field<System.Collections.IList>(spare, "_buttons")[0];
            var history = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
            var sw = Stopwatch.StartNew();
            using var card = FastQuickActionsWindow.CreateWithDeferredImageRelease(image, settings, history.Task, Task.CompletedTask);
            double created = sw.Elapsed.TotalMilliseconds;
            card.Show();
            totals[i] = sw.Elapsed.TotalMilliseconds;
            card.Update();
            output.WriteLine($"{image.Width}px {card.DeviceDpi} dpi create {created:F2} show {totals[i]-created:F2} total {totals[i]:F2} through paint {sw.Elapsed.TotalMilliseconds:F2} ms");
            Assert.Same(spare, card);
            Assert.True(card.Visible && IsWindowVisible(card.Handle));
            Assert.Equal(0, GetWindowRgnBox(card.Handle, out _));
            Assert.Null(card.Region);
            using var liveFrame = card.CopyLayeredSurface();
            Assert.Equal(255, liveFrame.GetPixel(card.Width / 2, card.Height / 2).A);
            Assert.Equal(0, liveFrame.GetPixel(0, 0).A);
            Assert.Same(preview, Field<DragPreview>(card, "_dragPreview"));
            Assert.Same(firstButton, Field<System.Collections.IList>(card, "_buttons")[0]);
            Assert.True(Field<bool>(card, "_dragPrepared"));
            Assert.Equal(0x80, GetWindowLong(card.Handle, -20) & 0x40080);
            Assert.True(Field<SD.Rectangle>(card, "_placedWorkingArea").Contains(card.Bounds));
            var buttons = Field<System.Collections.IEnumerable>(card, "_buttons").Cast<object>();
            var glyphs = buttons.Where(b => (string?)b.GetType().GetProperty("AccessibleName")!.GetValue(b) != "Copy")
                .Select(b => Assert.IsType<SD.Bitmap>(b.GetType().GetProperty("Icon")!.GetValue(b))).ToArray();
            Assert.Equal(4, glyphs.Length);
            Assert.Equal(MorphIcon.QuickCopy, Field<MorphIconAnimator>(card, "_copyIcon").Icon);
            icons ??= glyphs;
            for (int k = 0; k < icons.Length; k++) Assert.Same(icons[k], glyphs[k]);
            var ghost = Field<DragPreview>(card, "_dragPreview");
            Assert.False(IsWindowVisible(ghost.Handle));
            Assert.Equal(card.DeviceDpi, Field<int>(card, "_dpi"));
            history.SetResult(null);
            card.CloseWithoutMotion();
        }
        dispatcher.InvokeShutdown();
        Assert.True(totals[0] < 15, $"First 4K card took {totals[0]:F2} ms");
        var median = totals.Skip(1).Order().ElementAt(2);
        Assert.True(median < 12, $"Repeat median took {median:F2} ms");
    }, timeoutSeconds: 45);

    [Theory]
    [InlineData(PixelFormat.Format32bppRgb)]
    [InlineData(PixelFormat.Format32bppPArgb)]
    [InlineData(PixelFormat.Format32bppArgb)]
    public void FirstFramePreservesDesktopColorsAndAlpha(PixelFormat format) => Sta(() =>
    {
        using var image = new SD.Bitmap(640, 400, format);
        int alpha = format == PixelFormat.Format32bppRgb ? 255 : 128;
        var rect = new SD.Rectangle(SD.Point.Empty, image.Size);
        var data = image.LockBits(rect, ImageLockMode.WriteOnly, format);
        try
        {
            // Set the reserved byte to zero, as a desktop blit can do.
            int pixel = format switch
            {
                PixelFormat.Format32bppRgb => 0x00C04020,
                PixelFormat.Format32bppPArgb => unchecked((int)0x80602010),
                _ => unchecked((int)0x80C04020)
            };
            var row = Enumerable.Repeat(pixel, rect.Width).ToArray();
            for (int y = 0; y < rect.Height; y++)
                Marshal.Copy(row, 0, data.Scan0 + y * data.Stride, row.Length);
        }
        finally { image.UnlockBits(data); }
        using var card = new FastQuickActionsWindow(image, new SettingsService());
        var bitmap = Field<SD.Bitmap>(card, "_preview");
        var actual = bitmap.GetPixel(bitmap.Width / 2, bitmap.Height / 2);
        Assert.Equal(alpha, actual.A);
        Assert.InRange((int)actual.R, 190, 194);
        Assert.InRange((int)actual.G, 62, 66);
        Assert.InRange((int)actual.B, 30, 34);
    });

    private static SD.Bitmap Capture(int width, int height, PixelFormat format = PixelFormat.Format32bppArgb)
    {
        var image = new SD.Bitmap(width, height, format);
        using (var g = SD.Graphics.FromImage(image))
        {
            using var brush = new SD.Drawing2D.LinearGradientBrush(new SD.Rectangle(0, 0, width, height),
                SD.Color.MidnightBlue, SD.Color.AliceBlue, 35f);
            g.FillRectangle(brush, 0, 0, width, height);
            for (int y = 20; y < height; y += 34)
                for (int x = 20; x < width; x += 360)
                    g.DrawString($"WinShot preview {x} x {y}", SD.SystemFonts.MessageBoxFont!, SD.Brushes.Black, x, y);
        }
        image.SetPixel(0, 0, SD.Color.FromArgb(224, 128, 24, 72));
        return image;
    }

    [Theory]
    [InlineData(1920, 1080)]
    [InlineData(3840, 2160)]
    public void Png(int width, int height)
    {
        using var source = Capture(width, height);
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        try
        {
            using var warm = new SD.Bitmap(32, 32);
            ImageSaver.SaveFastPng(warm, path);
            var sw = Stopwatch.StartNew();
            source.Save(path, ImageFormat.Png);
            double gdi = sw.Elapsed.TotalMilliseconds;
            sw.Restart();
            ImageSaver.SaveFastPng(source, path);
            double fast = sw.Elapsed.TotalMilliseconds;
            output.WriteLine($"{width} GDI {gdi:F2} ms fast {fast:F2} ms");
            Assert.True(fast < 1000, $"PNG took {fast:F2} ms");
            using var decoded = new SD.Bitmap(path);
            Assert.Equal(ImageFormat.Png.Guid, decoded.RawFormat.Guid);
            Assert.Equal(source.Size, decoded.Size);
            for (int y = 0; y < height; y += 31)
                for (int x = 0; x < width; x += 37)
                    Assert.Equal(source.GetPixel(x, y), decoded.GetPixel(x, y));
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void ReadyBeforeHistoryOrBlurFinishes() => Sta(() =>
    {
        var settings = new SettingsService();
        settings.Current.OverlayAutoClose = false;
        settings.Current.HistoryEnabled = true;
        using var source = Capture(3840, 2160);
        // Exclude one-time WinForms startup in the test host. No ghost is prepared.
        using (var small = new SD.Bitmap(64, 32))
        using (var warm = new FastQuickActionsWindow(small, settings)) { }

        var history = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var render = new TaskCompletionSource();
        var field = typeof(FastQuickActionsWindow).GetField("_previewTask", BindingFlags.NonPublic | BindingFlags.Instance)!;
        var sw = Stopwatch.StartNew();
        using var card = new FastQuickActionsWindow(source, settings, historyPathTask: history.Task);
        field.SetValue(card, render.Task);
        card.PrepareDragGhost();
        double creation = sw.Elapsed.TotalMilliseconds;
        var ghost = card.ShowDragGhost();
        double paint = sw.Elapsed.TotalMilliseconds;
        using var data = card.CreateDeferredDragData();
        double ready = sw.Elapsed.TotalMilliseconds;
        output.WriteLine($"4K card {creation:F2} ms, ghost {paint-creation:F2} ms, payload {ready-paint:F2} ms, total {ready:F2} ms");
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        try
        {
            Assert.NotNull(ghost);
            Assert.True(IsWindowVisible(ghost.Handle));
            ghost.Hide();
            var file = Format(15);
            var bitmap = Format(2);
            Assert.Equal(0, data.QueryGetData(ref file));
            Assert.Equal(0, data.QueryGetData(ref bitmap));
            var formats = data.EnumFormatEtc(DATADIR.DATADIR_GET);
            var entry = new FORMATETC[1];
            var advertised = new List<short>();
            while (formats.Next(1, entry, new int[1]) == 0) advertised.Add(entry[0].cfFormat);
            Assert.Contains((short)15, advertised);
            Assert.Contains((short)2, advertised);
            Assert.False(history.Task.IsCompleted);
            Assert.False(render.Task.IsCompleted);
            ImageSaver.SaveFastPng(source, path);
            history.SetResult(path);
            Assert.Equal(path, FileFrom(data));
            sw.Restart();
            Assert.Equal(path, FileFrom(data));
            output.WriteLine($"Ready HDROP {sw.Elapsed.TotalMilliseconds:F2} ms");
            Assert.True(ready < 50, $"Drag ready in {ready:F2} ms");
        }
        finally
        {
            history.TrySetResult(path);
            render.TrySetResult();
            File.Delete(path);
        }
    });

    [Fact]
    public void FileDropHasCompletePngWhileLargeHistoryPruneIsBlocked() => Sta(() =>
    {
        string dir = Directory.CreateTempSubdirectory("WinShotDrag-").FullName;
        using var scanning = new ManualResetEventSlim();
        using var allowScan = new ManualResetEventSlim();
        int lookups = 0;
        var settings = new SettingsService();
        settings.Current.HistoryEnabled = true;
        settings.Current.HistoryLimit = 253;
        settings.Current.HistoryRetentionDays = 7;
        var history = new HistoryService(settings, () =>
        {
            if (Interlocked.Increment(ref lookups) == 2)
            {
                scanning.Set();
                allowScan.Wait(TimeSpan.FromSeconds(5));
            }
            return dir;
        });
        try
        {
            using var tiny = new SD.Bitmap(2, 2);
            using var stream = new MemoryStream();
            tiny.Save(stream, ImageFormat.Png);
            byte[] png = stream.ToArray();
            DateTime now = DateTime.Now;
            for (int i = 0; i < 256; i++)
            {
                DateTime time = now.AddDays(i < 250 ? -1 : -10).AddSeconds(-i);
                File.WriteAllBytes(Path.Combine(dir, $"{time:yyyyMMdd-HHmmss-fff}.png"), png);
            }

            using var image = Capture(1920, 1080);
            var path = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
            using var card = new FastQuickActionsWindow(image, settings, historyPathTask: path.Task);
            using var data = card.CreateDeferredDragData();
            var sw = Stopwatch.StartNew();
            using var copy = CaptureService.CloneBitmap(image);
            string saved = Assert.IsType<string>(history.AddFast(copy));
            path.SetResult(saved);
            double written = sw.Elapsed.TotalMilliseconds;
            Assert.Equal(saved, FileFrom(data));
            double dropped = sw.Elapsed.TotalMilliseconds;
            output.WriteLine($"256 history PNGs, 1080p clone + save {written:F2} ms, through HDROP {dropped:F2} ms");
            Assert.True(dropped < 1000, $"HDROP took {dropped:F2} ms");
            Assert.True(scanning.Wait(TimeSpan.FromSeconds(2)));
            Assert.Equal(257, Directory.GetFiles(dir).Length);
            using (var actual = new SD.Bitmap(saved))
            {
                Assert.Equal(image.Size, actual.Size);
                Assert.Equal(image.GetPixel(0, 0), actual.GetPixel(0, 0));
            }
            allowScan.Set();
            var kept = history.GetItems();
            Assert.Equal(251, kept.Count);
            Assert.Equal(saved, kept[0]);
        }
        finally
        {
            allowScan.Set();
            Directory.Delete(dir, recursive: true);
        }
    });

    [Fact]
    public void MouseDownPreparesHiddenCaptureAndShowOnlyPositionsIt() => Sta(() =>
    {
        using var source = new SD.Bitmap(480, 270);
        using (var g = SD.Graphics.FromImage(source))
        {
            g.Clear(SD.Color.Crimson);
            g.FillRectangle(SD.Brushes.RoyalBlue, 240, 0, 240, 270);
        }
        using var card = new FastQuickActionsWindow(source, new SettingsService(),
            historyPath: typeof(QuickAccessDragPerformanceTests).Assembly.Location);
        _ = card.Handle;
        Assert.Null(Field<DragPreview?>(card, "_dragPreview"));
        Mouse(card, "OnMouseDown");
        var ghost = Field<DragPreview>(card, "_dragPreview");
        Assert.True(Field<bool>(card, "_dragPrepared"));
        Assert.False(IsWindowVisible(ghost.Handle));

        // Read the premultiplied DIB selected into UpdateLayeredWindow's source DC.
        var frame = Field<AlphaOverlayWindow.ReusableFrame>(ghost, "_frame");
        var pixels = Field<SD.Bitmap>(frame, "_bitmap");
        CheckColor(pixels.GetPixel(pixels.Width / 4, pixels.Height / 2), SD.Color.Crimson);
        CheckColor(pixels.GetPixel(pixels.Width * 3 / 4, pixels.Height / 2), SD.Color.RoyalBlue);

        double[] samples = new double[9];
        for (int i = 0; i < samples.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            var shown = card.ShowDragGhost();
            samples[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            Assert.Same(ghost, shown);
            Assert.True(IsWindowVisible(ghost.Handle));
            ghost.Hide();
        }
        double median = samples.Order().ElementAt(samples.Length / 2);
        output.WriteLine($"Prepared show first {samples[0]:F3} ms, median {median:F3} ms");
        // On an interactive desktop, DWM can add several milliseconds to SetWindowPos(SWP_SHOWWINDOW).
        Assert.True(median < 16, $"Prepared show median {median:F3} ms");

        // A high-resolution render can finish between the press and first move.
        var replacement = new SD.Bitmap(pixels.Width, pixels.Height);
        using (var g = SD.Graphics.FromImage(replacement)) g.Clear(SD.Color.LimeGreen);
        typeof(FastQuickActionsWindow).GetMethod("InstallPreviewBitmaps", PrivateInstance)!
            .Invoke(card, [replacement, replacement]);
        Assert.False(IsWindowVisible(ghost.Handle));
        Assert.Same(ghost, card.ShowDragGhost());
        CheckColor(pixels.GetPixel(pixels.Width / 2, pixels.Height / 2), SD.Color.LimeGreen);
        ghost.Hide();
    });

    private static void CheckColor(SD.Color actual, SD.Color expected)
    {
        Assert.InRange(actual.A, 200, 254);
        Assert.InRange(Math.Abs(actual.R - expected.R), 0, 15);
        Assert.InRange(Math.Abs(actual.G - expected.G), 0, 15);
        Assert.InRange(Math.Abs(actual.B - expected.B), 0, 15);
    }

    [Fact]
    public void OleDimsCardThenRestoresItOnCancelWhileHistoryIsPending() => Sta(() =>
    {
        var history = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var source = new SD.Bitmap(480, 270);
        using (var g = SD.Graphics.FromImage(source)) g.Clear(SD.Color.White);
        using var card = new FastQuickActionsWindow(source, new SettingsService(), historyPathTask: history.Task);
        _ = card.Handle;
        // Exercise the center Copy button at full hover. Its fill must disappear
        // during the drag and return after cancellation.
        var idle = PaintCenter(card);
        typeof(FastQuickActionsWindow).GetField("_hovering", PrivateInstance)!.SetValue(card, true);
        typeof(FastQuickActionsWindow).GetField("_hoverAmount", PrivateInstance)!.SetValue(card, 1d);
        card.Opacity = 0.87;
        var before = PaintCenter(card);
        Mouse(card, "OnMouseDown");
        var ghost = Field<DragPreview>(card, "_dragPreview");
        SD.Color? during = null;
        double opacity = 0;
        bool dragging = false, visible = false;
        var sw = new Stopwatch();
        double? entered = null;
        card.QueryContinueDrag += (_, e) =>
        {
            e.Action = WF.DragAction.Cancel;
            entered = sw.Elapsed.TotalMilliseconds;
            dragging = Field<bool>(card, "_dragging");
            visible = IsWindowVisible(ghost.Handle);
            opacity = card.Opacity;
            during = PaintCenter(card);
        };
        try
        {
            WF.Application.OleRequired();
            // OLE waits for input before QueryContinueDrag. Queue a move only
            // on our own hidden HWND, without changing the user's cursor.
            Assert.True(PostMessage(card.Handle, 0x0200, 0, 0));
            sw.Start();
            Mouse(card, "OnMouseMove", WF.SystemInformation.DragSize.Width);
            Assert.NotNull(entered);
            output.WriteLine($"OLE first callback {entered:F2} ms");
            Assert.False(history.Task.IsCompleted);
            Assert.True(dragging && visible);
            Assert.NotNull(during);
            Assert.NotEqual(idle, before);
            Assert.InRange(idle.R - during.Value.R, 45, 50);
            Assert.Equal(0.35, opacity, 2);
            Assert.Equal(0.87, card.Opacity, 2);
            Assert.Null(Field<Delegate?>(card, "_dragMouseProc"));
            Assert.False(Field<bool>(card, "_dragging"));
            Assert.False(IsWindowVisible(ghost.Handle));
            Assert.Equal(before, PaintCenter(card));
        }
        finally
        {
            ghost.Hide();
            history.TrySetResult(typeof(QuickAccessDragPerformanceTests).Assembly.Location);
        }
    });

    private const BindingFlags PrivateInstance = BindingFlags.NonPublic | BindingFlags.Instance;
    private static T Field<T>(object instance, string name) =>
        (T)instance.GetType().GetField(name, PrivateInstance)!.GetValue(instance)!;

    private static void Mouse(FastQuickActionsWindow card, string method, int dx = 0)
    {
        var args = new WF.MouseEventArgs(WF.MouseButtons.Left, 1,
            card.ClientSize.Width / 2 + dx, card.ClientSize.Height / 2, 0);
        typeof(WF.Control).GetMethod(method, PrivateInstance)!.Invoke(card, [args]);
    }

    private static SD.Color PaintCenter(FastQuickActionsWindow card)
    {
        using var bitmap = new SD.Bitmap(card.ClientSize.Width, card.ClientSize.Height);
        using var graphics = SD.Graphics.FromImage(bitmap);
        using var args = new WF.PaintEventArgs(graphics, card.ClientRectangle);
        typeof(FastQuickActionsWindow).GetMethod("OnPaint", PrivateInstance)!.Invoke(card, [args]);
        return bitmap.GetPixel(bitmap.Width / 2, bitmap.Height / 2);
    }

    [Fact]
    public void LiveOleDropFromCornerTracksEveryMoveAndDeliversCapture() => Sta(() =>
    {
        WF.Application.OleRequired();
        var area = WF.Screen.PrimaryScreen!.WorkingArea;
        using var box = new WF.Form
        {
            StartPosition = WF.FormStartPosition.Manual, FormBorderStyle = WF.FormBorderStyle.None,
            Bounds = new SD.Rectangle(area.Left + 100, area.Top + 100, 400, 300),
            AllowDrop = true, TopMost = true, ShowInTaskbar = false
        };
        var settings = new SettingsService();
        settings.Current.OverlayAutoClose = false;
        settings.Current.OverlayCloseAfterDragging = false;
        settings.Current.OverlayMoveToActiveScreen = false;
        var history = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        using var source = new SD.Bitmap(480, 270);
        using (var g = SD.Graphics.FromImage(source))
        {
            g.Clear(SD.Color.Crimson);
            g.FillRectangle(SD.Brushes.RoyalBlue, 240, 0, 240, 270);
        }
        using var expected = (SD.Bitmap)source.Clone();
        FastQuickActionsWindow.Warm(settings);
        using var card = FastQuickActionsWindow.CreateWithDeferredImageRelease(source, settings, history.Task, Task.CompletedTask);
        box.Show();
        card.Show();
        Assert.True(Field<bool>(card, "_dragPrepared"));
        var preparedGhost = Field<DragPreview>(card, "_dragPreview");
        card.Location = new SD.Point(area.Right - card.Width, area.Bottom - card.Height);
        card.Opacity = 0.91;
        card.Update();
        var down = new SD.Point(card.Width - 20, card.Height - 20);
        var move = new SD.Point(down.X - WF.SystemInformation.DragSize.Width, down.Y);
        var start = card.PointToScreen(move);
        var end = new SD.Point(box.Left + 100, box.Top + 100);
        const int steps = 24;
        SD.Point At(int i) => new(start.X + (end.X - start.X) * i / steps, start.Y + (end.Y - start.Y) * i / steps);

        // Post only to this STA's HWND. On a non-input desktop the OLE loop
        // reads MSG.pt and the preview uses GetMessagePos. Neither needs SendInput.
        static nint Pack(SD.Point p) => (p.X & 65535) | (p.Y << 16);
        void Queue(int i) => Assert.True(PostMessage(card.Handle, i == steps ? 0x202u : 0x200u,
            i == steps ? 0 : 1, Pack(At(i))));
        var keys = new byte[256];
        Assert.True(GetKeyboardState(keys));
        var sw = new Stopwatch();
        int entered = 0, over = 0, dropped = 0, samples = 0;
        double first = 0, dropMs = 0;
        Exception? failure = null;
        void Accept(WF.DragEventArgs e)
        {
            try
            {
                Assert.True(box.Bounds.Contains(e.X, e.Y));
                Assert.NotNull(e.Data);
                Assert.True(e.Data.GetDataPresent(WF.DataFormats.FileDrop, false));
                Assert.True(e.Data.GetDataPresent(WF.DataFormats.Bitmap, false));
                Assert.True(e.Data.GetDataPresent(WF.DataFormats.Dib, false));
                e.Effect = WF.DragDropEffects.Copy;
            }
            catch (Exception ex) { failure ??= ex; }
        }
        box.DragEnter += (_, e) => { entered++; Accept(e); };
        box.DragOver += (_, e) => { over++; Accept(e); };
        box.DragDrop += (_, e) =>
        {
            dropped++;
            Accept(e);
            try
            {
                Assert.Equal(end, new SD.Point(e.X, e.Y));
                var files = Assert.IsType<string[]>(e.Data!.GetData(WF.DataFormats.FileDrop, false));
                Assert.Equal(path, Assert.Single(files));
                using var actual = new SD.Bitmap(files[0]);
                dropMs = sw.Elapsed.TotalMilliseconds;
                Assert.Equal(ImageFormat.Png.Guid, actual.RawFormat.Guid);
                Assert.Equal(expected.Size, actual.Size);
                for (int y = 0; y < actual.Height; y += 13)
                    for (int x = 0; x < actual.Width; x += 11)
                        Assert.Equal(expected.GetPixel(x, y), actual.GetPixel(x, y));
            }
            catch (Exception ex) { failure ??= ex; }
        };
        try
        {
            var held = (byte[])keys.Clone();
            held[1] = 128; // VK_LBUTTON, local to the test thread's input queue
            Assert.True(SetKeyboardState(held));
            SendMessage(card.Handle, 0x201, 1, Pack(down));
            Assert.True(Field<bool>(card, "_dragArmed"));
            Assert.False(Field<bool>(card, "_enterMotionRunning"));
            Assert.NotNull(Field<Task<string>>(card, "_dragFileTask"));
            var ghost = Field<DragPreview>(card, "_dragPreview");
            Assert.Same(preparedGhost, ghost);
            Assert.False(IsWindowVisible(ghost.Handle));
            var frame = Field<AlphaOverlayWindow.ReusableFrame>(ghost, "_frame");
            var pixels = Field<SD.Bitmap>(frame, "_bitmap");
            void Observe(object? sender, WF.QueryContinueDragEventArgs e)
            {
                try
                {
                    // The first sample precedes the app's first feedback callback.
                    // Later samples follow its normal QueryContinueDrag handler.
                    if (samples == 0)
                    {
                        first = sw.Elapsed.TotalMilliseconds;
                        card.QueryContinueDrag -= Observe;
                        card.QueryContinueDrag += Observe;
                        Assert.False(history.Task.IsCompleted);
                        Assert.True(Field<bool>(card, "_dragging"));
                        Assert.Equal(0.35, card.Opacity, 2);
                        Assert.NotNull(Field<Delegate>(card, "_dragMouseProc"));
                    }
                    Assert.True(IsWindowVisible(ghost.Handle));
                    Assert.True(GetWindowRect(ghost.Handle, out var rect));
                    var bounds = SD.Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom);
                    Assert.True(area.Contains(bounds), $"Step {samples}: {bounds} outside {area}");
                    Assert.Equal(ghost.PositionForCursor(At(samples)), bounds.Location);
                    Assert.Equal(pixels.Size, bounds.Size);
                    CheckColor(pixels.GetPixel(pixels.Width / 4, pixels.Height / 2), SD.Color.Crimson);
                    CheckColor(pixels.GetPixel(pixels.Width * 3 / 4, pixels.Height / 2), SD.Color.RoyalBlue);
                    if (samples == 1)
                    {
                        ImageSaver.SaveFastPng(expected, path);
                        history.SetResult(path);
                    }
                    if (++samples <= steps) Queue(samples);
                }
                catch (Exception ex)
                {
                    failure ??= ex;
                    e.Action = WF.DragAction.Cancel;
                }
            }
            card.QueryContinueDrag += Observe;
            Queue(0);
            sw.Start();
            SendMessage(card.Handle, 0x200, 1, Pack(move));
            sw.Stop();
            if (failure is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
            output.WriteLine($"Live OLE first frame {first:F2} ms, {samples} samples, {over} DragOver, PNG open {dropMs:F2} ms, return {sw.Elapsed.TotalMilliseconds:F2} ms");
            Assert.Equal(steps + 1, samples);
            Assert.Equal(1, entered);
            Assert.True(over > 0);
            Assert.Equal(1, dropped);
            Assert.False(Field<bool>(card, "_dragging"));
            Assert.Null(Field<Delegate?>(card, "_dragMouseProc"));
            Assert.False(IsWindowVisible(ghost.Handle));
            Assert.Equal(0.91, card.Opacity, 2);
            Assert.True(first < 100, $"First frame took {first:F2} ms");
            Assert.True(sw.ElapsedMilliseconds < 1000, $"OLE drop took {sw.ElapsedMilliseconds} ms");
        }
        finally
        {
            SetKeyboardState(keys);
            history.TrySetResult(typeof(QuickAccessDragPerformanceTests).Assembly.Location);
            card.CloseWithoutMotion();
            System.Windows.Threading.Dispatcher.CurrentDispatcher.InvokeShutdown();
            File.Delete(path);
        }
    });

    [DllImport("user32.dll")] private static extern nint SendMessage(nint hwnd, uint msg, nint wp, nint lp);
    [DllImport("user32.dll")] private static extern bool GetKeyboardState(byte[] keys);
    [DllImport("user32.dll")] private static extern bool SetKeyboardState(byte[] keys);

    [Fact]
    public void ClientHairlineArmsDragEvenDuringArrival() => Sta(() =>
    {
        using var source = Capture(480, 270);
        using var card = new FastQuickActionsWindow(source, new SettingsService(),
            historyPath: typeof(QuickAccessDragPerformanceTests).Assembly.Location);
        _ = card.Handle;
        typeof(FastQuickActionsWindow).GetField("_enterMotionRunning", PrivateInstance)!.SetValue(card, true);
        int x = card.ClientSize.Width / 2, y = card.ClientSize.Height / 2;
        foreach (var point in new SD.Point[] { new(0, y), new(card.ClientSize.Width - 1, y), new(x, 0), new(x, card.ClientSize.Height - 1) })
        {
            var args = new WF.MouseEventArgs(WF.MouseButtons.Left, 1, point.X, point.Y, 0);
            typeof(WF.Control).GetMethod("OnMouseDown", PrivateInstance)!.Invoke(card, [args]);
            Assert.True(Field<bool>(card, "_dragArmed"));
            Assert.Equal(point, Field<SD.Point>(card, "_dragStart"));
            Assert.False(Field<bool>(card, "_enterMotionRunning"));
            Assert.True(Field<bool>(card, "_dragPrepared"));
            Assert.NotNull(Field<Task<string>>(card, "_dragFileTask"));
            typeof(WF.Control).GetMethod("OnMouseUp", PrivateInstance)!.Invoke(card, [args]);
        }
    });

    [Fact]
    public void CornerPreviewStaysInWorkArea() => Sta(() =>
    {
        using var image = Capture(400, 200);
        using var preview = new DragPreview();
        var area = WF.Screen.PrimaryScreen!.WorkingArea;
        preview.Prepare(image, 1);
        var corner = new SD.Point(area.Right - 1, area.Bottom - 1);
        Assert.Equal(new SD.Point(area.Right - 180, area.Bottom - 90), preview.PositionForCursor(corner));
        Assert.Equal(area.Location, preview.PositionForCursor(area.Location));
        Assert.False(IsWindowVisible(preview.Handle));
        preview.ShowPrepared(corner);
        Assert.True(IsWindowVisible(preview.Handle));
        Assert.True(GetWindowRect(preview.Handle, out var rect));
        Assert.Equal((area.Right, area.Bottom), (rect.Right, rect.Bottom));
    });

    [Fact]
    public void ThousandPreviewMovesAllocateNoManagedMemory() => Sta(() =>
    {
        using var image = Capture(400, 200);
        using var preview = new DragPreview();
        var area = WF.Screen.PrimaryScreen!.WorkingArea;
        var center = new SD.Point(area.Left + area.Width / 2, area.Top + area.Height / 2);
        preview.Prepare(image, 1);
        preview.ShowPrepared(center);
        preview.MoveTo(new SD.Point(center.X - 1, center.Y));
        long start = Stopwatch.GetTimestamp();
        long before = GC.GetAllocatedBytesForCurrentThread();
        for (int i = 0; i < 1000; i++)
            preview.MoveTo(new SD.Point(center.X + i % 100, center.Y + i / 100));
        long allocated = GC.GetAllocatedBytesForCurrentThread() - before;
        double ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        output.WriteLine($"1,000 HWND moves {ms:F2} ms, {allocated} managed bytes");
        Assert.Equal(0, allocated);
        Assert.True(GetWindowRect(preview.Handle, out var rect));
        Assert.Equal((center.X + 99 - 90, center.Y + 9 - 45), (rect.Left, rect.Top));
    });

    [Fact]
    public void WarmDragPreparationAndShow() => Sta(() =>
    {
        using var image = Capture(320, 180, PixelFormat.Format32bppPArgb);
        using var preview = new DragPreview();
        var prepare = new double[15];
        var show = new double[prepare.Length];
        for (int i = 0; i < prepare.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            preview.Prepare(image, 1);
            prepare[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            Assert.False(IsWindowVisible(preview.Handle));
            start = Stopwatch.GetTimestamp();
            preview.ShowPrepared();
            show[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            Assert.True(IsWindowVisible(preview.Handle));
            preview.Hide();
        }
        output.WriteLine($"Drag median prepare {prepare.Order().ElementAt(7):F3} ms, show {show.Order().ElementAt(7):F3} ms");
        var frame = Field<AlphaOverlayWindow.ReusableFrame>(preview, "_frame");
        var bitmap = Field<SD.Bitmap>(frame, "_bitmap");
        Assert.Equal(0, bitmap.GetPixel(0, 0).A);
        Assert.InRange(bitmap.GetPixel(90, 50).A, 215, 231);
    });

    [Fact]
    public void LayeredThumbnailFollowsCursorSynchronously() => Sta(() =>
    {
        using var image = Capture(400, 200);
        using var preview = new DragPreview();
        nint hwnd = preview.Handle;
        Assert.True(IsWindow(hwnd));
        preview.Prepare(image, 1);
        Assert.False(IsWindowVisible(hwnd));
        var first = CursorSample();
        preview.ShowPrepared();
        Assert.True(IsWindowVisible(hwnd));
        Assert.True(GetWindowRect(hwnd, out var initial));
        if (first == CursorSample())
            Assert.Equal(preview.PositionForCursor(first), new SD.Point(initial.Left, initial.Top));
        const int flags = 0x80000 | 0x20 | 8 | 0x08000000 | 0x80;
        Assert.Equal(flags, GetWindowLong(hwnd, -20) & flags);
        Assert.True(GetWindowRect(hwnd, out var rect));
        Assert.Equal((180, 90), (rect.Right - rect.Left, rect.Bottom - rect.Top));
        preview.MoveTo(new SD.Point(500, 350));
        Assert.True(GetWindowRect(hwnd, out rect));
        Assert.Equal((410, 305), (rect.Left, rect.Top));
        // No mouse injection. Check against a stable cursor sample.
        bool matched = false;
        for (int attempt = 0; attempt < 10 && !matched; attempt++)
        {
            preview.MoveToCursor();
            var cursor = CursorSample();
            Assert.True(GetWindowRect(hwnd, out rect));
            matched = preview.PositionForCursor(cursor) == new SD.Point(rect.Left, rect.Top);
        }
        Assert.True(matched);
        preview.Hide();
        Assert.False(IsWindowVisible(hwnd));
        preview.Show(image, 1.5);
        Assert.True(IsWindowVisible(hwnd));
        preview.MoveTo(new SD.Point(500, 350));
        Assert.True(GetWindowRect(hwnd, out rect));
        Assert.Equal((365, 283), (rect.Left, rect.Top));
        preview.Dispose();
        Assert.False(IsWindow(hwnd));
    });

    [Fact]
    public void PackedDibSurvivesCardCloseAndReleaseOfBorrowedImage() => Sta(() =>
    {
        var history = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var expected = Capture(121, 83);
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        ImageSaver.SaveFastPng(expected, path);
        try
        {
            using var card = new FastQuickActionsWindow((SD.Bitmap)expected.Clone(),
                new SettingsService(), historyPathTask: history.Task);
            _ = card.Handle;
            using var payload = card.CreateDeferredDragData();
            IDataObject data = payload;
            var dib = Format(8);
            Assert.Equal(0, data.QueryGetData(ref dib));
            var invalid = dib;
            invalid.tymed = TYMED.TYMED_GDI;
            Assert.Equal(unchecked((int)0x80040069), data.QueryGetData(ref invalid));
            var advertised = Assert.Single(Formats(data), item => item.cfFormat == 8);
            Assert.Equal(TYMED.TYMED_HGLOBAL, advertised.tymed);
            Assert.Equal(0, data.QueryGetData(ref advertised));
            CheckDib(data, expected);
            card.CloseWithoutMotion();
            Assert.True(card.IsDisposed);
            CheckDib(data, expected);
            Assert.False(history.Task.IsCompleted);
            history.SetResult(path);
            Assert.Equal(path, FileFrom(data));
            payload.Dispose();
            CheckDib(data, expected);
        }
        finally
        {
            history.TrySetResult(path);
            File.Delete(path);
        }
    });

    private static IEnumerable<FORMATETC> Formats(IDataObject data)
    {
        var formats = data.EnumFormatEtc(DATADIR.DATADIR_GET);
        var entry = new FORMATETC[1];
        var count = new int[1];
        while (formats.Next(1, entry, count) == 0) yield return entry[0];
    }

    private static void CheckDib(IDataObject data, SD.Bitmap expected)
    {
        var format = Format(8);
        data.GetData(ref format, out var medium);
        try
        {
            Assert.Equal(TYMED.TYMED_HGLOBAL, medium.tymed);
            Assert.Null(medium.pUnkForRelease);
            int bytes = expected.Width * expected.Height * 4;
            Assert.True(GlobalSize(medium.unionmember) >= (nuint)(40 + bytes));
            nint start = GlobalLock(medium.unionmember);
            Assert.NotEqual(0, start);
            try
            {
                Assert.Equal(40, Marshal.ReadInt32(start, 0));
                Assert.Equal(expected.Width, Marshal.ReadInt32(start, 4));
                Assert.Equal(expected.Height, Marshal.ReadInt32(start, 8));
                Assert.Equal(1, Marshal.ReadInt16(start, 12));
                Assert.Equal(32, Marshal.ReadInt16(start, 14));
                Assert.Equal(0, Marshal.ReadInt32(start, 16));
                Assert.Equal(bytes, Marshal.ReadInt32(start, 20));
                for (int y = 0; y < expected.Height; y++)
                    for (int x = 0; x < expected.Width; x++)
                    {
                        int offset = 40 + ((expected.Height - 1 - y) * expected.Width + x) * 4;
                        Assert.Equal(expected.GetPixel(x, y).ToArgb(), Marshal.ReadInt32(start, offset));
                    }
            }
            finally { GlobalUnlock(medium.unionmember); }
        }
        finally { ReleaseStgMedium(ref medium); }
    }

    [Fact]
    public void BitmapSurvivesClosingCardAndHistoryCanBeDelayed() => Sta(() =>
    {
        var history = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var image = Capture(120, 80);
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        image.Save(path);
        try
        {
            using var card = new FastQuickActionsWindow(image, new SettingsService(), historyPathTask: history.Task);
            _ = card.Handle;
            using var data = card.CreateDeferredDragData();
            card.CloseWithoutMotion();
            Assert.True(card.IsDisposed);
            CheckBitmap(data, new SD.Size(120, 80));
            Assert.False(history.Task.IsCompleted);
            history.SetResult(path);
            Assert.Equal(path, FileFrom(data));
            data.Dispose();
            CheckBitmap(data, new SD.Size(120, 80));
        }
        finally
        {
            history.TrySetResult(path);
            File.Delete(path);
        }
    });

    [Theory]
    [InlineData(SD.RotateFlipType.Rotate90FlipNone)]
    [InlineData(SD.RotateFlipType.RotateNoneFlipX)]
    [InlineData(null)]
    public void EditsReplaceHistoryBeforeDrop(SD.RotateFlipType? transform) => Sta(() =>
    {
        using var image = Capture(120, 80);
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        image.Save(path, ImageFormat.Png);
        try
        {
            using var card = new FastQuickActionsWindow(image, new SettingsService(), historyPath: path);
            _ = card.Handle;
            using var expected = transform.HasValue ? (SD.Bitmap)image.Clone() : Capture(81, 65);
            if (transform is { } rotation)
            {
                expected.RotateFlip(rotation);
                typeof(FastQuickActionsWindow).GetMethod("TransformImage", BindingFlags.Instance | BindingFlags.NonPublic)!
                    .Invoke(card, new object[] { rotation });
            }
            else card.ReplaceImageFromEditor((SD.Bitmap)expected.Clone());
            using var data = card.CreateDeferredDragData();
            Assert.Equal(path, FileFrom(data));
            using var actual = new SD.Bitmap(path);
            Assert.Equal(expected.Size, actual.Size);
            for (int y = 0; y < expected.Height; y++)
                for (int x = 0; x < expected.Width; x++)
                    Assert.Equal(expected.GetPixel(x, y), actual.GetPixel(x, y));
            CheckBitmap(data, expected.Size);
            card.CloseWithoutMotion();
        }
        finally { File.Delete(path); }
    });

    [Fact]
    public void RecordingOffersOriginalFileOnly() => Sta(() =>
    {
        using var poster = Capture(120, 80);
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".mp4");
        using var card = FastQuickActionsWindow.CreateForMediaFile(path, poster, new SettingsService(), false);
        using var data = card.CreateDeferredDragData();
        Assert.Equal(path, FileFrom(data));
        var bitmap = Format(2);
        Assert.NotEqual(0, data.QueryGetData(ref bitmap));
        var dib = Format(8);
        Assert.NotEqual(0, data.QueryGetData(ref dib));
        Assert.DoesNotContain(Formats(data), f => f.cfFormat is 2 or 8);
    });

    private static FORMATETC Format(short id) => new()
    {
        cfFormat = id, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1,
        tymed = id == 2 ? TYMED.TYMED_GDI : TYMED.TYMED_HGLOBAL
    };

    private static string FileFrom(IDataObject data)
    {
        var format = Format(15);
        data.GetData(ref format, out var medium);
        try
        {
            Assert.Equal(TYMED.TYMED_HGLOBAL, medium.tymed);
            var path = new System.Text.StringBuilder(1024);
            Assert.True(DragQueryFile(medium.unionmember, 0, path, path.Capacity) > 0);
            return path.ToString();
        }
        finally { ReleaseStgMedium(ref medium); }
    }

    private static void CheckBitmap(IDataObject data, SD.Size expected)
    {
        var format = Format(2);
        data.GetData(ref format, out var medium);
        try
        {
            Assert.Equal(TYMED.TYMED_GDI, medium.tymed);
            using var bitmap = SD.Image.FromHbitmap(medium.unionmember);
            Assert.Equal(expected, bitmap.Size);
        }
        finally { ReleaseStgMedium(ref medium); }
    }

    private static void Sta(Action body, int timeoutSeconds = 15)
    {
        Exception? error = null;
        var thread = new Thread(() =>
        {
            try { body(); }
            catch (Exception ex) { error = ex; }
        });
        thread.IsBackground = true;
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(timeoutSeconds)), "STA drag test stalled");
        if (error is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(error).Throw();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }
    private static SD.Point CursorSample() =>
        GetCursorPos(out var pt) ? pt : new SD.Point(GetMessagePos());
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out SD.Point point);
    [DllImport("user32.dll")] private static extern int GetMessagePos();
    [DllImport("user32.dll")] private static extern bool PostMessage(nint hwnd, uint message, nint wParam, nint lParam);
    [DllImport("user32.dll")] private static extern bool IsWindow(nint hwnd);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint hwnd);
    [DllImport("user32.dll")] private static extern int GetWindowRgnBox(nint handle, out Rect rect);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint hwnd, out Rect rect);
    [DllImport("user32.dll")] private static extern int GetWindowLong(nint hwnd, int index);
    [DllImport("ole32.dll")] private static extern void ReleaseStgMedium(ref STGMEDIUM medium);
    [DllImport("kernel32.dll")] private static extern nuint GlobalSize(nint handle);
    [DllImport("kernel32.dll")] private static extern nint GlobalLock(nint handle);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(nint handle);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern uint DragQueryFile(nint drop, uint index, System.Text.StringBuilder path, int size);
}
