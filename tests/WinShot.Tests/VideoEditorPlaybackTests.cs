using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Recording;
using Xunit;
using static WinShot.Core.NativeWinRt;

namespace WinShot.Tests;

public class VideoEditorPlaybackTests
{
    // Use the same native encoder as the editor to create a synthetic two-second clip.
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int CreateColorClip(nint factory, uint color, long ticks, out nint clip);

    private static async Task CreateVideo(string path)
    {
        using var factory = Factory("Windows.Media.Editing.MediaClip", "FA402B68-928F-43C4-BC6E-783A1A359656");
        var create = Marshal.GetDelegateForFunctionPointer<CreateColorClip>(factory[6]);
        Check(create(factory.Ptr, 0xff4488ff, TimeSpan.FromSeconds(2).Ticks, out nint ptr));
        using var clip = new ComPtr(ptr);
        using var composition = NativeVideo.Compose(clip);
        using var file = await NativeVideo.CreateFileAsync(Path.GetDirectoryName(path)!, Path.GetFileName(path));
        using var profile = await NativeVideo.ProfileAsync(file, false, new(320, 180, 500000, 15), new(1, null));
        using var render = NativeVideo.Render(composition, file, false, profile);
        var reports = new System.Collections.Concurrent.ConcurrentQueue<double>();
        render.SetHandler<IVideoRenderProgress>(6, new NativeVideo.Progress(reports.Enqueue));
        Assert.Equal(0, await StatusAsync(render, progress: true));
        Assert.NotEmpty(reports);
        Assert.All(reports, value => Assert.InRange(value, 0, 100));
    }

    [Fact]
    public Task Editors_MinimumLayout_SeekTrimExportAndClose() =>
        IsolatedWpfTest.RunAsync<VideoEditorPlaybackTests>(RunPlaybackAsync);

    private static async Task RunPlaybackAsync()
    {
        var folder = Directory.CreateTempSubdirectory("winshot-playback-");
        try
        {
            string video = Path.Combine(folder.FullName, "fixture.mp4");
            string gif = GifEditingTests.WriteGif(Path.Combine(folder.FullName, "fixture.gif"), 20, 160, 90);
            await CreateVideo(video);
            var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var thread = new Thread(() =>
            {
                try
                {
                    SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext());
                    var settings = new SettingsService();
                    var history = new HistoryService(settings);
                    CheckGif(new GifEditorWindow(gif, settings, history));
                    AwaitExclusiveAccess(gif);
                    CheckVideo(new VideoEditorWindow(video, settings, history), video);
                    AwaitExclusiveAccess(video, remove: false);
                    CheckCloseDuringExport(new VideoEditorWindow(video, settings, history), video);
                    AwaitExclusiveAccess(video);
                    done.SetResult();
                }
                catch (Exception error) { done.SetException(error); }
                finally { Dispatcher.CurrentDispatcher.InvokeShutdown(); }
            }) { IsBackground = true };
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            await done.Task.WaitAsync(TimeSpan.FromSeconds(60));
        }
        finally { folder.Delete(true); }
    }

    private static void CheckGif(GifEditorWindow window)
    {
        try
        {
            Open(window);
            Until(() => window.Preview.Source != null && window.FilmstripItems.Items.Count > 0, window.StatusText);
            Until(() => window.ShellRoot.Opacity >= .999, window.StatusText);
            window.CropCombo.SelectedIndex = 1;
            window.ResizeCombo.SelectedIndex = 2;
            window.SpeedCombo.SelectedIndex = 3;
            window.LoopCheck.IsChecked = false;
            Assert.Contains("45 × 45", window.OutputSummaryText.Text);
            Invoke(window, "ShowFrame", 5);
            Press(window, Key.I);
            Invoke(window, "ShowFrame", 14);
            Press(window, Key.O);
            Assert.Equal("10 frames", window.TrimRangeLabel.Text);
            Press(window, Key.Home);
            Until(() => window.FrameLabel.Text == "6 / 20", window.StatusText);
            Assert.Equal(90, ((BitmapSource)window.Preview.Source).PixelWidth);
            Layout(window, window.Preview, window.BtnSave, window.TrimEndThumb);
            var save = (Task)Invoke(window, "SaveAsync")!;
            Invoke(window, "CancelSave");
            Until(() => save.IsCompleted, window.StatusText);
            save.GetAwaiter().GetResult();
            Assert.Contains("canceled", window.StatusText.Text);
            Assert.True(window.BtnSave.IsEnabled);
            Invoke(window, "OnPlayPause", window, new RoutedEventArgs());
        }
        finally { window.Close(); }
        Assert.Null(window.Preview.Source);
        Assert.False(Field<DispatcherTimer>(window, "_playback").IsEnabled);
        Assert.Empty(window.FilmstripItems.Items);
    }

    private static void CheckVideo(VideoEditorWindow window, string source)
    {
        try
        {
            Open(window);
            Until(() => window.Media.NaturalDuration.HasTimeSpan && window.FilmstripItems.Items.Count > 0, window.StatusText);
            Assert.Equal(15, Field<double>(window, "_sourceFps"), 2);
            window.TrimStartThumb.RaiseEvent(new DragDeltaEventArgs(40, 0) { RoutedEvent = Thumb.DragDeltaEvent });
            Assert.InRange(Field<double>(window, "_trimStartSec"), .1, .2);
            window.TrimStartThumb.RaiseEvent(new DragCompletedEventArgs(40, 0, false)
                { RoutedEvent = Thumb.DragCompletedEvent });
            Assert.False(Field<DispatcherTimer>(window, "_seekTimer").IsEnabled);
            for (int i = 1; i <= 50; i++) Invoke(window, "SeekTo", i / 100d, true);
            Assert.Equal(.5, Field<double>(window, "_pendingSeek"), 5);
            Invoke(window, "FlushSeek");
            Assert.False(Field<DispatcherTimer>(window, "_seekTimer").IsEnabled);
            Press(window, Key.I);
            Press(window, Key.Right);
            Assert.Equal(.5 + 1d / 15, Field<double>(window, "_position"), 5);
            Invoke(window, "SeekTo", 1.5, false);
            Press(window, Key.O);
            Press(window, Key.Home);
            Assert.Equal(.5, Field<double>(window, "_position"), 5);
            Press(window, Key.End);
            Assert.Equal(1.5, Field<double>(window, "_position"), 5);
            window.TimelineTrack.RaiseEvent(new MouseWheelEventArgs(Mouse.PrimaryDevice, 0, 120)
                { RoutedEvent = Mouse.MouseWheelEvent });
            Assert.True(window.BtnZoomFit.IsVisible);
            Press(window, Key.Subtract);
            Assert.True(Field<TimelineView>(window, "_view").IsFull(window.Media.NaturalDuration.TimeSpan.TotalSeconds));
            Press(window, Key.Add);
            Assert.True(window.BtnZoomFit.IsVisible);
            Layout(window, window.Media, window.BtnExport, window.TrimEndThumb);
            Invoke(window, "ClosePreview");
            foreach (bool fast in new[] { false, true })
            {
                var render = (Task)Invoke(window, "RenderAsync", fast, new VideoTrimRange(.5, 1.5))!;
                Until(() => render.IsCompleted, window.StatusText);
                render.GetAwaiter().GetResult();
                string output = Field<string>(window, "_pendingOutputPath");
                Assert.NotEqual(source, output);
                using (var reader = new VideoFrameReader(output))
                {
                    // Fast trim may round to the nearest keyframe.
                    Assert.InRange(reader.Duration!.Value.TotalSeconds, .9, fast ? 2.1 : 1.2);
                    using var frame = reader.Frame(TimeSpan.Zero, 80, 45);
                    Assert.Equal(80, frame.Width);
                }
                AwaitExclusiveAccess(output);
            }
            Invoke(window, "OpenPreviewSafely");
            Until(() => window.Media.NaturalDuration.HasTimeSpan, window.StatusText);
            var cancel = (Task)Invoke(window, "RunExportAsync", false)!;
            Invoke(window, "CancelExport");
            Until(() => cancel.IsCompleted, window.StatusText);
            cancel.GetAwaiter().GetResult();
            Assert.Contains("canceled", window.StatusText.Text);
            Assert.True(window.BtnExport.IsEnabled);
            Assert.Single(Directory.GetFiles(Path.GetDirectoryName(source)!, "*.mp4"));
            Until(() => window.Media.NaturalDuration.HasTimeSpan, window.StatusText);
            Invoke(window, "SeekTo", 1d, true);
        }
        finally { window.Close(); }
        Assert.Null(window.Media.Source);
        Assert.Empty(window.FilmstripItems.Items);
        Assert.False(Field<DispatcherTimer>(window, "_positionTimer").IsEnabled);
        Assert.False(Field<DispatcherTimer>(window, "_seekTimer").IsEnabled);
    }

    private static void CheckCloseDuringExport(VideoEditorWindow window, string source)
    {
        Task export;
        try
        {
            Open(window);
            Until(() => Field<bool>(window, "_trimInitialized"), window.StatusText);
            export = (Task)Invoke(window, "RunExportAsync", false)!;
            Assert.True(Field<bool>(window, "_exporting"));
        }
        finally { window.Close(); }
        Until(() => export.IsCompleted && Field<Task>(window, "_filmstripTask").IsCompleted);
        export.GetAwaiter().GetResult();
        Assert.False(Field<bool>(window, "_exporting"));
        Assert.Single(Directory.GetFiles(Path.GetDirectoryName(source)!, "*.mp4"));
        Assert.Null(window.Media.Source);
        Assert.Empty(window.FilmstripItems.Items);
    }

    private static void Open(Window window)
    {
        window.Width = 620;
        window.Height = 480;
        window.ShowInTaskbar = false;
        window.Show();
        window.UpdateLayout();
    }

    private static void Layout(Window window, FrameworkElement preview, Button save, Thumb end)
    {
        window.UpdateLayout();
        Assert.True(preview.ActualHeight > 55, $"Preview height: {preview.ActualHeight}");
        Assert.True(save.IsVisible);
        var corner = save.TranslatePoint(new Point(save.ActualWidth, save.ActualHeight), window);
        Assert.InRange(corner.X, 0, window.ActualWidth);
        Assert.InRange(corner.Y, 0, window.ActualHeight);
        var canvas = (Canvas)window.FindName("TimelineCanvas");
        Assert.InRange(Canvas.GetLeft(end) + end.Width, 0, canvas.ActualWidth + .01);
        var output = Environment.GetEnvironmentVariable("WINSHOT_VIDEO_EDITOR_RENDER_DIR");
        if (string.IsNullOrWhiteSpace(output)) return;
        Directory.CreateDirectory(output);
        var target = new RenderTargetBitmap(620, 480, 96, 96, PixelFormats.Pbgra32);
        target.Render(window);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(target));
        using var file = File.Create(Path.Combine(output, window.GetType().Name + "-minimum.png"));
        encoder.Save(file);
    }

    private static void Press(Window window, Key key)
    {
        var args = new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window), 0, key)
            { RoutedEvent = Keyboard.KeyDownEvent };
        window.RaiseEvent(args);
        Assert.True(args.Handled, key.ToString());
    }

    private static void AwaitExclusiveAccess(string path, bool remove = true)
    {
        Until(() =>
        {
            try
            {
                using var handle = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
                return true;
            }
            catch (IOException) { return false; }
        });
        if (!remove) return;
        File.Move(path, path + ".moved");
        File.Delete(path + ".moved");
    }

    private static void Until(Func<bool> ready, TextBlock? status = null)
    {
        var elapsed = Stopwatch.StartNew();
        while (!ready())
        {
            Assert.True(elapsed.Elapsed.TotalSeconds < 12, status?.Text ?? "File is still locked");
            var frame = new DispatcherFrame();
            Dispatcher.CurrentDispatcher.BeginInvoke(DispatcherPriority.ContextIdle, new Action(() => frame.Continue = false));
            Dispatcher.PushFrame(frame);
            Thread.Sleep(5);
        }
    }

    private const BindingFlags Private = BindingFlags.Instance | BindingFlags.NonPublic;
    private static T Field<T>(object owner, string name) => (T)owner.GetType().GetField(name, Private)!.GetValue(owner)!;
    private static object? Invoke(object owner, string name, params object[] args) =>
        owner.GetType().GetMethod(name, Private)!.Invoke(owner, args);
}
