using System.Buffers.Binary;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using WinShot.Recording;
using Xunit;
using Xunit.Abstractions;
using static WinShot.Core.NativeDxgi;

namespace WinShot.Tests;

public sealed class GpuRecordingPipelineTests(ITestOutputHelper output)
{
    [Fact]
    public void CameraPatchScalesMasksAndRestoresWithoutReuploadingAnUnchangedFrame()
    {
        Size size = new(640, 384);
        var layout = new RecordingWebcamOverlayLayout("top-left", 25, 160, 120, 16, false);
        var gpu = new GpuRecordingPipeline(0, size, size, 30);
        using (gpu)
        using (var camera = SolidCamera(64, 36))
        using (var resized = SolidCamera(64, 48))
        using (var overlay = new GpuWebcamOverlay(gpu))
        using (var staging = new StagingTexture(gpu.Device, (uint)size.Width, (uint)size.Height, Bgra))
        {
            void CheckPixels(params (int X, int Y, Color Color)[] pixels)
            {
                CopyResource(gpu.Context, staging.Pointer, gpu.Canvas);
                var data = Map(gpu.Context, staging.Pointer);
                try
                {
                    foreach (var (x, y, expected) in pixels)
                    {
                        int bgra = Marshal.ReadInt32(data.DataPointer, checked(y * (int)data.RowPitch + x * 4));
                        Assert.Equal(expected.ToArgb(), bgra);
                    }
                }
                finally { Unmap(gpu.Context, staging.Pointer); }
            }

            ClearTexture(gpu.Device, gpu.Context, gpu.Canvas, 0, 0, 1);
            overlay.Draw(camera, size, layout);
            CheckPixels((16, 31, Color.Blue), (46, 24, Color.Blue), (46, 42, Color.Red));
            overlay.Restore();
            CheckPixels((46, 42, Color.Blue));
            overlay.Draw(camera, size, layout);
            overlay.Restore();
            Assert.Equal(64L * 36 * 4, overlay.UploadedBytes);
            overlay.Draw(resized, size, layout);
            CheckPixels((46, 24, Color.Red));
            overlay.Restore();
            overlay.Draw(camera, size, new("fullscreen", 100, size.Width, size.Height, 0, true));
            CheckPixels((0, 0, Color.Red), (size.Width - 1, size.Height - 1, Color.Red));
            overlay.Restore();
            CheckPixels((0, 0, Color.Blue));
        }
        Assert.Equal(0u, gpu.RemainingDeviceReferences);
    }

    private static Bitmap SolidCamera(int width, int height)
    {
        var bitmap = new Bitmap(width, height, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
        using var graphics = Graphics.FromImage(bitmap);
        graphics.Clear(Color.Red);
        return bitmap;
    }

    [Fact]
    public void Measure4KWithCameraOnCpuAndGpu()
    {
        Size size = new(3840, 2160);
        const int fps = 60, warmup = 8, measured = 60;
        var layout = new RecordingWebcamOverlayLayout("bottom-right", 15, 576, 432, 16, false);
        using var camera = SolidCamera(640, 480);
        using var alternate = SolidCamera(640, 480);
        using var media = new RecordingMedia();
        foreach (bool useGpu in new[] { false, true })
        {
            string path = Path.Combine(AppContext.BaseDirectory, $"webcam-{Guid.NewGuid():N}.mp4");
            try
            {
                using var gpu = useGpu ? new GpuRecordingPipeline(0, size, size, fps) : null;
                using var overlay = gpu == null ? null : new GpuWebcamOverlay(gpu);
                using var writer = gpu == null ? Mp4Writer.Open(path, size, fps, 85, false) :
                    Mp4Writer.OpenGpu(path, size, fps, 85, false, gpu.Manager);
                using var canvas = gpu == null ? new Bitmap(size.Width, size.Height,
                    System.Drawing.Imaging.PixelFormat.Format32bppRgb) : null;
                using var process = Process.GetCurrentProcess();
                var elapsed = Stopwatch.StartNew();
                TimeSpan cpu = default;
                long initialUpload = 0;
                for (int i = 0; i < warmup + measured; ++i)
                {
                    while (gpu != null ? !gpu.Available : writer.VideoProgress().Pending >= NativeScreenRecorder.CpuQueueLimit)
                    {
                        Assert.True(elapsed.Elapsed < TimeSpan.FromSeconds(20), "Encoder stopped accepting samples.");
                        Thread.Sleep(1);
                    }
                    if (i == warmup)
                    {
                        elapsed.Restart();
                        cpu = process.TotalProcessorTime;
                        initialUpload = overlay?.UploadedBytes ?? 0;
                    }
                    long time = i * TimeSpan.TicksPerSecond / fps;
                    long duration = (i + 1) * TimeSpan.TicksPerSecond / fps - time;
                    var frame = i % 4 < 2 ? camera : alternate; // 30 camera uploads per 60 desktop samples.
                    if (gpu != null)
                    {
                        ClearTexture(gpu.Device, gpu.Context, gpu.Canvas, 0, 0, 1);
                        overlay!.Draw(frame, size, layout);
                        gpu.Write(writer, time, duration);
                        overlay.Restore();
                    }
                    else
                    {
                        using (var graphics = Graphics.FromImage(canvas!))
                        {
                            graphics.Clear(Color.Blue);
                            NativeWebcamCapture.Composite(graphics, size, layout, frame);
                        }
                        writer.Video(canvas!, time, duration);
                    }
                }
                writer.Finish();
                elapsed.Stop();
                cpu = process.TotalProcessorTime - cpu;
                long desktopBytes = writer.CopiedVideoBytes / (warmup + measured);
                long cameraBytes = ((overlay?.UploadedBytes ?? 0) - initialUpload) / measured;
                output.WriteLine($"4K synthetic webcam {(useGpu ? "GPU" : "CPU")}: {measured / elapsed.Elapsed.TotalSeconds:F1} frames/s, " +
                    $"{cpu.TotalMilliseconds / measured:F2} CPU ms/frame, {desktopBytes} full-frame CPU bytes/frame, " +
                    $"{cameraBytes} camera upload bytes/frame");
                Assert.Equal(useGpu ? 0 : 4L * size.Width * size.Height, desktopBytes);
                Assert.Equal(useGpu ? 2L * camera.Width * camera.Height : 0, cameraBytes);
            }
            finally { File.Delete(path); }
        }
    }

    [Fact]
    public void NativeLayoutsMatchWindowsSdk()
    {
        Assert.Equal(40, Marshal.SizeOf<VideoContent>());
        Assert.Equal(16, Marshal.SizeOf<InputViewDesc>());
        Assert.Equal(16, Marshal.SizeOf<OutputViewDesc>());
        Assert.Equal(72, Marshal.SizeOf<VideoStream>());
        Assert.Equal(32, Marshal.OffsetOf<VideoStream>(nameof(VideoStream.Input)).ToInt32());
        Assert.Equal(44, Marshal.SizeOf<TextureDesc>());
        Assert.Equal(new Guid("a27003cf-2354-4f2a-8d6a-ab7cff15437e"), typeof(IRecordingSampleCallback).GUID);
    }

    [Theory]
    [InlineData(1920, 1080)]
    [InlineData(3840, 2160)]
    public void EncodeGpuBands(int width, int height)
    {
        string path = Path.Combine(AppContext.BaseDirectory, $"gpu-{Guid.NewGuid():N}.mp4");
        Size size = new(width, height);
        const int warmup = 12, measured = 60, frames = warmup + measured, fps = 60;
        try
        {
            using var media = new RecordingMedia();
            var gpu = new GpuRecordingPipeline(0, size, size, fps);
            using (gpu)
            using (var writer = Mp4Writer.OpenGpu(path, size, fps, 85, false, gpu.Manager))
            {
                Assert.True(writer.HardwareEncoder);
                output.WriteLine($"Hardware encoder vendor {writer.HardwareVendor}, {GpuRecordingPipeline.Capacity} NV12 textures.");
                nint band = RenderTexture(gpu.Device, width, height / 2, Bgra);
                try
                {
                    ClearTexture(gpu.Device, gpu.Context, gpu.Canvas, 0, 0, 1);
                    ClearTexture(gpu.Device, gpu.Context, band, 1, 0, 0);
                    Box box = new() { Right = (uint)width, Bottom = (uint)height / 2, Back = 1 };
                    var watch = Stopwatch.StartNew();
                    long start = 0;
                    for (int i = 0; i < frames; i++)
                    {
                        while (!gpu.Available)
                        {
                            if (watch.Elapsed.TotalSeconds > 15) throw new TimeoutException($"Blocked at {i} frames, progress {writer.VideoProgress()}");
                            Thread.Sleep(1);
                        }
                        if (i == warmup)
                        {
                            watch.Restart();
                            start = GC.GetAllocatedBytesForCurrentThread();
                        }
                        if (i == frames / 2) ClearTexture(gpu.Device, gpu.Context, band, 0, 1, 0);
                        CopyRegion(gpu.Context, gpu.Canvas, 0, 0, band, box);
                        long time = i * TimeSpan.TicksPerSecond / fps;
                        gpu.Write(writer, time, (i + 1) * TimeSpan.TicksPerSecond / fps - time);
                    }
                    writer.Finish();
                    watch.Stop();
                    long bytes = GC.GetAllocatedBytesForCurrentThread() - start;
                    output.WriteLine($"{size}: {watch.Elapsed.TotalMilliseconds / measured:F2} ms/frame, {measured / watch.Elapsed.TotalSeconds:F1} fps including finalize, {bytes / measured} managed bytes/frame, {writer.CopiedVideoBytes} CPU video bytes");
                    Assert.Equal(0, writer.CopiedVideoBytes);
                    Assert.True(bytes / measured < 4096);
                }
                finally { ReleaseCom(ref band); }
            }
            output.WriteLine($"Remaining D3D device refs: {gpu.RemainingDeviceReferences}");
            using var reader = new VideoFrameReader(path);
            Assert.Equal(width, reader.Width);
            Assert.Equal(height, reader.Height);
            Assert.InRange(reader.Duration!.Value.TotalMilliseconds, 1180, 1220);
            for (int i = 0; i < frames; i++)
            {
                using var frame = reader.Frame(TimeSpan.Zero, 160, 90);
                Color top = frame.GetPixel(80, 20), bottom = frame.GetPixel(80, 70);
                if (i == 0 || i == frames / 2) output.WriteLine($"Frame {i}: {top} / {bottom}");
                Near(i < frames / 2 ? Color.Red : Color.Lime, top);
                Near(Color.Blue, bottom);
            }
            Assert.Equal(0u, gpu.RemainingDeviceReferences);
        }
        finally { File.Delete(path); }
    }

    [Theory]
    [InlineData(1920, 1080)]
    [InlineData(3840, 2160)]
    public void CpuFallbackCopiesOneRgbBufferPerSample(int width, int height)
    {
        string path = Path.Combine(AppContext.BaseDirectory, $"cpu-{Guid.NewGuid():N}.mp4");
        try
        {
            using var media = new RecordingMedia();
            using var image = new Bitmap(width, height, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
            using (var g = Graphics.FromImage(image))
            {
                g.Clear(Color.Blue);
                g.FillRectangle(Brushes.Red, 0, 0, width, height / 2);
            }
            using (var writer = Mp4Writer.Open(path, image.Size, 30, 85, false))
            {
                var watch = Stopwatch.StartNew();
                for (int i = 0; i < 8; i++)
                {
                    while (writer.VideoProgress().Pending >= NativeScreenRecorder.CpuQueueLimit)
                    {
                        if (watch.Elapsed.TotalSeconds > 15) throw new TimeoutException();
                        Thread.Sleep(1);
                    }
                    writer.Video(image, i * 333333L, 333333);
                }
                writer.Finish();
                output.WriteLine($"CPU writer {width}x{height}: {writer.CopiedVideoBytes / 8} bytes/frame, {writer.PooledRgbFrames}/8 pooled");
                Assert.Equal(4, NativeScreenRecorder.CpuQueueLimit);
                Assert.Equal(8L * width * height * 4, writer.CopiedVideoBytes);
                Assert.True(writer.PooledRgbFrames > 4);
            }
            using var reader = new VideoFrameReader(path);
            using var frame = reader.Frame(TimeSpan.Zero, 160, 90);
            Near(Color.Red, frame.GetPixel(80, 20));
            Near(Color.Blue, frame.GetPixel(80, 70));
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void HardwareInterfacesAndSurfaceMatchWindowsSdk()
    {
        static void Supports(nint owner, Guid iid)
        {
            Assert.Equal(0, Marshal.QueryInterface(owner, ref iid, out nint result));
            ReleaseCom(ref result);
        }
        using var media = new RecordingMedia();
        CreateVideoDevice(0, out var device, out var context);
        nint manager = 0, texture = 0, buffer = 0;
        try
        {
            Supports(device, new("9b7e4e00-342c-4106-a19f-4f2704f689f0")); // ID3D10Multithread
            Supports(device, new("10ec4d5b-975a-4689-b9e4-d0aac30fe333")); // ID3D11VideoDevice
            Supports(context, new("61f21c45-3c0e-4a74-9cea-67100d9ad5e4")); // ID3D11VideoContext
            manager = CreateVideoManager(device);
            Supports(manager, new("eb533d5d-2db6-40f8-97a9-494692014f07")); // IMFDXGIDeviceManager
            texture = RenderTexture(device, 640, 360, Nv12);
            var desc = GetTextureDesc(texture);
            Assert.Equal(Nv12, desc.Format);
            Assert.Equal(0u, desc.CpuAccessFlags);
            buffer = SurfaceBuffer(texture);
            Supports(buffer, new("e7174cfa-1c9e-48b1-8866-626226bfc258")); // IMFDXGIBuffer
        }
        finally
        {
            ReleaseCom(ref buffer);
            ReleaseCom(ref texture);
            ReleaseCom(ref manager);
            ReleaseCom(ref context);
            Assert.Equal(0u, ReleaseCom(ref device));
        }
    }

    [Fact]
    public async Task PauseThenLoseDuplicationKeepsTheSameTimelineAndReleasesTheDevice()
    {
        var area = new Rectangle(0, 0, 640, 384);
        var composition = RecordingDisplayComposition.Create(area, [("test", area)]);
        string path = Path.Combine(AppContext.BaseDirectory, $"pause-{Guid.NewGuid():N}.mp4");
        GpuRecordingPipeline? device = null;
        bool lost = false;
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var camera = SolidCamera(64, 48);
        var layout = new RecordingWebcamOverlayLayout("top-left", 25, 160, 120, 16, false);
        using var recorder = new NativeScreenRecorder(new(composition, area.Size, 25, 90, Webcam: layout))
        {
            WebcamFrameSource = () => camera,
            GpuFrameSource = gpu =>
            {
                device = gpu;
                if (lost) throw new COMException("Simulated loss of duplication", unchecked((int)0x887A0026));
                ClearTexture(gpu.Device, gpu.Context, gpu.Canvas, 0, 0, 1);
            },
            FrameSource = image => { using var g = Graphics.FromImage(image); g.Clear(Color.Lime); }
        };
        recorder.RecordingCompleted += (_, _) => done.TrySetResult();
        recorder.RecordingFailed += (_, ex) => done.TrySetException(ex);
        async Task WaitFor(int count)
        {
            var timer = Stopwatch.StartNew();
            while (recorder.FramesWritten < count)
            {
                if (done.Task.IsCompleted) await done.Task;
                Assert.True(timer.Elapsed.TotalSeconds < 15);
                await Task.Delay(5);
            }
        }
        try
        {
            recorder.Record(path);
            await WaitFor(8);
            recorder.Pause();
            int before = recorder.FramesWritten;
            TimeSpan pausedAt = recorder.Duration;
            await Task.Delay(500);
            Assert.Equal(before, recorder.FramesWritten);
            Assert.Equal(pausedAt, recorder.Duration);
            lost = true;
            recorder.Resume();
            await WaitFor(before + 8);
            recorder.Stop();
            await done.Task.WaitAsync(TimeSpan.FromSeconds(15));
            Assert.True(recorder.UsedGpu);
            Assert.Equal(0u, device!.RemainingDeviceReferences);
            using var reader = new VideoFrameReader(path);
            Assert.InRange(Math.Abs((reader.Duration!.Value - recorder.Duration).TotalMilliseconds), 0, 160);
            for (int i = 0; i < recorder.FramesWritten; i++)
            {
                using var frame = reader.Frame(TimeSpan.Zero, 160, 96);
                Near(i < before ? Color.Blue : Color.Lime, frame.GetPixel(80, 48));
                Near(Color.Red, frame.GetPixel(24, 20));
            }
        }
        finally
        {
            recorder.Dispose();
            File.Delete(path);
        }
    }

    [Fact]
    public void ScaledCursorHasNoTrailAndAacMatchesVideoClock()
    {
        string path = Path.Combine(AppContext.BaseDirectory, $"cursor-{Guid.NewGuid():N}.mp4");
        Size source = new(640, 384), target = new(320, 192);
        try
        {
            using var media = new RecordingMedia();
            var gpu = new GpuRecordingPipeline(0, source, target, 25);
            using (gpu)
            using (var cursor = new RecordingCursor())
            using (var writer = Mp4Writer.OpenGpu(path, target, 25, 90, true, gpu.Manager))
            {
                var pcm = new short[1920 * 2];
                for (int i = 0; i < pcm.Length; i += 2)
                    pcm[i] = pcm[i + 1] = (short)(12000 * Math.Sin(i * Math.PI / 96));
                for (int i = 0; i < 25; i++)
                {
                    Assert.True(SpinWait.SpinUntil(() => gpu.Available, 5000));
                    if (i == 0) cursor.DrawIcon(gpu, SystemIcons.Information.Handle, 64, 64, source);
                    gpu.Write(writer, i * 400000L, 400000);
                    cursor.Restore(gpu);
                    writer.Audio(pcm, i * 400000L, 400000);
                }
                writer.Finish();
            }
            Assert.Equal(0u, gpu.RemainingDeviceReferences);
            using var reader = new VideoFrameReader(path);
            using var first = reader.Frame(TimeSpan.Zero, 320, 192);
            using var second = reader.Frame(TimeSpan.Zero, 320, 192);
            Assert.Contains(Enumerable.Range(32, 16), x => first.GetPixel(x, 40).B > 80);
            for (int x = 32; x < 48; x++) Near(Color.Black, second.GetPixel(x, 40));

            // Version-zero MP4 media headers record each track's duration in its own timescale.
            ReadOnlySpan<byte> bytes = File.ReadAllBytes(path);
            Assert.True(bytes.IndexOf("mp4a"u8) >= 0);
            List<double> tracks = [];
            while (bytes.IndexOf("mdhd"u8) is int index && index >= 0)
            {
                bytes = bytes[(index + 4)..];
                Assert.Equal(0, bytes[0]);
                tracks.Add((double)BinaryPrimitives.ReadUInt32BigEndian(bytes[16..]) /
                    BinaryPrimitives.ReadUInt32BigEndian(bytes[12..]));
            }
            output.WriteLine($"Track durations in seconds: {string.Join(", ", tracks)}");
            Assert.Equal(2, tracks.Count);
            Assert.All(tracks, duration => Assert.InRange(duration, 0.95, 1.05));
        }
        finally { File.Delete(path); }
    }

    private static void Near(Color expected, Color actual) =>
        Assert.True(Math.Abs(expected.R - actual.R) <= 12 && Math.Abs(expected.G - actual.G) <= 12 &&
            Math.Abs(expected.B - actual.B) <= 12, $"Expected {expected}, decoded {actual}.");
}
