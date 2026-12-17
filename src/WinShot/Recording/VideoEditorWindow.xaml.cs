using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using System.Windows.Media.Imaging;
using System.Runtime.InteropServices;
using static WinShot.Core.NativeWinRt;
using WinShot.Core;

namespace WinShot.Recording;

/// <summary>
/// Lightweight MP4 editor: preview with play/pause and a position slider,
/// trim start/end, resolution (100/75/50 %), quality (High/Medium/Low), FPS,
/// mute/mono/volume. Export renders through Windows.Media.Editing.MediaComposition
/// to "&lt;original&gt; (edited).mp4" next to the source file, adds it to
/// history, and shows a completion toast.
/// </summary>
public partial class VideoEditorWindow : Window
{
    private readonly string _mp4Path;
    private readonly SettingsService _settings;
    private readonly HistoryService _history;
    private readonly DispatcherTimer _positionTimer = new() { Interval = TimeSpan.FromMilliseconds(33) };
    private readonly DispatcherTimer _seekTimer = new(DispatcherPriority.Input) { Interval = TimeSpan.FromMilliseconds(33) };
    private double _position;
    private double? _pendingSeek;
    private double _sourceFps = 30;
    private CancellationTokenSource? _filmstripCancellation;
    private Task _filmstripTask = Task.CompletedTask;

    private double _durationSec;
    private bool _trimInitialized; // trim range is set up once, not on preview reopen
    private bool _playing;
    private bool _scrubbing;       // dragging the filmstrip to move the playhead
    private bool _exporting;
    private bool _closed;
    private bool _exportCancellationRequested;
    private bool _exportCompleted;
    private string? _pendingOutputPath;
    private ComPtr? _activeRender;

    // Filmstrip-timeline trim state (seconds). Replaces the old trim sliders;
    // every edit is run through VideoTrimRange so clamping stays centralized.
    private double _trimStartSec;
    private double _trimEndSec;

    // The slice of the clip the strip is showing. At full zoom this is the whole recording;
    // zoomed in it is a pannable window, which is what makes frame-accurate trimming possible
    // on a long take.
    private TimelineView _view = TimelineView.Full(0);
    private IDisposable? _zoomTween;
    private IReadOnlyList<System.Windows.Media.Imaging.BitmapImage?> _frameImages =
        Array.Empty<System.Windows.Media.Imaging.BitmapImage?>();
    private const int FrameHeight = 54;
    private TimelineView _layoutView;
    private double _layoutWidth;

    // Export resolution choices resolved against this project's real dimensions, so the
    // picker can label the pixels each one produces instead of a bare percentage.
    private IReadOnlyList<VideoResolutionPreset> _resolutions =
        VideoResolutionPresets.For(1920, 1080);
    private long _sourceBytes;
    private string? _chosenFolder;      // remembered for the session when "Choose folder…" is used
    private int _lastDestinationIndex;  // to restore the picker when a folder choice is cancelled

    // Drag handles are 16px wide; the accent bar sits on their inner edge so the
    // selection spans from the start-thumb's right edge to the end-thumb's left.
    private const double ThumbWidth = 16;

    public VideoEditorWindow(string mp4Path, SettingsService settings, HistoryService history,
        System.Drawing.Rectangle? targetWorkingArea = null)
    {
        if (Application.Current is null) ThemeResources.EnsureLoaded(Resources);
        InitializeComponent();
        MonitorPlacement.ForRegion(targetWorkingArea).CenterOnOpen(this);
        _mp4Path = mp4Path;
        _settings = settings;
        _history = history;
        Title = $"WinShot — Edit {Path.GetFileName(mp4Path)}";
        UpdateOutputSummary();

        _seekTimer.Tick += (_, _) => FlushSeek();
        _positionTimer.Tick += OnPositionTimer;
        Closed += (_, _) =>
        {
            _closed = true;
            _zoomTween?.Dispose();
            _zoomTween = null;
            _positionTimer.Stop();
            _seekTimer.Stop();
            _pendingSeek = null;
            _filmstripCancellation?.Cancel();
            FilmstripItems.Items.Clear();
            _frameImages = Array.Empty<BitmapImage?>();
            RequestExportCancellation();
            ClosePreview();
            MemoryCleanup.Request();
        };

        StatusText.Text = "Loading preview…";
        Dispatcher.BeginInvoke(
            DispatcherPriority.ContextIdle,
            new Action(OpenPreviewSafely));
        DarkTitleBar.Apply(this);
    }

    private void ClosePreview()
    {
        _positionTimer.Stop();
        _seekTimer.Stop();
        _pendingSeek = null;
        _playing = _scrubbing = false;
        BtnPlay.Content = "Play";
        try { Media.Close(); Media.Source = null; }
        catch (Exception ex) { Log.Error("Failed to close media preview", ex); }
    }

    /// <summary>Loads (or reloads) the source into the preview and shows the first frame.</summary>
    private void OpenPreview()
    {
        Media.Source = new Uri(_mp4Path);
        Media.Volume = VolumeSlider?.Value ?? 1.0;
        Media.IsMuted = MuteCheck?.IsChecked == true;
        // Play+Pause forces MediaElement to render the first frame instead of staying black.
        Media.Play();
        Media.Pause();
        _playing = false;
        BtnPlay.Content = "Play";
        _positionTimer.Stop();
    }

    private void OpenPreviewSafely()
    {
        if (_closed)
            return;

        try { OpenPreview(); }
        catch (Exception ex)
        {
            PreviewFailed(ex);
        }
    }

    // ---- preview ----

    private void OnMediaOpened(object sender, RoutedEventArgs e)
    {
        if (_closed || _exporting || Media.Source is null) return;
        if (Media.NaturalDuration.HasTimeSpan)
            _durationSec = Media.NaturalDuration.TimeSpan.TotalSeconds;
        if (_durationSec <= 0)
        {
            StatusText.Text = "The video has no playable duration.";
            return;
        }
        if (!_trimInitialized && StatusText.Text == "Loading preview…") StatusText.Text = "";
        PopulateResolutions();
        if (!_trimInitialized)
        {
            _trimInitialized = true;
            _trimStartSec = 0;
            _trimEndSec = Math.Max(0.1, _durationSec);
            _view = TimelineView.Full(_durationSec);
            UpdateTrimUi();
        }
        if (_frameImages.Count == 0 && _filmstripTask.IsCompleted)
            _filmstripTask = BuildFilmstripAsync();
        SeekTo(_position);
        UpdateOutputSummary();
        UpdateTimeLabel();
    }

    /// <summary>
    /// Rebuilds the resolution picker against the source's real dimensions, keeping whatever the
    /// user had selected. It always rebuilds: the old "skip when the list matches" guard compared
    /// the resolved presets against the <c>_resolutions</c> seed rather than against the combo,
    /// so a 1920x1080 source — the seed's own size — kept the XAML's single "Original"
    /// placeholder while 75%, 50% and 720p sat in a list nothing could show.
    /// </summary>
    private void PopulateResolutions()
    {
        if (ResolutionCombo is null || Media is null)
            return;

        var resolved = VideoResolutionPresets.For(
            (uint)Math.Max(0, Media.NaturalVideoWidth),
            (uint)Math.Max(0, Media.NaturalVideoHeight));

        int selected = Math.Max(0, ResolutionCombo.SelectedIndex);
        _resolutions = resolved;
        ResolutionCombo.Items.Clear();
        foreach (VideoResolutionPreset preset in resolved)
            ResolutionCombo.Items.Add(new ComboBoxItem { Content = preset.Label });
        ResolutionCombo.SelectedIndex = Math.Min(selected, resolved.Count - 1);
    }

    private VideoResolutionPreset SelectedResolution =>
        _resolutions[Math.Clamp(ResolutionCombo?.SelectedIndex ?? 0, 0, _resolutions.Count - 1)];

    private void OnMediaEnded(object sender, RoutedEventArgs e)
    {
        if (_closed || _exporting || !_playing) return;
        PausePreview();
        SeekTo(_trimEndSec);
    }

    private void OnMediaFailed(object sender, ExceptionRoutedEventArgs e)
    {
        if (_closed || _exporting || Media.Source is null) return;
        PreviewFailed(e.ErrorException);
    }

    private void PreviewFailed(Exception ex)
    {
        Log.Error($"Video preview failed for {_mp4Path}", ex);
        ClosePreview();
        StatusText.Text = _durationSec > 0 ? "Preview unavailable. You can still export." :
            "Cannot open this video. Check the file and reopen it.";
    }

    private void PausePreview()
    {
        if (!_playing) return;
        _positionTimer.Stop();
        _playing = false;
        BtnPlay.Content = "Play";
        try { Media.Pause(); }
        catch (Exception ex) { PreviewFailed(ex); }
    }

    private void OnPlayPause(object sender, RoutedEventArgs e)
    {
        if (_closed || _exporting || _durationSec <= 0 || Media.Source is null) return;
        if (_playing) { PausePreview(); return; }
        FlushSeek();
        if (_position < _trimStartSec || _position >= _trimEndSec)
            SeekTo(_trimStartSec);
        try
        {
            Media.Play();
            _playing = true;
            BtnPlay.Content = "Pause";
            _positionTimer.Start();
        }
        catch (Exception ex) { PreviewFailed(ex); }
    }

    private void OnWindowKeyDown(object sender, KeyEventArgs e)
    {
        if (_closed) return;
        if (e.Key == Key.Escape && _exporting)
        {
            CancelExport();
            e.Handled = true;
            return;
        }

        if (e.Key == Key.E && Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
        {
            if (!_exporting)
                _ = RunExportAsync(trimOnly: false);
            e.Handled = true;
            return;
        }

        if (Keyboard.FocusedElement is ComboBox or Slider || Keyboard.Modifiers.HasFlag(ModifierKeys.Alt))
            return;
        if (e.Key == Key.Space && Keyboard.FocusedElement is not System.Windows.Controls.Primitives.ButtonBase)
        {
            if (!e.IsRepeat) OnPlayPause(BtnPlay, new RoutedEventArgs());
            e.Handled = true;
        }
        else if (!e.Handled) OnTimelineKeyDown(sender, e);
    }

    private void OnPositionTimer(object? sender, EventArgs e)
    {
        if (!_playing || _closed || _exporting) return;
        try
        {
            _position = Media.Position.TotalSeconds;
            if (_position >= _trimEndSec)
            {
                PausePreview();
                SeekTo(_trimEndSec);
                return;
            }
            if (_position > _view.EndSeconds || _position < _view.StartSeconds)
            {
                _view = _view.Panned(_position - _view.StartSeconds, _durationSec);
                UpdateTrimUi();
            }
            UpdatePlayhead();
            UpdateTimeLabel();
        }
        catch (Exception ex) { PreviewFailed(ex); }
    }

    private void UpdateTimeLabel() =>
        TimeLabel.Text = $"{FormatTime(_position)} / {FormatTime(_durationSec)}";

    private static string FormatTime(double seconds)
    {
        if (seconds < 0 || double.IsNaN(seconds)) seconds = 0;
        var t = TimeSpan.FromSeconds(seconds);
        return $"{(int)t.TotalMinutes}:{t.Seconds:00}.{t.Milliseconds:000}";
    }

    // ---- filmstrip trim timeline ----

    /// <summary>Usable horizontal span of the track (px) the playhead and thumbs map onto.</summary>
    private double TimelineSpan => Math.Max(1, TimelineCanvas.ActualWidth - ThumbWidth * 2);

    /// <summary>Maps a position in seconds to an x offset (px) on the timeline canvas, through
    /// whatever slice of the clip is currently in view.</summary>
    private double SecondsToX(double seconds) =>
        ThumbWidth + (_view.ToFraction(seconds) * TimelineSpan);

    /// <summary>Unclamped sibling of <see cref="SecondsToX"/>, so a thumbnail that starts off
    /// the left edge is drawn partly off the strip instead of piling up against it.</summary>
    private double SecondsToXUnclamped(double seconds) =>
        ThumbWidth + ((seconds - _view.StartSeconds) / _view.Span * TimelineSpan);

    /// <summary>Maps an x offset (px) on the timeline back to seconds.</summary>
    private double XToSeconds(double x) =>
        _view.ToSeconds((x - ThumbWidth) / TimelineSpan);

    private void OnTimelineSizeChanged(object sender, SizeChangedEventArgs e) => UpdateTrimUi();

    private void OnTimelineClicked(object sender, System.Windows.Input.MouseButtonEventArgs e)
    {
        if (_exporting || _durationSec <= 0) return;
        // Clicking the empty track scrubs the preview (handles capture their own drags).
        if (e.OriginalSource is FrameworkElement fe &&
            (ReferenceEquals(fe, TrimStartThumb) || ReferenceEquals(fe, TrimEndThumb)))
            return;

        // The filmstrip IS the scrub control now, so the press starts a drag rather than
        // making a single jump — the separate position slider above it said the same thing
        // twice and neither one showed where the trim range was.
        TimelineTrack.Focus();
        _scrubbing = TimelineTrack.CaptureMouse();
        ScrubTo(e.GetPosition(TimelineCanvas).X);
    }

    private void OnTimelineDragScrub(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_scrubbing || _exporting || _durationSec <= 0) return;
        ScrubTo(e.GetPosition(TimelineCanvas).X);
    }

    /// <summary>
    /// The filmstrip replaced the position slider, so it has to carry the keyboard seek the
    /// slider had: arrows step, Home/End jump, and +/-/0 work the zoom the wheel otherwise
    /// owns alone. Without this the frame-accurate trimming the timeline exists for was
    /// unreachable without a mouse.
    /// </summary>
    private void OnTimelineKeyDown(object sender, KeyEventArgs e)
    {
        if (_exporting || _durationSec <= 0)
            return;

        double step = Keyboard.Modifiers.HasFlag(ModifierKeys.Control) ? 5
            : Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) ? 1
            : 1 / _sourceFps;

        switch (e.Key)
        {
            case Key.Left:
                SeekTo(_position - step);
                break;
            case Key.Right:
                SeekTo(_position + step);
                break;
            case Key.Home:
                SeekTo(_trimStartSec);
                break;
            case Key.End:
                SeekTo(_trimEndSec);
                break;
            case Key.I when Keyboard.Modifiers == ModifierKeys.None:
                var start = VideoTrimRange.FromStart(_position, _trimEndSec, _durationSec);
                ApplyTrimRange(start, start.StartSeconds);
                break;
            case Key.O when Keyboard.Modifiers == ModifierKeys.None:
                var end = VideoTrimRange.FromEnd(_trimStartSec, _position, _durationSec);
                ApplyTrimRange(end, end.EndSeconds);
                break;
            case Key.OemPlus:
            case Key.Add:
                ZoomTimeline(TimelineView.WheelZoomFactor);
                break;
            case Key.OemMinus:
            case Key.Subtract:
                ZoomTimeline(1 / TimelineView.WheelZoomFactor);
                break;
            case Key.D0:
            case Key.NumPad0:
                OnZoomFit(TimelineTrack, new RoutedEventArgs());
                break;
            default:
                return;
        }

        e.Handled = true;
    }

    /// <summary>Zooms about the playhead — the keyboard has no pointer to zoom about.</summary>
    private void ZoomTimeline(double factor)
    {
        _zoomTween?.Dispose();
        _zoomTween = null;
        _view = _view.Zoomed(factor, _position, _durationSec);
        UpdateTrimUi();
    }

    private void OnTimelineScrubReleased(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_scrubbing) return;
        _scrubbing = false;
        FlushSeek();
        if (TimelineTrack.IsMouseCaptured)
            TimelineTrack.ReleaseMouseCapture();
    }

    private void ScrubTo(double x)
    {
        // Keep the full clip reachable so I/O can extend a previous trim.
        double seconds = XToSeconds(x);
        double tolerance = Math.Min(_view.Span * 4 / TimelineSpan, .1);
        if (Math.Abs(seconds - _trimStartSec) <= tolerance) seconds = _trimStartSec;
        else if (Math.Abs(seconds - _trimEndSec) <= tolerance) seconds = _trimEndSec;
        SeekTo(seconds, _scrubbing);
    }

    private void OnTrimCompleted(object sender, System.Windows.Controls.Primitives.DragCompletedEventArgs e) =>
        FlushSeek();

    private void SeekTo(double seconds, bool dragging = false)
    {
        if (_closed || _exporting) return;
        PausePreview();
        _zoomTween?.Dispose();
        _zoomTween = null;
        double target = Math.Clamp(seconds, 0, _durationSec);
        if (_position != target || !dragging)
        {
            _position = target;
            _pendingSeek = target;
            if (dragging)
            {
                if (!_seekTimer.IsEnabled) _seekTimer.Start();
            }
            else FlushSeek();
        }
        var view = _view.Containing(target, _durationSec);
        if (view != _view)
        {
            _view = view;
            UpdateTrimUi();
        }
        UpdatePlayhead();
        UpdateTimeLabel();
    }

    private void FlushSeek()
    {
        _seekTimer.Stop();
        if (_pendingSeek is not double target) return;
        _pendingSeek = null;
        if (_closed || _exporting || Media.Source is null) return;
        try { Media.Position = TimeSpan.FromSeconds(target); }
        catch (Exception ex) { PreviewFailed(ex); }
    }

    /// <summary>
    /// The wheel zooms the strip about the pointer; Shift pans instead. Direct manipulation, so
    /// it lands on the frame rather than easing — the pointer has to stay on the moment it is
    /// pointing at. The animated move is the Fit button, which is a command, not a drag.
    /// </summary>
    private void OnTimelineWheel(object sender, System.Windows.Input.MouseWheelEventArgs e)
    {
        if (_exporting || _durationSec <= 0 || e.Delta == 0)
            return;

        _zoomTween?.Dispose();
        _zoomTween = null;
        int notches = Math.Sign(e.Delta);
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
        {
            _view = _view.Panned(-notches * _view.Span * 0.15, _durationSec);
        }
        else
        {
            double factor = notches > 0 ? TimelineView.WheelZoomFactor : 1 / TimelineView.WheelZoomFactor;
            _view = _view.Zoomed(factor, XToSeconds(e.GetPosition(TimelineCanvas).X), _durationSec);
        }

        UpdateTrimUi();
        e.Handled = true;
    }

    /// <summary>Zooms back out to the whole clip. Unlike the wheel this is a command with no
    /// finger on it, so it eases rather than cutting.</summary>
    private void OnZoomFit(object sender, RoutedEventArgs e)
    {
        if (_durationSec <= 0)
            return;

        TimelineView from = _view;
        TimelineView to = TimelineView.Full(_durationSec);
        _zoomTween?.Dispose();
        _zoomTween = Motion.Run(
            Motion.SwapMs,
            Motion.EaseOutCubic,
            amount =>
            {
                if (_closed)
                    return;
                _view = TimelineView.Lerp(from, to, amount);
                UpdateTrimUi();
            },
            () => _zoomTween = null);
    }

    private void OnTrimStartDrag(object sender, System.Windows.Controls.Primitives.DragDeltaEventArgs e)
    {
        if (_closed || _exporting || _durationSec <= 0) return;
        double newX = Canvas.GetLeft(TrimStartThumb) + ThumbWidth + e.HorizontalChange;
        double requested = XToSeconds(newX);
        var range = VideoEditorInteraction.AdjustTrimStart(
            _trimStartSec, _trimEndSec, _durationSec, requested - _trimStartSec);
        ApplyTrimRange(range, range.StartSeconds, dragging: true);
    }

    private void OnTrimEndDrag(object sender, System.Windows.Controls.Primitives.DragDeltaEventArgs e)
    {
        if (_closed || _exporting || _durationSec <= 0) return;
        double newX = Canvas.GetLeft(TrimEndThumb) + e.HorizontalChange;
        double requested = XToSeconds(newX);
        var range = VideoEditorInteraction.AdjustTrimEnd(
            _trimStartSec, _trimEndSec, _durationSec, requested - _trimEndSec);
        ApplyTrimRange(range, range.EndSeconds, dragging: true);
    }

    private void OnTrimStartKeyDown(object sender, KeyEventArgs e)
    {
        if (_exporting || _durationSec <= 0) return;

        VideoTrimRange range;
        if (e.Key == Key.Home)
        {
            range = VideoTrimRange.FromStart(0, _trimEndSec, _durationSec);
        }
        else if (e.Key == Key.End)
        {
            range = VideoTrimRange.FromStart(
                _trimEndSec - VideoTrimRange.MinimumDurationSeconds,
                _trimEndSec,
                _durationSec);
        }
        else if (TryGetTrimDirection(e.Key, out double direction))
        {
            double step = VideoEditorInteraction.TrimStepSeconds(
                Keyboard.Modifiers.HasFlag(ModifierKeys.Shift),
                Keyboard.Modifiers.HasFlag(ModifierKeys.Control));
            range = VideoEditorInteraction.AdjustTrimStart(
                _trimStartSec, _trimEndSec, _durationSec, direction * step);
        }
        else
        {
            return;
        }

        ApplyTrimRange(range, range.StartSeconds);
        e.Handled = true;
    }

    private void OnTrimEndKeyDown(object sender, KeyEventArgs e)
    {
        if (_exporting || _durationSec <= 0) return;

        VideoTrimRange range;
        if (e.Key == Key.Home)
        {
            range = VideoTrimRange.FromEnd(
                _trimStartSec,
                _trimStartSec + VideoTrimRange.MinimumDurationSeconds,
                _durationSec);
        }
        else if (e.Key == Key.End)
        {
            range = VideoTrimRange.FromEnd(_trimStartSec, _durationSec, _durationSec);
        }
        else if (TryGetTrimDirection(e.Key, out double direction))
        {
            double step = VideoEditorInteraction.TrimStepSeconds(
                Keyboard.Modifiers.HasFlag(ModifierKeys.Shift),
                Keyboard.Modifiers.HasFlag(ModifierKeys.Control));
            range = VideoEditorInteraction.AdjustTrimEnd(
                _trimStartSec, _trimEndSec, _durationSec, direction * step);
        }
        else
        {
            return;
        }

        ApplyTrimRange(range, range.EndSeconds);
        e.Handled = true;
    }

    private static bool TryGetTrimDirection(Key key, out double direction)
    {
        direction = key switch
        {
            Key.Left => -1,
            Key.Right => 1,
            _ => 0,
        };
        return direction != 0;
    }

    private void ApplyTrimRange(VideoTrimRange range, double previewSeconds, bool dragging = false)
    {
        _trimStartSec = range.StartSeconds;
        _trimEndSec = range.EndSeconds;
        // Nudging a handle off the visible slice would leave it un-nudgeable.
        _view = _view.Containing(previewSeconds, _durationSec);
        SeekTo(previewSeconds, dragging);
        UpdateTrimUi();
    }

    /// <summary>Repositions the thumbs, dimmers, selection border, and labels to match the trim range.</summary>
    private void UpdateTrimUi()
    {
        if (TimelineTrack is null || TrimStartThumb is null || TrimEndThumb is null)
            return; // XAML init order

        double startX = SecondsToX(_trimStartSec); // inner edge of the kept region
        double endX = SecondsToX(_trimEndSec);
        double height = Math.Max(0, TimelineTrack.ActualHeight - 2);

        // Thumbs are anchored so their accent bar sits on the selection boundary.
        Canvas.SetLeft(TrimStartThumb, startX - ThumbWidth);
        Canvas.SetLeft(TrimEndThumb, endX);
        TrimStartThumb.Height = height;
        TrimEndThumb.Height = height;

        LeftDim.Width = Math.Max(0, startX);
        LeftDim.Height = height;
        Canvas.SetLeft(RightDim, endX);
        RightDim.Width = Math.Max(0, TimelineCanvas.ActualWidth - endX);
        RightDim.Height = height;

        Canvas.SetLeft(SelectionBorder, startX);
        SelectionBorder.Width = Math.Max(0, endX - startX);
        SelectionBorder.Height = height;

        UpdateExportButtons();
        if (TrimStartLabel is not null) TrimStartLabel.Text = $"In {FormatTime(_trimStartSec)}";
        if (TrimEndLabel is not null) TrimEndLabel.Text = $"Out {FormatTime(_trimEndSec)}";
        if (TrimRangeLabel is not null) TrimRangeLabel.Text = FormatTime(Math.Max(0, _trimEndSec - _trimStartSec));

        UpdateOutputSummary(); // the estimate is a function of the trimmed duration
        if (BtnZoomFit is not null)
        {
            BtnZoomFit.Visibility = _durationSec > 0 && !_view.IsFull(_durationSec)
                ? Visibility.Visible
                : Visibility.Collapsed;
        }
        LayOutFilmstrip();
        UpdatePlayhead();
    }

    private void UpdatePlayhead()
    {
        if (Playhead is null || TimelineTrack is null) return;
        Canvas.SetLeft(Playhead, SecondsToX(_position) - 1);
        Playhead.Height = Math.Max(0, TimelineTrack.ActualHeight - 4);
    }

    private async Task BuildFilmstripAsync()
    {
        using var cancellation = new CancellationTokenSource();
        _filmstripCancellation = cancellation;
        var token = cancellation.Token;
        double duration = _durationSec;
        try
        {
            var strip = await Task.Run(() =>
            {
                // Keep the reader, frame conversion and disposal on one worker.
                using var reader = new VideoFrameReader(_mp4Path);
                int width = Math.Clamp((int)Math.Round((double)FrameHeight * reader.Width / reader.Height), 1, 512);
                var images = new BitmapImage?[8];
                for (int i = 0; i < images.Length; i++)
                {
                    token.ThrowIfCancellationRequested();
                    var time = TimeSpan.FromSeconds(duration * (i + .5) / images.Length);
                    try
                    {
                        using var frame = reader.Frame(time, width, FrameHeight);
                        using var ms = new MemoryStream();
                        frame.Save(ms, System.Drawing.Imaging.ImageFormat.Bmp);
                        ms.Position = 0;
                        var bitmap = new BitmapImage();
                        bitmap.BeginInit();
                        bitmap.CacheOption = BitmapCacheOption.OnLoad;
                        bitmap.StreamSource = ms;
                        bitmap.EndInit();
                        bitmap.Freeze();
                        images[i] = bitmap;
                    }
                    catch (Exception ex) { Log.Error("Failed to render a filmstrip frame", ex); }
                }
                return (images, reader.FrameRate);
            }, token);
            if (_closed || token.IsCancellationRequested) return;
            _frameImages = strip.images;
            _sourceFps = strip.FrameRate;
            _layoutWidth = -1;
            LayOutFilmstrip();
            UpdateOutputSummary();
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception ex) { Log.Error("Failed to build the video filmstrip", ex); }
        finally { _filmstripCancellation = null; }
    }

    /// <summary>
    /// Lays the sampled frames across the strip at the times they were taken from, mapped
    /// through the current view — so zooming in stretches the tiles that are still on screen
    /// instead of re-sampling a video that may no longer be open.
    /// </summary>
    private void LayOutFilmstrip()
    {
        if (FilmstripItems is null || TimelineTrack is null)
            return;

        if (_layoutWidth == TimelineCanvas.ActualWidth && _layoutView == _view) return;
        _layoutWidth = TimelineCanvas.ActualWidth;
        _layoutView = _view;
        FilmstripItems.Items.Clear();
        if (_frameImages.Count == 0 || _durationSec <= 0)
            return;

        double slice = _durationSec / _frameImages.Count;
        for (int i = 0; i < _frameImages.Count; i++)
        {
            if (_frameImages[i] is null)
                continue;

            double startSeconds = i * slice;
            double left = SecondsToXUnclamped(startSeconds);
            double right = SecondsToXUnclamped(startSeconds + slice);
            if (right <= 0 || left >= TimelineCanvas.ActualWidth)
                continue; // scrolled out of the visible slice

            var image = new System.Windows.Controls.Image
            {
                Source = _frameImages[i],
                Width = Math.Max(1, right - left) + 1, // +1 avoids hairline gaps between tiles
                Height = FrameHeight,
                Stretch = System.Windows.Media.Stretch.UniformToFill,
            };
            Canvas.SetLeft(image, left);
            Canvas.SetTop(image, 0);
            FilmstripItems.Items.Add(image);
        }
    }

    // ---- audio controls ----

    private void OnMuteChanged(object sender, RoutedEventArgs e)
    {
        if (_closed) return;
        if (Media is not null)
        {
            try { Media.IsMuted = MuteCheck.IsChecked == true; }
            catch (Exception ex) { PreviewFailed(ex); }
        }
        UpdateOutputSummary();
    }

    private void OnVolumeChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_closed || Media is null) return;
        try { Media.Volume = VolumeSlider.Value; }
        catch (Exception ex) { PreviewFailed(ex); }
    }

    private void OnOutputSettingsChanged(object sender, RoutedEventArgs e) => UpdateOutputSummary();

    /// <summary>
    /// Trim-only is offered only once the handles have actually moved, and the primary stops
    /// promising a trim it is not making.
    /// </summary>
    private void UpdateExportButtons()
    {
        if (BtnExport is null || BtnTrimOnly is null)
            return;

        bool hasTrim = VideoExportLabels.HasTrim(_trimStartSec, _trimEndSec, _durationSec);
        BtnExport.Content = VideoExportLabels.PrimaryLabel(hasTrim);
        System.Windows.Automation.AutomationProperties.SetHelpText(
            BtnExport, VideoExportLabels.PrimaryHelp(hasTrim) + " Keyboard shortcut: Control E.");
        BtnTrimOnly.Visibility = hasTrim && !_exporting ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnDestinationChanged(object sender, SelectionChangedEventArgs e)
    {
        if (DestinationCombo is null)
            return;

        if (DestinationCombo.SelectedIndex != VideoExportDestination.ChooseFolder)
        {
            _lastDestinationIndex = DestinationCombo.SelectedIndex;
            return;
        }

        using var dialog = new System.Windows.Forms.FolderBrowserDialog
        {
            Description = "Choose where the exported video is saved",
            UseDescriptionForTitle = true,
            SelectedPath = Directory.Exists(_chosenFolder)
                ? _chosenFolder!
                : Path.GetDirectoryName(_mp4Path) ?? "",
        };
        if (dialog.ShowDialog() == System.Windows.Forms.DialogResult.OK)
        {
            _chosenFolder = dialog.SelectedPath;
            // Say where it is going rather than leaving the picker on the verb.
            ((ComboBoxItem)DestinationCombo.Items[VideoExportDestination.ChooseFolder]!).Content =
                Path.GetFileName(_chosenFolder.TrimEnd(Path.DirectorySeparatorChar));
            _lastDestinationIndex = VideoExportDestination.ChooseFolder;
        }
        else
        {
            // Cancelling the browser must not silently change where the file goes.
            DestinationCombo.SelectedIndex = _lastDestinationIndex;
        }
    }

    private void UpdateOutputSummary()
    {
        if (OutputSummaryText is null || ResolutionCombo is null || QualityCombo is null ||
            FrameRateCombo is null || MuteCheck is null || MonoCheck is null)
            return;

        VideoResolutionPreset preset = SelectedResolution;
        var video = VideoExportVideoSettings.FromSize(
            preset.Width,
            preset.Height,
            sourceFrameRate: _sourceFps,
            QualityCombo.SelectedIndex,
            FrameRateCombo.SelectedIndex);

        string quality = SelectedComboText(QualityCombo, "High");
        string frameRate = FrameRateCombo.SelectedIndex == 0
            ? $"{_sourceFps:0.##} FPS" : SelectedComboText(FrameRateCombo, "Source") + " FPS";
        bool muted = MuteCheck.IsChecked == true;
        string audio = muted
            ? "Muted"
            : MonoCheck.IsChecked == true ? "Mono" : "Audio";

        // Recomputed on every quality, size, frame-rate and trim change, because the whole
        // point of an estimate is that it moves when the thing it estimates moves.
        double seconds = _durationSec > 0 ? Math.Max(0, _trimEndSec - _trimStartSec) : 0;
        long estimate = VideoExportEstimate.Bytes(
            video.Bitrate,
            muted ? 0 : VideoExportEstimate.AudioBitrate,
            seconds);
        string size = estimate > 0 ? $"~{VideoExportEstimate.FormatBytes(estimate)}  ·  " : "";
        OutputSummaryText.Text =
            $"{size}{video.Width} × {video.Height}  ·  {quality}  ·  {frameRate}  ·  {audio}";
    }

    /// <summary>The size it really came out at, and how that compares to the source — the
    /// estimate above is a promise, and this is the receipt.</summary>
    private string DescribeSavedSize(string savedPath)
    {
        try
        {
            long saved = new FileInfo(savedPath).Length;
            if (saved <= 0)
                return "";
            string? ratio = VideoExportEstimate.ComparedToSource(saved, SourceBytes());
            return ratio is null
                ? $" — {VideoExportEstimate.FormatBytes(saved)}"
                : $" — {VideoExportEstimate.FormatBytes(saved)}, {ratio}";
        }
        catch (Exception ex)
        {
            Log.Error("Could not read the exported video size", ex);
            return "";
        }
    }

    private long SourceBytes()
    {
        if (_sourceBytes != 0)
            return _sourceBytes;
        try { _sourceBytes = new FileInfo(_mp4Path).Length; }
        catch (Exception ex)
        {
            Log.Error("Could not read the source video size", ex);
            _sourceBytes = -1;
        }
        return _sourceBytes;
    }

    private static string SelectedComboText(ComboBox combo, string fallback) =>
        (combo.SelectedItem as ComboBoxItem)?.Content?.ToString() ?? fallback;

    // ---- export ----

    private void OnExport(object sender, RoutedEventArgs e) => _ = RunExportAsync(trimOnly: false);

    private void OnTrimOnly(object sender, RoutedEventArgs e) => _ = RunExportAsync(trimOnly: true);

    /// <param name="trimOnly">Cut to the trimmed range keeping the source encoding — no
    /// re-compression, and a fraction of the time.</param>
    private async Task RunExportAsync(bool trimOnly)
    {
        if (_closed || _exporting) return;
        if (_durationSec <= 0)
        {
            if (Media.Source is null) return;
            StatusText.Text = "Video is still loading — try again in a moment.";
            return;
        }
        var trimRange = VideoTrimRange.Normalize(_trimStartSec, _trimEndSec, _durationSec);
        if (!trimRange.IsExportable)
        {
            StatusText.Text = "Trim range is empty — nothing to export.";
            return;
        }

        if (trimOnly && !VideoExportLabels.HasTrim(_trimStartSec, _trimEndSec, _durationSec))
        {
            StatusText.Text = "Move a trim handle first, or use Convert.";
            return;
        }

        _exporting = true;
        _exportCancellationRequested = false;
        _exportCompleted = false;
        _pendingOutputPath = null;
        try
        {
            SetExportUiState(exporting: true);
            ExportProgress.Value = 0;
            StatusText.Text = "Preparing export…";
            ClosePreview();
            _filmstripCancellation?.Cancel();
            await _filmstripTask;
            ThrowIfExportCanceled();
            await RenderAsync(trimOnly, trimRange);
            ThrowIfExportCanceled();
            string savedPath = _pendingOutputPath!;
            _exportCompleted = true;
            _pendingOutputPath = null;

            // History is written AFTER the replace choice, so replacing never leaves an entry
            // pointing at a file that was moved out from under it.
            savedPath = OfferReplaceOriginal(savedPath);
            string finalPath = savedPath;
            _ = Task.Run(() =>
            {
                try { _history.AddFile(finalPath); }
                catch (Exception ex) { Log.Error("Failed to add edited video to history", ex); }
            });

            StatusText.Text = $"Saved {Path.GetFileName(savedPath)}{DescribeSavedSize(savedPath)}";
            Log.Info($"Edited video exported to {savedPath}");
            var area = MonitorPlacement.ForWindow(this).WorkingArea;
            RecordingCompletionOverlay.Show(
                savedPath,
                _settings,
                onEdit: () => new VideoEditorWindow(finalPath, _settings, _history, area).Show(),
                targetWorkingArea: area);
        }
        catch (Exception ex) when (_exportCompleted)
        {
            Log.Error("Video saved but completion UI failed", ex);
            if (!_closed) StatusText.Text = "Video saved. Could not show the completion card.";
        }
        catch (Exception ex) when (VideoEditorInteraction.IsCancellation(ex) || _exportCancellationRequested)
        {
            string? partialPath = _pendingOutputPath;
            bool removed = await DeletePartialOutputAndLogAsync(partialPath);
            if (!_closed)
            {
                StatusText.Text = removed
                    ? "Export canceled. No partial file was kept."
                    : $"Export canceled, but WinShot could not remove {Path.GetFileName(partialPath)}. Delete that partial file before retrying.";
            }
        }
        catch (Exception ex)
        {
            Log.Error($"Video export failed for {_mp4Path}", ex);
            string? partialPath = _pendingOutputPath;
            bool removed = await DeletePartialOutputAndLogAsync(partialPath);
            if (!_closed)
            {
                string message = VideoEditorInteraction.ExportFailureMessage(ex);
                if (!removed && partialPath is not null)
                    message += $" WinShot could not remove the partial file: {partialPath}";
                StatusText.Text = "Export failed. Review the message and try again.";
                ThemedMessageDialog.Show(this, "Export failed", message);
            }
        }
        finally
        {
            _activeRender = null;
            _exporting = false;
            _pendingOutputPath = null;
            if (!_closed)
            {
                SetExportUiState(exporting: false);
                OpenPreviewSafely();
            }
        }
    }

    // Dispose every native reference before offering to move or replace either file.
    private async Task RenderAsync(bool trimOnly, VideoTrimRange trimRange)
    {
        using var srcFile = await FileAsync(_mp4Path);
        ThrowIfExportCanceled();
        using var clip = await NativeVideo.CreateClipAsync(srcFile);
        ThrowIfExportCanceled();
        clip.Set(7, TimeSpan.FromSeconds(trimRange.StartSeconds).Ticks);
        clip.Set(9, TimeSpan.FromSeconds(trimRange.TrimFromEndSeconds(_durationSec)).Ticks);
        var audioSettings = VideoExportAudioSettings.FromControls(
            MuteCheck.IsChecked == true,
            VolumeSlider.Value,
            MonoCheck.IsChecked == true);
        clip.Set(19, audioSettings.ClipVolume);

        using var composition = NativeVideo.Compose(clip);
        using var props = clip.Object(21); // GetVideoEncodingProperties
        using var rate = props.Object(12);
        uint denominator = rate.Get<uint>(9);
        double sourceFps = denominator > 0 ? (double)rate.Get<uint>(7) / denominator : 30;
        VideoResolutionPreset preset = SelectedResolution;
        var videoSettings = VideoExportVideoSettings.FromSize(
            preset.Width,
            preset.Height,
            sourceFps,
            QualityCombo.SelectedIndex,
            FrameRateCombo.SelectedIndex);

        // Trim-only keeps the source encoding: the whole point is that nothing is
        // re-compressed, so the size and quality controls do not apply to it.
        using var profile = await NativeVideo.ProfileAsync(srcFile, trimOnly, videoSettings, audioSettings);
        ThrowIfExportCanceled();

        string dir = VideoExportDestination.Resolve(
            DestinationCombo?.SelectedIndex ?? VideoExportDestination.BesideOriginal,
            _mp4Path,
            _settings.Current.SaveFolder,
            _chosenFolder,
            Directory.Exists);
        using var outFile = await NativeVideo.CreateFileAsync(dir, VideoExportDestination.EditedFileName(_mp4Path));
        using var item = outFile.Query("4207A996-CA2F-42F7-BDE8-8B10457A7F30");
        _pendingOutputPath = item.Text(12);
        ThrowIfExportCanceled();

        using var render = NativeVideo.Render(composition, outFile, trimOnly, profile);
        _activeRender = render;
        int previous = -1;
        try
        {
            render.SetHandler<IVideoRenderProgress>(6, new NativeVideo.Progress(progress =>
            {
                if (!double.IsFinite(progress) || Dispatcher.HasShutdownStarted) return;
                int percent = (int)Math.Round(Math.Clamp(progress, 0, 100));
                if (Interlocked.Exchange(ref previous, percent) == percent) return;
                Dispatcher.BeginInvoke(new Action(() =>
                {
                    if (_closed || _exportCancellationRequested || _activeRender != render) return;
                    ExportProgress.Value = percent;
                    StatusText.Text = $"Exporting… {percent}%";
                }));
            }));
            var result = await StatusAsync(render, progress: true);
            ThrowIfExportCanceled();
            if (result != 0) throw new InvalidOperationException($"Render failed: {result}");
        }
        finally { _activeRender = null; }
    }

    /// <summary>
    /// Asks what to do with the file that was just written. Save as new is the primary, so the
    /// default answer never destroys the source. Returns the path the result now lives at.
    /// </summary>
    private string OfferReplaceOriginal(string exportedPath)
    {
        if (string.Equals(exportedPath, _mp4Path, StringComparison.OrdinalIgnoreCase))
            return exportedPath;

        // Two buttons for two outcomes. The old third one ("Save as new video") and the
        // cancel both returned exportedPath, so the user was asked to tell two identical
        // results apart.
        bool replace = ThemedMessageDialog.Confirm(
            this,
            "Export finished",
            $"Saved {Path.GetFileName(exportedPath)}. Replace the original with it, or keep both?",
            confirmLabel: "Replace the original",
            destructive: true,
            cancelLabel: "Keep both");
        if (!replace)
            return exportedPath;

        try
        {
            File.Move(exportedPath, _mp4Path, overwrite: true);
            Log.Info($"Replaced {_mp4Path} with the edited video");
            _sourceBytes = 0;
            _trimInitialized = false;
            _position = _durationSec = _trimStartSec = _trimEndSec = 0;
            _sourceFps = 30;
            ResolutionCombo.SelectedIndex = 0;
            _frameImages = Array.Empty<BitmapImage?>();
            FilmstripItems.Items.Clear();
            return _mp4Path;
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to replace {_mp4Path} with the edited video", ex);
            ThemedMessageDialog.Show(
                this,
                "Could not replace the original",
                $"The edited video was kept as {Path.GetFileName(exportedPath)}. " +
                "The original is still in place — close anything playing it and try again.");
            return exportedPath;
        }
    }

    private void OnCancelExport(object sender, RoutedEventArgs e) => CancelExport();

    private void OnCloseEditor(object sender, RoutedEventArgs e)
    {
        if (!_exporting)
            Close();
    }

    private void CancelExport()
    {
        if (!_exporting || _exportCompleted || _exportCancellationRequested)
            return;

        _exportCancellationRequested = true;
        BtnCancelExport.IsEnabled = false;
        StatusText.Text = "Canceling export…";
        RequestExportCancellation();
    }

    private void RequestExportCancellation()
    {
        if (!_exporting || _exportCompleted)
            return;

        _exportCancellationRequested = true;
        try { _activeRender?.Cancel(); }
        catch (Exception ex) { Log.Error("Failed to request video export cancellation", ex); }
    }

    private void ThrowIfExportCanceled()
    {
        if (_exportCancellationRequested || _closed)
            throw new OperationCanceledException("Video export canceled.");
    }

    private void SetExportUiState(bool exporting)
    {
        BtnExport.IsEnabled = !exporting;
        BtnTrimOnly.IsEnabled = !exporting;
        BtnClose.Visibility = exporting ? Visibility.Collapsed : Visibility.Visible;
        BtnCancelExport.Visibility = exporting ? Visibility.Visible : Visibility.Collapsed;
        BtnCancelExport.IsEnabled = exporting;
        ExportProgress.Visibility = exporting ? Visibility.Visible : Visibility.Collapsed;

        BtnPlay.IsEnabled = !exporting;
        BtnZoomFit.IsEnabled = TimelineTrack.IsEnabled = !exporting;
        ResolutionCombo.IsEnabled = !exporting;
        QualityCombo.IsEnabled = !exporting;
        FrameRateCombo.IsEnabled = !exporting;
        MuteCheck.IsEnabled = !exporting;
        MonoCheck.IsEnabled = !exporting;
        VolumeSlider.IsEnabled = !exporting;
        DestinationCombo.IsEnabled = !exporting;
        UpdateExportButtons();
    }

    private static async Task<bool> DeletePartialOutputAndLogAsync(string? partialPath)
    {
        bool removed = await VideoEditorInteraction.TryDeletePartialOutputAsync(partialPath);
        if (!removed && partialPath is not null)
            Log.Info($"Could not delete partial video export: {partialPath}");
        return removed;
    }
}

/// <summary>Windows.Media.Editing ABI. All trim times are in 100 ns units.</summary>
internal static class NativeVideo
{
    internal static Task<ComPtr> CreateClipAsync(ComPtr file)
    {
        using var factory = Factory("Windows.Media.Editing.MediaClip", "FA402B68-928F-43C4-BC6E-783A1A359656");
        return ResultAsync(factory.Object(7, file.Ptr));
    }

    internal static ComPtr Compose(ComPtr clip)
    {
        var composition = Activate("Windows.Media.Editing.MediaComposition", "2E06E605-DC71-41D6-B837-2D2BC14A2947");
        try
        {
            using var clips = composition.Object(7);
            clips.Set(13, clip.Ptr); // IVector<MediaClip>.Append
            return composition;
        }
        catch { composition.Dispose(); throw; }
    }

    internal static async Task<ComPtr> ProfileAsync(ComPtr source, bool trimOnly,
        VideoExportVideoSettings settings, VideoExportAudioSettings audioSettings)
    {
        using var factory = Factory("Windows.Media.MediaProperties.MediaEncodingProfile", "197F352C-2EDE-4A45-A896-817A4854F8FE");
        if (trimOnly) return await ResultAsync(factory.Object(11, source.Ptr));
        var profile = factory.Indexed(9, 1); // CreateMp4(HD1080p)
        try
        {
            using var video = profile.Object(9);
            video.Set(8, settings.Width);
            video.Set(10, settings.Height);
            video.Set(6, settings.Bitrate);
            using var rate = video.Object(12);
            rate.Set(6, (uint)Math.Round(settings.FrameRate));
            rate.Set(8, 1u);
            using var audio = profile.Object(7);
            if (audioSettings.OutputChannelCount is uint channels && audio.Ptr != 0)
                audio.Set(8, channels);
            return profile;
        }
        catch { profile.Dispose(); throw; }
    }

    internal static async Task<ComPtr> CreateFileAsync(string directory, string name)
    {
        using var factory = Factory("Windows.Storage.StorageFolder", "08F327FF-85D5-48B9-AEE9-28511E339F9F");
        using var path = new HString(directory);
        using var folder = await ResultAsync(factory.Object(6, path.Value));
        using var filename = new HString(name);
        return await ResultAsync(CreateUniqueFile(folder, filename.Value));
    }

    private static unsafe ComPtr CreateUniqueFile(ComPtr folder, nint filename)
    {
        nint ptr;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, int, nint*, int>)folder[7])(
            folder.Ptr, filename, 0, &ptr)); // GenerateUniqueName
        return new(ptr);
    }

    internal static unsafe ComPtr Render(ComPtr composition, ComPtr output, bool trimOnly, ComPtr profile)
    {
        nint ptr;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, int, nint, nint*, int>)composition[16])(
            composition.Ptr, output.Ptr, trimOnly ? 0 : 1, profile.Ptr, &ptr));
        return new(ptr);
    }

    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    internal sealed class Progress(Action<double> report) : IVideoRenderProgress
    {
        public int Invoke(nint operation, double progress)
        {
            try { report(progress); }
            catch (InvalidOperationException) { /* dispatcher is shutting down */ }
            return 0;
        }
    }
}

[System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
[ComVisible(true), Guid("009C6245-0E59-53B0-9FD2-D250E45A00A3"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IVideoRenderProgress
{
    [PreserveSig] int Invoke(nint operation, double progress);
}
