using System.IO;
using WinShot.Recording;
using Xunit;
using Xunit.Abstractions;
using WinShot.Core;
using System.Reflection;
using System.Diagnostics;
using SD = System.Drawing;

namespace WinShot.Tests;

public sealed class RecordingAndVideoBeatCleanShotTests(ITestOutputHelper log) : IDisposable
{
    private readonly DirectoryInfo _folder = Directory.CreateTempSubdirectory("winshot-export-");
    public void Dispose() => _folder.Delete(recursive: true);
    private string FilePath(string name) => Path.Combine(_folder.FullName, name);

    private static void Fixture(string path)
    {
        using var media = new RecordingMedia();
        using var bitmap = new SD.Bitmap(320, 192);
        using var writer = Mp4Writer.Open(path, bitmap.Size, 30, 85, audio: true);
        var samples = new short[3200];
        for (int i = 0; i < 120; i++)
        {
            using (var g = SD.Graphics.FromImage(bitmap))
            {
                g.Clear(SD.Color.FromArgb(30, 45, 60));
                g.FillRectangle(SD.Brushes.White, 20 + i * 2, 60, 12, 72);
                for (int bit = 0; bit < 7; bit++)
                    if ((i & (1 << bit)) != 0) g.FillRectangle(SD.Brushes.White, bit * 32, 0, 32, 32);
            }
            for (int j = 0; j < samples.Length; j++)
                samples[j] = (short)(5000 * Math.Sin((i * 1600 + j / 2) * Math.PI / 48));
            long time = i * TimeSpan.TicksPerSecond / 30;
            long duration = (i + 1) * TimeSpan.TicksPerSecond / 30 - time;
            writer.Video(bitmap, time, duration);
            // AAC encodes whole 1024-sample packets. Leave room for its final
            // packet so the H.264 track defines the 4.000-second fixture.
            if (i < 119) writer.Audio(samples, time, duration);
        }
        writer.Finish();
    }

    private static int Number(SD.Bitmap frame)
    {
        int n = 0;
        for (int bit = 0; bit < 7; bit++)
            if (frame.GetPixel(bit * 32 + 16, 16).R > 128) n |= 1 << bit;
        return n;
    }

    private void Inspect(string path, int first, int count)
    {
        Assert.True(File.ReadAllBytes(path).AsSpan().IndexOf("mp4a"u8) >= 0);
        using var reader = new VideoFrameReader(path);
        log.WriteLine($"{Path.GetFileName(path)} bytes={new FileInfo(path).Length} fps={reader.FrameRate} duration={reader.Duration}");
        Assert.Equal(30, reader.FrameRate, 4);
        Assert.Equal(TimeSpan.FromSeconds(count / 30d), reader.Duration);
        for (int i = first; i < first + count; i++)
        {
            using var bitmap = reader.Frame(TimeSpan.Zero, reader.Width, reader.Height);
            Assert.Equal(i, Number(bitmap));
        }
        var end = Assert.Throws<InvalidDataException>(() =>
        {
            using var unexpected = reader.Frame(TimeSpan.Zero, reader.Width, reader.Height);
        });
        Assert.Equal("No decoded video frame.", end.Message);
    }

    [Fact]
    public async Task VideoEditor_ExportsIdenticalFramesAndExactExclusiveEnd()
    {
        string source = FilePath("fixture.mp4");
        Fixture(source);
        var original = File.ReadAllBytes(source);
        Inspect(source, 0, 120);
        var video = VideoExportVideoSettings.FromSize(320, 192, 30, 0, 0);
        foreach ((int first, int count, bool trimOnly) in new[] { (0, 120, false), (15, 90, false), (15, 90, true) })
        {
            var range = new VideoTrimRange(first / 30d, (first + count) / 30d);
            string candidate = await NativeVideo.StageAsync(source, _folder.FullName, range, 4,
                first == 0, trimOnly, video, new(1, null), CancellationToken.None);
            string saved = NativeVideo.Publish(candidate, "saved.mp4", CancellationToken.None);
            Inspect(saved, first, count);
            if (first == 0) Assert.Equal(original, File.ReadAllBytes(saved));
            long estimate = NativeVideo.Estimate(first == 0 ? original.Length : NativeVideo.PayloadBytes(source), 4, count / 30d,
                new("Original", 320, 192), 30, video, 0, false, first == 0);
            long actual = new FileInfo(saved).Length;
            log.WriteLine($"frames={count} trimOnly={trimOnly} estimated={estimate} actual={actual}");
            Assert.InRange(estimate / (double)actual, .75, 1.25);
        }
        string png = NativeVideo.SaveFrame(source, _folder.FullName, 77, CancellationToken.None);
        using var image = new SD.Bitmap(png);
        Assert.Equal(SD.Imaging.ImageFormat.Png.Guid, image.RawFormat.Guid);
        Assert.Equal(new SD.Size(320, 192), image.Size);
        Assert.Equal(77, Number(image));
        Assert.Equal(original, File.ReadAllBytes(source));
    }

    [Fact]
    public async Task VideoEditor_CancellationAndCollisionKeepNeighbours()
    {
        string source = FilePath("fixture.mp4"), destination = FilePath("saved.mp4");
        Fixture(source);
        byte[] original = File.ReadAllBytes(source);
        File.WriteAllText(destination, "existing");
        using var cancel = new CancellationTokenSource();
        string candidate = await NativeVideo.StageAsync(source, _folder.FullName, new(0, 4), 4, true, false,
            new(320, 192, 500000, 30), new(1, null), cancel.Token);
        cancel.Cancel();
        Assert.Throws<OperationCanceledException>(() => NativeVideo.Publish(candidate, "saved.mp4", cancel.Token));
        Assert.True(File.Exists(candidate));
        Assert.NotEqual(destination, NativeVideo.Publish(candidate, "saved.mp4", CancellationToken.None));
        Assert.Equal("existing", File.ReadAllText(destination));
        Assert.Equal(original, File.ReadAllBytes(source));
    }

    [Theory]
    [InlineData(5)]
    [InlineData(10)]
    [InlineData(15)]
    [InlineData(20)]
    [InlineData(25)]
    [InlineData(30)]
    public void GifEncoder_RoundsCumulativeTime(int fps)
    {
        string source = GifEditingTests.WriteGif(FilePath("source.gif"), 30, fps: fps);
        string path = FilePath("copy.gif");
        GifEditing.Export(source, path, 0, 29, new(), CancellationToken.None);
        foreach (string file in new[] { source, path })
        {
            using var image = SD.Image.FromFile(file);
            byte[] delays = image.GetPropertyItem(0x5100)!.Value!;
            int ms = 0;
            for (int i = 0; i < 30; i++)
            {
                ms += BitConverter.ToInt32(delays, i * 4) * 10;
                Assert.True(Math.Abs(ms - (i + 1) * 1000d / fps) < 15);
            }
            Assert.Equal(ms / 1000d, GifEditing.Read(file).DurationSeconds, 5);
            log.WriteLine($"{fps} fps, 30 frames, {ms} ms");
        }
    }

    [Theory]
    [InlineData(false, 0)]
    [InlineData(true, 0)]
    [InlineData(true, 513)]
    public void GifEditor_PingPongAndLoopBytes(bool loop, int repeats)
    {
        string source = GifEditingTests.WriteGif(FilePath("original.gif"), 7);
        string output = FilePath("out.gif");
        var options = new GifEditOptions(Fps: 30, Loop: loop, PingPong: true, Repeats: (ushort)repeats);
        Assert.Equal(8, GifEditing.Export(source, output, 1, 5, options, CancellationToken.None));
        Assert.Equal(8, GifEditing.Read(output).FrameCount);
        int[] expected = [1, 2, 3, 4, 5, 4, 3, 2];
        for (int i = 0; i < expected.Length; i++)
        {
            using var frame = GifEditing.ReadFrame(output, i);
            Assert.Equal(expected[i] * 25, frame!.GetPixel(10, 8).R);
        }
        var bytes = File.ReadAllBytes(output);
        int start = bytes.AsSpan().IndexOf("NETSCAPE2.0"u8);
        if (!loop) Assert.Equal(-1, start);
        else
        {
            Assert.True(start > 0);
            Assert.Equal(repeats, BitConverter.ToUInt16(bytes, start + 13));
            Assert.Equal(0, bytes[start + 15]);
        }
        Assert.Equal(1, options.FrameCount(1));
        Assert.Equal(2, options.FrameCount(2));
    }

    [Fact]
    public void RegionHud_MatchesDisplayPresetsAndShowsEncodedSizesForBothActions()
    {
        var presets = RecordingAspectPresets.All;
        Assert.Equal(14, presets.Count);
        Assert.Equal(FastRecordingOptionsDialog.Presets.Select(p => p.Label), presets.Select(p => p.Label));
        Assert.Null(presets[RecordingAspectPresets.FreeformIndex].Ratio);
        Assert.Equal(4d / 5, presets.Single(p => p.Label == "4:5").Ratio);
        Assert.Equal(3d / 4, presets.Single(p => p.Label == "3:4").Ratio);

        var region = new SD.Rectangle(-1920, 0, 1921, 1081);
        var settings = new Settings { GifSize = "800", RecordingMaxResolution = "720p" };
        Assert.Equal("800 \u00d7 450 px", RecordingHudLayout.OutputLabel(region, settings, true, 2));
        Assert.Equal("1280 \u00d7 720 px", RecordingHudLayout.OutputLabel(region, settings, false, 2));
        settings.ScaleHiDpiVideo = true;
        Assert.Equal("960 \u00d7 540 px", RecordingHudLayout.OutputLabel(region, settings, false, 2));
        settings.GifSize = "auto";
        Assert.Equal("1920 \u00d7 1080 px", RecordingHudLayout.OutputLabel(region, settings, true, 2));
    }

    [Fact]
    public void RecordingController_AllDisplayRatiosKeepCentreAndClamp()
    {
        string[] names = ["Freeform", "1:1", "5:4", "4:3", "7:5", "3:2", "16:10", "16:9",
            "1.85:1", "2.35:1", "4:5", "3:4", "2:3", "9:16"];
        Assert.Equal(names, FastRecordingOptionsDialog.Presets.Select(p => p.Label));
        var monitor = new SD.Rectangle(-1920, -100, 1920, 1080);
        foreach (var preset in FastRecordingOptionsDialog.Presets)
        {
            foreach (var area in new[] { monitor, new SD.Rectangle(-1160, 340, 400, 200),
                         new SD.Rectangle(-1920, -100, 800, 300) })
            {
                var rect = FastRecordingOptionsDialog.Fit(area, monitor, preset).ScreenRect;
                Assert.True(monitor.Contains(rect));
                Assert.Equal(0, (rect.Width | rect.Height) & 1);
                if (area.Left != monitor.Left || area == monitor)
                {
                    Assert.InRange(Math.Abs(rect.Left + rect.Width / 2 - area.Left - area.Width / 2), 0, 1);
                    Assert.InRange(Math.Abs(rect.Top + rect.Height / 2 - area.Top - area.Height / 2), 0, 1);
                }
                if (preset.Ratio is double ratio) Assert.InRange(Math.Abs(rect.Width / (double)rect.Height - ratio), 0, .02);
            }
        }
    }

    [Fact]
    public void RecordingController_TrayClockExcludesTimePaused()
    {
        var settings = new SettingsService();
        var controller = new RecordingController(settings, new HistoryService(settings));
        const BindingFlags flags = BindingFlags.NonPublic | BindingFlags.Instance;
        var type = typeof(RecordingController);
        void Call(string name, params object[] args) => type.GetMethod(name, flags)!.Invoke(controller, args);
        var clock = (Stopwatch)type.GetField("_sessionElapsed", flags)!.GetValue(controller)!;
        type.GetProperty(nameof(controller.IsRecording))!.SetValue(controller, true);
        try
        {
            Call("StartElapsedTimer", true);
            Assert.True(clock.IsRunning);
            Call("PauseRecording");
            var paused = clock.Elapsed;
            Thread.Sleep(30);
            Assert.Equal(paused, clock.Elapsed);
            Call("ResumeRecording");
            Assert.True(clock.IsRunning);
            Assert.True(clock.Elapsed >= paused);
        }
        finally { Call("StopElapsedTimer"); }
    }

    [Fact]
    public async Task RecordingController_CanceledRequestRearmsExistingBar()
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                using var bar = new FastRecordingControlBar(new SD.Rectangle(0, 0, 400, 300));
                int requests = 0;
                bar.RestartRequested += () => requests++;
                for (int attempt = 0; attempt < 2; attempt++)
                {
                    for (int i = 0; i < bar.Cells.Count; i++)
                    {
                        bar.MoveFocusForTest(1);
                        if (bar.FocusIndex >= 0 && bar.Cells[bar.FocusIndex].Cell == RecordingControlBarCell.Restart)
                            break;
                    }
                    bar.ActivateFocusedForTest();
                    RecordingController.RestoreControls(bar);
                }
                Assert.Equal(2, requests);
                done.SetResult();
            }
            catch (Exception ex) { done.SetException(ex); }
            finally { System.Windows.Threading.Dispatcher.CurrentDispatcher.InvokeShutdown(); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await done.Task.WaitAsync(TimeSpan.FromSeconds(20));
    }
}
