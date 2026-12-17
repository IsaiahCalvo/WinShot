using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using DXGI = WinShot.Core.NativeDxgi;
using IDXGIFactory1 = WinShot.Core.NativeDxgi.IDXGIFactory1;
using WinShot.Capture;
using WinShot.Core;
using WinShot.History;
using Xunit;

namespace WinShot.Tests;

[Collection("MotionRefcount")]
public class MemoryAndResourceTests
{
    [Fact]
    public void ReturningSelectorReleasesEachBitmapAndNativeSurface()
    {
        RunSta(() =>
        {
            static Task<List<WindowInfo>> Windows() => Task.FromResult(new List<WindowInfo>());
            using var selector = new FastRegionSelectorDialog(Windows, null);
            var desktop = new Rectangle(-127, -50, 380, 120);
            Rectangle[] monitors = [new(-127, -50, 127, 120), new(0, 0, 253, 70)];
            var slices = (Dictionary<Rectangle, Bitmap>)Field(selector, "_dimmedCache").GetValue(selector)!;
            for (int i = 0; i < 12; i++)
            {
                var frame = new Bitmap(desktop.Width, desktop.Height, PixelFormat.Format32bppRgb);
                using (var g = Graphics.FromImage(frame)) g.Clear(Color.CornflowerBlue);
                var crop = new Bitmap(10, 10);
                Field(selector, "_frozen").SetValue(selector, frame);
                Field(selector, "_capturedRegion").SetValue(selector, crop);
                Field(selector, "_windows").SetValue(selector, new List<WindowInfo>());
                FastRegionSelectorDialog.PrepareSlices(frame, desktop, monitors, slices);
                var images = slices.Values.ToList();
                Assert.Equal(2, images.Count);
                var handles = images.Select(image => Assert.IsAssignableFrom<SafeHandle>(image.Tag)).ToArray();
                Assert.All(handles, handle => Assert.False(handle.IsClosed));
                FastRegionSelectorDialog.Return(selector);
                Assert.Null(Field(selector, "_windows").GetValue(selector));
                Assert.Null(Field(selector, "_capturedRegion").GetValue(selector));
                Assert.False(selector.HasFullSurfaceBackground);
                Assert.Empty(slices);
                Assert.All(handles, handle => Assert.True(handle.IsClosed));
                foreach (var image in images.Append(frame).Append(crop))
                    Assert.Throws<ArgumentException>(() => image.GetPixel(0, 0));
                Assert.Same(selector, FastRegionSelectorDialog.Rent(Windows, null));
            }
        });
    }

    [Fact]
    public void AreaEntranceDrawsGuidesAndLoupeWithoutLeavingTracksInTheCachedImage()
    {
        RunSta(() =>
        {
            using var selector = new FastRegionSelectorDialog(
                () => Task.FromResult(new List<WindowInfo>()), null);
            var monitor = new Rectangle(-25, -10, 641, 480);
            var pointer = new Point(100, 100);
            var frame = new Bitmap(monitor.Width, monitor.Height, PixelFormat.Format32bppRgb);
            using (var g = Graphics.FromImage(frame)) g.Clear(Color.CornflowerBlue);
            Field(selector, "_frozen").SetValue(selector, frame);
            Field(selector, "_vs").SetValue(selector, monitor);
            Field(selector, "_currentScreen").SetValue(selector, pointer);
            Field(selector, "_magnifierOn").SetValue(selector, true);
            Field(selector, "_paintingEntrance").SetValue(selector, true);
            var slices = (Dictionary<Rectangle, Bitmap>)Field(selector, "_dimmedCache").GetValue(selector)!;
            FastRegionSelectorDialog.PrepareSlices(frame, monitor, [monitor], slices);
            using var expected = SelectorFreeze.DimSlice(frame, new Rectangle(Point.Empty, monitor.Size));
            using var surface = new Bitmap(monitor.Width, monitor.Height, PixelFormat.Format32bppRgb);
            using (var g = Graphics.FromImage(surface)) selector.PaintSurface(g, monitor);
            int ground = expected.GetPixel(0, 0).ToArgb();
            Assert.Equal(ground, surface.GetPixel(0, 0).ToArgb());
            Assert.NotEqual(ground, surface.GetPixel(125, 40).ToArgb());
            Assert.NotEqual(ground, surface.GetPixel(210, 230).ToArgb());
            for (int y = 0; y < monitor.Height; y += 3)
                for (int x = 0; x < monitor.Width; x += 3)
                    Assert.Equal(ground, slices[monitor].GetPixel(x, y).ToArgb());
        });
    }

    [Fact]
    public void RepeatedAdapterEnumerationSharesDeviceAndImmediateContext()
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        var cache = new Dictionary<long, DesktopDuplicationCapture.AdapterDevice>();
        try
        {
            factory.EnumAdapters1(0, out var first).CheckError();
            using var adapter = first;
            var shared = DesktopDuplicationCapture.GetAdapter(cache, adapter);
            for (int i = 0; i < 3; i++)
            {
                factory.EnumAdapters1(0, out var next).CheckError();
                using var sameAdapter = next;
                var current = DesktopDuplicationCapture.GetAdapter(cache, sameAdapter);
                Assert.Same(shared.Device, current.Device);
                Assert.Same(shared.Context, current.Context);
            }
            Assert.Single(cache);
        }
        finally
        {
            foreach (var adapter in cache.Values) adapter.Dispose();
        }
        Assert.All(cache.Values, a =>
        {
            Assert.Equal(IntPtr.Zero, a.Device.NativePointer);
            Assert.Equal(IntPtr.Zero, a.Context.NativePointer);
        });
    }

    [Fact]
    public void RealPresentOverwritesSeedInTheSameStagingTexture()
    {
        const uint timeout = 0x887A0027;
        Assert.Equal(DesktopDuplicationCapture.FrameAction.Seed,
            DesktopDuplicationCapture.NextFrame("test", false, timeout, 0));
        Assert.Equal(DesktopDuplicationCapture.FrameAction.Copy,
            DesktopDuplicationCapture.NextFrame("test", true, 0, 123));
        var display = typeof(DesktopDuplicationCapture).GetNestedType("DisplayCapture", BindingFlags.NonPublic)!;
        var fields = display.GetFields(BindingFlags.NonPublic | BindingFlags.Instance);
        Assert.Single(fields, field => field.FieldType == typeof(NativeDxgi.StagingTexture));
        Assert.DoesNotContain(fields, f => f.FieldType == typeof(Bitmap) || f.FieldType.IsArray ||
            f.FieldType == typeof(IntPtr));
    }

    [Theory]
    [InlineData(1200, 600, 260, 130)]
    [InlineData(600, 12000, 8, 164)]
    [InlineData(96, 48, 96, 48)]
    public void ThumbnailDecodeFitsBothEdgesAndReleasesTheFile(int w, int h, int targetW, int targetH)
    {
        string path = Path.Combine(Path.GetTempPath(), $"winshot-thumb-{Guid.NewGuid():N}.png");
        try
        {
            using (var source = new Bitmap(w, h)) source.Save(path, ImageFormat.Png);
            var thumbnail = HistoryImageLoader.TryLoadThumbnail(path, 260, 164);
            Assert.NotNull(thumbnail);
            Assert.True(thumbnail.IsFrozen);
            Assert.Equal(targetW, thumbnail.PixelWidth);
            Assert.Equal(targetH, thumbnail.PixelHeight);
            using var exclusive = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void ScrollingEvictsOldBindingsAndCloseClearsTheRest()
    {
        RunSta(() =>
        {
            var cache = new HistoryThumbnailCache();
            var items = Enumerable.Range(0, HistoryThumbnailCache.Capacity + 1)
                .Select(i => new HistoryItem($"test-{i}.png")).ToArray();
            var bitmap = new System.Windows.Media.Imaging.WriteableBitmap(2, 2, 96, 96,
                System.Windows.Media.PixelFormats.Bgra32, null);
            bitmap.Freeze();
            cache.Retain(items);
            Assert.False(cache.Retain(items.Take(HistoryThumbnailCache.Capacity)));
            items[0].Thumbnail = bitmap;
            items[0].ThumbnailTried = true;
            cache.Retain(items.Skip(1));
            Assert.Null(items[0].Thumbnail);
            Assert.False(items[0].ThumbnailTried);
            Assert.False(items[0].ThumbnailInRange);
            Assert.True(items[^1].ThumbnailInRange);
            items[^1].Thumbnail = items[^1].SourceAppIcon = bitmap;
            cache.Clear();
            Assert.Null(items[^1].Thumbnail);
            Assert.Null(items[^1].SourceAppIcon);
            Assert.False(cache.Retain([]));
        });
    }

    [Fact]
    public void CleanupRetriesAnEarlyTimerAndWaitsForCaptureToEnd()
    {
        Assert.Equal(1, MemoryCleanup.DelayUntilIdle(4999, 5000, false));
        Assert.Equal(5000, MemoryCleanup.DelayUntilIdle(5000, 5000, true));
        Assert.Equal(0, MemoryCleanup.DelayUntilIdle(10000, 10000, false));
        Assert.Equal(9000, MemoryCleanup.DelayUntilIdle(10000, 19000, true));
    }

    [Theory]
    [InlineData(74, 89, 0, 0)]
    [InlineData(75, 89, 1, 0)]
    [InlineData(74, 90, 0, 1)]
    [InlineData(239, 242, 1, 1)]
    public void IdleCleanupReclaimsPrivateAndResidentMemoryIndependently(
        int privateMiB, int residentMiB, int collections, int trims)
    {
        int collected = 0, trimmed = 0;
        MemoryCleanup.Reclaim(privateMiB << 20, residentMiB << 20, () => collected++, () => trimmed++);
        Assert.Equal(collections, collected);
        Assert.Equal(trims, trimmed);
    }

    private static FieldInfo Field(object instance, string name) =>
        instance.GetType().GetField(name, BindingFlags.NonPublic | BindingFlags.Instance)!;

    private static void RunSta(Action action)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception ex) { failure = ex; }
            finally { System.Windows.Threading.Dispatcher.CurrentDispatcher.InvokeShutdown(); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (failure is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
    }
}
