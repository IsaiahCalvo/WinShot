using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using WinShot.Core;
using WinShot.Recording;
using Xunit;
using Xunit.Abstractions;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public sealed class NativeScreenRecorderTests(ITestOutputHelper output)
{
    private static string NewPath() => Path.Combine(AppContext.BaseDirectory, $"take-{Guid.NewGuid():N}.mp4");

    private static NativeRecordingOptions Options()
    {
        var screen = WF.Screen.PrimaryScreen!;
        var area = new Rectangle(screen.Bounds.Location, new Size(320, 192));
        var composition = RecordingDisplayComposition.Create(area, [(screen.DeviceName, screen.Bounds)]);
        return new(composition, area.Size, 30, 85);
    }

    private static Task Start(NativeScreenRecorder recorder, string path)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        recorder.RecordingCompleted += (_, file) =>
        {
            try
            {
                Assert.Equal(path, file);
                using (var locked = File.Open(file, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                    Assert.True(locked.Length > 0);
                done.SetResult();
            }
            catch (Exception ex) { done.SetException(ex); }
        };
        recorder.RecordingFailed += (_, error) => done.SetException(error);
        recorder.Record(path);
        return done.Task;
    }

    private static async Task WaitForFrames(NativeScreenRecorder recorder, Task done, int count)
    {
        var timer = Stopwatch.StartNew();
        while (recorder.FramesWritten < count)
        {
            if (done.IsCompleted) await done;
            Assert.True(timer.Elapsed < TimeSpan.FromSeconds(12), $"Only {recorder.FramesWritten} frames.");
            await Task.Delay(5);
        }
    }

    private static void Bands(Bitmap frame, bool resumed = false)
    {
        using var g = Graphics.FromImage(frame);
        g.Clear(Color.Blue);
        g.FillRectangle(resumed ? Brushes.Lime : Brushes.Red, 0, 0, frame.Width, frame.Height / 2);
    }

    private static void Near(Color expected, Color actual)
    {
        // H.264 round-trips through subsampled YUV, so compare the interiors within quantization error.
        Assert.True(Math.Abs(expected.R - actual.R) <= 12 && Math.Abs(expected.G - actual.G) <= 12 &&
            Math.Abs(expected.B - actual.B) <= 12, $"Expected {expected}, decoded {actual}.");
    }

    [Fact]
    public async Task RealMp4PreservesOrientationAndSkipsPausedTime()
    {
        string path = NewPath();
        bool resumed = false;
        try
        {
            using var recorder = new NativeScreenRecorder(Options() with { Output = new Size(240, 144) })
                { FrameSource = frame => Bands(frame, resumed) };
            var done = Start(recorder, path);
            await WaitForFrames(recorder, done, 12);
            recorder.Pause();
            int before = recorder.FramesWritten;
            var frozen = recorder.Duration;
            await Task.Delay(800);
            Assert.Equal(frozen, recorder.Duration);
            Assert.Equal(before, recorder.FramesWritten);
            resumed = true;
            recorder.Resume();
            await WaitForFrames(recorder, done, before + 12);
            recorder.Stop();
            await done.WaitAsync(TimeSpan.FromSeconds(15));

            using var reader = new VideoFrameReader(path);
            Assert.Equal(240, reader.Width);
            Assert.Equal(144, reader.Height);
            Assert.NotNull(reader.Duration);
            output.WriteLine($"Encoded {recorder.FramesWritten} frames in {recorder.Duration.TotalMilliseconds:F0} ms active, " +
                $"MP4 {reader.Duration.Value.TotalMilliseconds:F0} ms, first encoded {recorder.FirstEncoded?.TotalMilliseconds:F1} ms.");
            Assert.InRange(Math.Abs((reader.Duration.Value - recorder.Duration).TotalMilliseconds), 0, 150);
            for (int i = 0; i < recorder.FramesWritten; i++)
            {
                using var frame = reader.Frame(TimeSpan.Zero, reader.Width, reader.Height);
                Near(i < before ? Color.Red : Color.Lime, frame.GetPixel(120, 32));
                Near(Color.Blue, frame.GetPixel(120, 112));
            }
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public async Task DesktopCaptureReleasesFileAndAllowsNextScreenshotOrReportsDeniedDesktop()
    {
        string path = NewPath();
        var options = Options();
        var area = new Rectangle(options.Composition.Sources[0].Bounds.Location, options.Output);
        try
        {
            using var recorder = new NativeScreenRecorder(options with { CaptureCursor = true });
            var done = Start(recorder, path);
            try { await WaitForFrames(recorder, done, 16); }
            catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode is 5 or 6)
            {
                // A non-input desktop can deny both DXGI and GDI. Independently prove that
                // GDI itself is blocked, then verify the failed writer released its handle.
                using var dib = new CaptureService.ScreenDib(area.Width, area.Height);
                var denied = Assert.Throws<System.ComponentModel.Win32Exception>(() => dib.Read(area, true));
                Assert.Contains(denied.NativeErrorCode, new[] { 5, 6 });
                Assert.True(done.IsFaulted);
                if (File.Exists(path))
                    using (File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) { }
                output.WriteLine("Desktop access denied. Confirmed failure cleanup only.");
                return;
            }
            recorder.Stop();
            await done.WaitAsync(TimeSpan.FromSeconds(15));
            using var reader = new VideoFrameReader(path);
            using var poster = reader.Frame(TimeSpan.Zero, reader.Width, reader.Height);
            Assert.Equal(options.Output, poster.Size);
            using var capture = CaptureService.CaptureScreenRegion(area);
            Assert.Equal(options.Output, capture.Size);
            output.WriteLine($"Desktop first encoded {recorder.FirstEncoded?.TotalMilliseconds:F1} ms.");
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public async Task RepeatedStartStopEncodesFramesAndReleasesEachWriter()
    {
        for (int pass = 0; pass < 3; pass++)
        {
            string path = NewPath();
            try
            {
                using var recorder = new NativeScreenRecorder(Options() with { CaptureCursor = true })
                    { FrameSource = frame => Bands(frame) };
                var done = Start(recorder, path);
                await WaitForFrames(recorder, done, 8);
                recorder.CaptureCursor = false;
                await WaitForFrames(recorder, done, 16);
                recorder.Stop();
                await done.WaitAsync(TimeSpan.FromSeconds(15));
                using var reader = new VideoFrameReader(path);
                using var poster = reader.Frame(TimeSpan.Zero, reader.Width, reader.Height);
                Assert.Equal(320, poster.Width);
                output.WriteLine($"Pass {pass + 1}, first encoded {recorder.FirstEncoded?.TotalMilliseconds:F1} ms, " +
                    $"{recorder.FramesWritten} frames, {recorder.Duration.TotalMilliseconds:F0} ms active.");
                Assert.NotNull(recorder.FirstEncoded);
            }
            finally { File.Delete(path); }
        }
    }

    [Fact]
    public void DeviceEnumerationDoesNotNeedAnActiveCapture()
    {
        var microphones = NativeAudioCapture.EnumerateInputDevices();
        var cameras = NativeWebcamCapture.EnumerateVideoCaptureDevices();
        output.WriteLine($"Active microphones {microphones.Count}, cameras {cameras.Count}");
        Assert.All(RecordingDevices.Microphones().Concat(RecordingDevices.Cameras()), device =>
        {
            Assert.False(string.IsNullOrWhiteSpace(device.DeviceName));
            Assert.False(string.IsNullOrWhiteSpace(device.Label));
        });
    }

    [Fact]
    public void AacWriterAcceptsStereoPcmAndFinalizesWithVideo()
    {
        string path = NewPath();
        try
        {
            using var media = new RecordingMedia();
            using var frame = new Bitmap(320, 192, PixelFormat.Format32bppRgb);
            Bands(frame);
            using (var writer = Mp4Writer.Open(path, frame.Size, 25, 80, true))
            {
                var pcm = new short[1920 * 2];
                for (int i = 0; i < 20; i++)
                {
                    for (int j = 0; j < 1920; j++)
                        pcm[j * 2] = pcm[j * 2 + 1] = NativeAudioCapture.Clip((float)Math.Sin(j * Math.PI / 48));
                    writer.Video(frame, i * 400000L, 400000);
                    writer.Audio(pcm, i * 400000L, 400000);
                }
                writer.Finish();
            }
            Assert.True(File.ReadAllBytes(path).AsSpan().IndexOf("mp4a"u8) >= 0);
            using var reader = new VideoFrameReader(path);
            using var poster = reader.Frame(TimeSpan.Zero, 320, 192);
            Near(Color.Red, poster.GetPixel(160, 48));
            Assert.InRange(reader.Duration!.Value.TotalMilliseconds, 750, 950);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void CursorUsesHotspotAndVirtualCanvasCrop()
    {
        using var frame = new Bitmap(320, 192, PixelFormat.Format32bppRgb);
        var source = new RecordingDisplaySource("second", new Rectangle(-1280, 30, 1280, 720), new Point(320, 50));
        RecordingCursor.DrawIcon(frame, SystemIcons.Information.Handle, new Point(-1168, 130),
            new Point(12, 10), source, new Rectangle(400, 120, 320, 192));
        Assert.Equal(Color.Black.ToArgb(), frame.GetPixel(10, 10).ToArgb());
        Assert.Contains(Enumerable.Range(20, 32), x => frame.GetPixel(x, 36).ToArgb() != Color.Black.ToArgb());
    }

    [Fact]
    public void MicResamplingCentersOneSidedAudioAndKeepsFractionAcrossPackets()
    {
        var converter = new NativeAudioCapture.Resampler(44100, 8, 4, floating: true, mono: true);
        float[] stereo = new float[441 * 2];
        for (int i = 0; i < 441; i++) stereo[2 * i] = 0.8f;
        var bytes = System.Runtime.InteropServices.MemoryMarshal.AsBytes(stereo.AsSpan());
        converter.Convert(bytes[..800], 100, 0, 0, 0);
        converter.Convert(bytes[800..], 341, 0, 109, 0);
        for (int i = 4; i < 960; i++)
            Assert.Equal(0.4f, converter.Samples[i], 5);
        Assert.Equal(0, converter.Samples[964]);
        Assert.Equal(short.MaxValue, NativeAudioCapture.Clip(1.6f));
        Assert.Equal(short.MinValue, NativeAudioCapture.Clip(-1.6f));
    }

    [Fact]
    public void LoopbackPcmPreservesStereoAndLeavesSilentGaps()
    {
        var converter = new NativeAudioCapture.Resampler(48000, 4, 2, floating: false, mono: false);
        short[] stereo = [16384, -8192, 16384, -8192];
        converter.Convert(System.Runtime.InteropServices.MemoryMarshal.AsBytes(stereo.AsSpan()), 2, 0, 100, 0);
        Assert.Equal(0.5f, converter.Samples[202]);
        Assert.Equal(-0.25f, converter.Samples[203]);
        converter.Convert([], 480, 3, 2000, 0);
        Assert.Equal(0, converter.Samples[4000]);
        Assert.Equal(0, converter.Samples[4001]);
    }

    [Theory]
    [InlineData("top-right", 260, 32)]
    [InlineData("bottom-left", 32, 150)]
    [InlineData("fullscreen", 160, 96)]
    public void CameraComposesIntoChosenCorner(string position, int x, int y)
    {
        using var canvas = new Bitmap(320, 192);
        using var camera = new Bitmap(160, 120);
        using (var g = Graphics.FromImage(camera)) g.Clear(Color.Lime);
        Assert.True(RecordingWebcamOverlayLayout.TryCreate(new(Point.Empty, canvas.Size), position, 25, out var layout));
        using (var g = Graphics.FromImage(canvas)) NativeWebcamCapture.Composite(g, canvas.Size, layout, camera);
        Near(Color.Lime, canvas.GetPixel(x, y));
        Near(layout.IsFullscreen ? Color.Lime : Color.Black, canvas.GetPixel(10, 10));
    }
}
