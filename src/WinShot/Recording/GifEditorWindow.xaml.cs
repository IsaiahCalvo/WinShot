using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Recording;

/// <summary>Frame-based preview and editing of WinShot GIF recordings.</summary>
public partial class GifEditorWindow : Window
{
    private const double ThumbWidth = 16;
    private const int FilmstripFrames = 8;
    private const int ThumbHeight = 54;

    private readonly string _gifPath;
    private readonly SettingsService _settings;
    private readonly HistoryService _history;
    private readonly DispatcherTimer _playback = new();
    private readonly CancellationTokenSource _lifetime = new();
    private CancellationTokenSource? _saveCancellation;
    private readonly System.Threading.Channels.Channel<int> _requests =
        System.Threading.Channels.Channel.CreateBounded<int>(new System.Threading.Channels.BoundedChannelOptions(1)
        {
            SingleReader = true,
            FullMode = System.Threading.Channels.BoundedChannelFullMode.DropOldest
        });
    private BitmapSource? _displayed;
    private int _displayedIndex = -1;
    private GifEditOptions _options = new();

    private GifInfo _info;
    private int _first;
    private int _last;
    private int _current;
    private bool _playing;
    private bool _scrubbing;
    private bool _closed;
    private bool _saving;
    /// <summary>A trim already written to disk. Save stays disabled until the range moves,
    /// or a user who missed the completion card clicks it again and gets a second identical
    /// file plus a second history entry.</summary>
    private bool _savedCurrentRange;
    private bool _dismissing;
    private IReadOnlyList<BitmapSource?> _filmstrip = Array.Empty<BitmapSource?>();

    public GifEditorWindow(string gifPath, SettingsService settings, HistoryService history,
        System.Drawing.Rectangle? targetWorkingArea = null)
    {
        if (Application.Current is null) ThemeResources.EnsureLoaded(Resources);
        InitializeComponent();
        PlayPauseIcon.Settings = settings;
        MonitorPlacement.ForRegion(targetWorkingArea).CenterOnOpen(this);
        _gifPath = gifPath;
        _settings = settings;
        _history = history;
        Title = $"WinShot — Edit {Path.GetFileName(gifPath)}";

        _playback.Tick += (_, _) => Step();
        Closed += (_, _) =>
        {
            _closed = true;
            _playback.Stop();
            _playing = false;
            _lifetime.Cancel();
            _requests.Writer.TryComplete();
            _saveCancellation?.Cancel();
            _lifetime.Dispose();
            WindowMotion.StopWaitingPulse(StatusText);
            Preview.Source = _displayed = null;
            FilmstripItems.Items.Clear();
            _filmstrip = Array.Empty<BitmapSource?>();
            MemoryCleanup.Request();
        };

        StatusText.Text = "Loading frames…";
        BtnPlay.IsEnabled = BtnSave.IsEnabled = TimelineTrack.IsEnabled = Options.IsEnabled = false;
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(() =>
        {
            if (!_closed) _ = LoadAsync(_lifetime.Token);
        }));
        DarkTitleBar.Apply(this);
        // The window arrives and leaves the way every other surface in the sweep does.
        Loaded += (_, _) => WindowMotion.PlayEntrance(ShellRoot, ShellScale);
    }

    private async Task LoadAsync(CancellationToken token)
    {
        try
        {
            await Task.Run(() => DecodeAsync(token), token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception ex)
        {
            if (_closed) return;
            Log.Error($"Failed to read {_gifPath}", ex);
            StopPlayback();
            StatusText.Text = "Could not read this GIF. Reopen the original and try again.";
            BtnPlay.IsEnabled = BtnSave.IsEnabled = TimelineTrack.IsEnabled = Options.IsEnabled = false;
        }
    }

    // One decoder owns the source. A drag replaces queued work instead of building
    // a backlog of obsolete full-resolution frame requests.
    private async Task DecodeAsync(CancellationToken token)
    {
        using SD.Image image = SD.Image.FromFile(_gifPath);
        var info = GifEditing.Describe(image);
        if (!info.IsUsable) throw new InvalidDataException("The GIF has no frames.");
        var dimension = new SD.Imaging.FrameDimension(image.FrameDimensionsList[0]);
        BitmapSource Decode(int index, int width, int height)
        {
            token.ThrowIfCancellationRequested();
            image.SelectActiveFrame(dimension, index);
            using var bitmap = new SD.Bitmap(image, width, height);
            var data = bitmap.LockBits(new SD.Rectangle(0, 0, width, height),
                SD.Imaging.ImageLockMode.ReadOnly, SD.Imaging.PixelFormat.Format32bppPArgb);
            try
            {
                var source = BitmapSource.Create(width, height, 96, 96,
                    System.Windows.Media.PixelFormats.Pbgra32, null, data.Scan0, checked(data.Stride * height), data.Stride);
                source.Freeze();
                return source;
            }
            finally { bitmap.UnlockBits(data); }
        }

        var first = Decode(0, info.Width, info.Height);
        await Dispatcher.InvokeAsync(() =>
        {
            if (_closed) return;
            _info = info;
            _last = info.FrameCount - 1;
            SetSavingUi(false);
            StatusText.Text = "";
            Display(0, first);
            UpdateTrimUi();
        }, DispatcherPriority.Normal, token);

        int thumbWidth = Math.Clamp((int)Math.Round((double)ThumbHeight * info.Width / info.Height), 1, 512);
        var frames = new BitmapSource[FilmstripFrames];
        for (int i = 0; i < frames.Length; i++)
            frames[i] = Decode((int)Math.Round((i + 0.5) * (info.FrameCount - 1) / frames.Length), thumbWidth, ThumbHeight);
        await Dispatcher.InvokeAsync(() =>
        {
            if (_closed) return;
            _filmstrip = frames;
            LayOutFilmstrip();
        }, DispatcherPriority.Background, token);

        // Bound retained pixels as well as frame count for high-resolution recordings.
        int capacity = (int)Math.Clamp(32L * 1024 * 1024 / (4L * info.Width * info.Height), 1, 32);
        var cache = new Dictionary<int, BitmapSource> { [0] = first };
        var order = new Queue<int>();
        order.Enqueue(0);
        await foreach (int index in _requests.Reader.ReadAllAsync(token))
        {
            if (!cache.TryGetValue(index, out var source))
            {
                if (cache.Count >= capacity) cache.Remove(order.Dequeue());
                source = Decode(index, info.Width, info.Height);
                cache[index] = source;
                order.Enqueue(index);
            }
            await Dispatcher.InvokeAsync(() =>
            {
                if (!_closed && index == _current) Display(index, source);
            }, DispatcherPriority.Normal, token);
        }
    }

    private int _playOffset;
    private int _completedRepeats;
    private bool _validRepeats = true;

    private void Display(int index, BitmapSource source)
    {
        _displayed = source;
        _displayedIndex = index;
        var rect = _options.Crop(_info);
        Preview.Source = rect.Width == _info.Width && rect.Height == _info.Height ? source :
            new CroppedBitmap(source, new Int32Rect(rect.X, rect.Y, rect.Width, rect.Height));
        FrameLabel.Text = $"{index + 1} / {_info.FrameCount}";
        _playback.Interval = TimeSpan.FromMilliseconds(_options.Delay(_info, index) * 10);
        if (_playing) _playback.Start();
    }

    private void ShowFrame(int index)
    {
        if (_closed || !_info.IsUsable) return;
        _current = Math.Clamp(index, 0, _info.FrameCount - 1);
        UpdatePlayhead();
        if (_displayedIndex != _current)
        {
            _playback.Stop();
            _requests.Writer.TryWrite(_current);
        }
        else if (_playing) _playback.Start();
    }

    private void SyncPlaybackButton()
    {
        PlayPauseIcon.Icon = _playing ? MorphIcon.Pause : MorphIcon.Play;
        PlayPauseLabel.Text = _playing ? "Pause" : "Play";
    }

    private void StopPlayback()
    {
        _playing = false;
        _playback.Stop();
        SyncPlaybackButton();
    }

    private void OnOptionsChanged(object sender, RoutedEventArgs e)
    {
        if (_closed || !_info.IsUsable || _saving) return;
        StopPlayback();
        RepeatCount.Visibility = LoopPolicy.SelectedIndex == 2 ? Visibility.Visible : Visibility.Collapsed;
        ushort repeats = 0;
        _validRepeats = LoopPolicy.SelectedIndex != 2 ||
            (ushort.TryParse(RepeatCount.Text, out repeats) && repeats > 0);
        _options = new GifEditOptions(
            CropCombo.SelectedIndex switch { 1 => 1, 2 => 16d / 9, 3 => 4d / 3, 4 => 9d / 16, _ => 0 },
            ResizeCombo.SelectedIndex switch { 1 => .75, 2 => .5, 3 => .25, _ => 1 },
            FPSCombo.SelectedIndex switch { 1 => 5, 2 => 10, 3 => 15, 4 => 20, 5 => 25, 6 => 30, 7 => 50, _ => 0 },
            SpeedCombo.SelectedIndex switch { 0 => .5, 2 => 1.5, 3 => 2, _ => 1 },
            LoopPolicy.SelectedIndex != 1, LoopCheck.IsChecked == true, repeats);
        MarkEdited();
        if (_displayed is not null) Display(_displayedIndex, _displayed);
        UpdateTrimUi();
    }

    private void MarkEdited()
    {
        _savedCurrentRange = false;
        BtnSave.Content = "Save GIF";
        BtnSave.IsEnabled = _validRepeats;
        StatusText.Text = _validRepeats ? "" : "Enter 1 to 65535 repeats.";
    }

    private void OnPlayPause(object sender, RoutedEventArgs e)
    {
        if (_closed || !_info.IsUsable || _saving || !_validRepeats)
            return;

        if (_playing) { StopPlayback(); return; }
        _playing = true;
        SyncPlaybackButton();
        _completedRepeats = 0;
        _playOffset = _current < _first || _current >= _last ? 0 : _current - _first;
        ShowFrame(_first + _playOffset);
    }

    private void Step()
    {
        if (!_playing || _closed) return;
        if (++_playOffset >= _options.FrameCount(_last - _first + 1))
        {
            if (!_options.Loop || (_options.Repeats > 0 && _completedRepeats >= _options.Repeats))
            {
                StopPlayback();
                return;
            }
            _completedRepeats++;
            _playOffset = 0;
        }
        ShowFrame(_options.FrameAt(_first, _last, _playOffset));
    }

    private void OnWindowKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.S && Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
        {
            OnSave(BtnSave, new RoutedEventArgs());
            e.Handled = true;
            return;
        }

        if (e.Key == Key.Escape)
        {
            if (_saving) CancelSave();
            else Dismiss();
            e.Handled = true;
            return;
        }

        if (_saving || !_info.IsUsable || Keyboard.FocusedElement is TextBox or ComboBox ||
            Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)) return;
        if (e.Key == Key.Space && Keyboard.FocusedElement is not System.Windows.Controls.Primitives.ButtonBase)
        {
            if (!e.IsRepeat) OnPlayPause(BtnPlay, new RoutedEventArgs());
        }
        else if (e.Key == Key.I && Keyboard.Modifiers == ModifierKeys.None) SetRange(_current, _last, true);
        else if (e.Key == Key.O && Keyboard.Modifiers == ModifierKeys.None) SetRange(_first, _current, false);
        else if (TryFrameStep(e, out int step) || e.Key is Key.Home or Key.End)
        {
            StopPlayback();
            ShowFrame(e.Key == Key.Home ? _first : e.Key == Key.End ? _last : _current + step);
        }
        else return;
        e.Handled = true;
    }

    private void LayOutFilmstrip()
    {
        if (FilmstripItems is null || TimelineTrack is null || _filmstrip.Count == 0)
            return;

        FilmstripItems.Items.Clear();
        double span = Math.Max(1, TimelineCanvas.ActualWidth);
        double step = span / _filmstrip.Count;
        for (int i = 0; i < _filmstrip.Count; i++)
        {
            if (_filmstrip[i] is null)
                continue;
            var image = new Image
            {
                Source = _filmstrip[i],
                Width = step + 1, // +1 avoids hairline gaps between tiles
                Height = ThumbHeight,
                Stretch = System.Windows.Media.Stretch.UniformToFill,
            };
            Canvas.SetLeft(image, i * step);
            Canvas.SetTop(image, 0);
            FilmstripItems.Items.Add(image);
        }
    }

    // ---- timeline ----------------------------------------------------------------

    private double TimelineSpan => Math.Max(1, TimelineCanvas.ActualWidth - (ThumbWidth * 2));

    private double FrameToX(int frame)
    {
        double fraction = _info.FrameCount <= 1
            ? 0
            : Math.Clamp(frame / (double)(_info.FrameCount - 1), 0, 1);
        return ThumbWidth + (fraction * TimelineSpan);
    }

    private int XToFrame(double x)
    {
        double fraction = Math.Clamp((x - ThumbWidth) / TimelineSpan, 0, 1);
        return (int)Math.Round(fraction * Math.Max(0, _info.FrameCount - 1));
    }

    private void OnTimelineSizeChanged(object sender, SizeChangedEventArgs e)
    {
        LayOutFilmstrip();
        UpdateTrimUi();
    }

    private void OnTimelineClicked(object sender, MouseButtonEventArgs e)
    {
        if (_saving || !_info.IsUsable) return;
        if (e.OriginalSource is FrameworkElement fe &&
            (ReferenceEquals(fe, TrimStartThumb) || ReferenceEquals(fe, TrimEndThumb)))
            return;

        StopPlayback();
        TimelineTrack.Focus();
        _scrubbing = TimelineTrack.CaptureMouse();
        ShowFrame(XToFrame(e.GetPosition(TimelineCanvas).X));
    }

    private void OnTimelineDragScrub(object sender, MouseEventArgs e)
    {
        if (!_scrubbing || _saving) return;
        ShowFrame(XToFrame(e.GetPosition(TimelineCanvas).X));
    }

    private void OnTimelineScrubReleased(object sender, MouseEventArgs e)
    {
        if (!_scrubbing) return;
        _scrubbing = false;
        if (TimelineTrack.IsMouseCaptured)
            TimelineTrack.ReleaseMouseCapture();
    }

    private void OnTrimStartDrag(object sender, System.Windows.Controls.Primitives.DragDeltaEventArgs e)
    {
        if (!_info.IsUsable) return;
        SetRange(XToFrame(Canvas.GetLeft(TrimStartThumb) + ThumbWidth + e.HorizontalChange), _last, previewFirst: true);
    }

    private void OnTrimEndDrag(object sender, System.Windows.Controls.Primitives.DragDeltaEventArgs e)
    {
        if (!_info.IsUsable) return;
        SetRange(_first, XToFrame(Canvas.GetLeft(TrimEndThumb) + e.HorizontalChange), previewFirst: false);
    }

    private void OnTrimStartKeyDown(object sender, KeyEventArgs e)
    {
        if (!TryFrameStep(e, out int step)) return;
        SetRange(_first + step, _last, previewFirst: true);
        e.Handled = true;
    }

    private void OnTrimEndKeyDown(object sender, KeyEventArgs e)
    {
        if (!TryFrameStep(e, out int step)) return;
        SetRange(_first, _last + step, previewFirst: false);
        e.Handled = true;
    }

    private static bool TryFrameStep(KeyEventArgs e, out int step)
    {
        int direction = e.Key switch { Key.Left => -1, Key.Right => 1, _ => 0 };
        step = direction * (Keyboard.Modifiers.HasFlag(ModifierKeys.Control) ? 50 :
            Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) ? 10 : 1);
        return direction != 0;
    }

    /// <summary>Applies a new kept range, keeping at least one frame and never inverting.</summary>
    private void SetRange(int first, int last, bool previewFirst)
    {
        if (_closed || !_info.IsUsable || _saving || !_validRepeats)
            return;

        StopPlayback();
        int newFirst = Math.Clamp(first, 0, _last);
        int newLast = Math.Clamp(last, newFirst, _info.FrameCount - 1);
        if (_first != newFirst || _last != newLast) MarkEdited();
        _first = newFirst;
        _last = newLast;
        ShowFrame(previewFirst ? _first : _last);
        UpdateTrimUi();
    }

    private void UpdateTrimUi()
    {
        if (!_info.IsUsable || TimelineTrack is null || TrimStartThumb is null || TrimEndThumb is null)
            return;

        double startX = FrameToX(_first);
        double endX = FrameToX(_last);
        double height = Math.Max(0, TimelineTrack.ActualHeight - 2);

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

        int kept = GifTrim.FrameCount((_first, _last));
        TrimStartLabel.Text = $"In {_first + 1}";
        TrimEndLabel.Text = $"Out {_last + 1}";
        TrimRangeLabel.Text = kept == 1 ? "1 frame" : $"{kept} frames";
        var size = _options.Size(_info);
        int outputCount = _options.FrameCount(kept);
        double duration = _options.Duration(_info, _first, _last);
        OutputSummaryText.Text =
            $"{size.Width} × {size.Height}  ·  {100d * outputCount / duration:0.#} FPS  ·  {FormatSeconds(Math.Round(duration) / 100d)}";
        UpdatePlayhead();
    }

    private static string FormatSeconds(double seconds)
    {
        var span = TimeSpan.FromSeconds(Math.Max(0, seconds));
        return $"{(int)span.TotalMinutes}:{span.Seconds:00}.{span.Milliseconds / 10:00}";
    }

    private void UpdatePlayhead()
    {
        if (Playhead is null || TimelineTrack is null)
            return;
        Canvas.SetLeft(Playhead, FrameToX(_current) - 1);
        Playhead.Height = Math.Max(0, TimelineTrack.ActualHeight - 4);
    }

    // ---- save --------------------------------------------------------------------

    private void OnCloseEditor(object sender, RoutedEventArgs e) => Dismiss();

    private void Dismiss()
    {
        if (_saving || _dismissing || _closed) return;
        _dismissing = true;
        WindowMotion.PlayExit(ShellRoot, ShellScale, () => { if (!_closed) Close(); });
    }

    private void OnCancelExport(object sender, RoutedEventArgs e) => CancelSave();

    private void CancelSave()
    {
        if (_saveCancellation is null) return;
        _saveCancellation.Cancel();
        BtnCancelExport.IsEnabled = false;
        StatusText.Text = "Canceling export…";
    }

    private void OnSave(object sender, RoutedEventArgs e) => _ = SaveAsync();

    private async Task SaveAsync()
    {
        using var job = App.HoldWorkerJob();
        if (_closed || _dismissing || _saving || _savedCurrentRange || !_info.IsUsable || !_validRepeats) return;
        using var cancellation = new CancellationTokenSource();
        _saveCancellation = cancellation;
        _saving = true;
        try
        {
            StopPlayback();
            SetSavingUi(true);
            StatusText.Text = "Saving…";
            WindowMotion.StartWaitingPulse(StatusText);
            int first = _first, last = _last;
            var options = _options;
            string destination = UniquePath(Path.Combine(
                Path.GetDirectoryName(_gifPath)!, VideoExportDestination.EditedFileName(_gifPath)));
            int previous = -1;
            var progress = new Progress<int>(percent =>
            {
                if (!_closed && _saveCancellation == cancellation && !cancellation.IsCancellationRequested)
                    StatusText.Text = $"Saving… {percent}%";
            });
            int written = await Task.Run(() => GifEditing.Export(_gifPath, destination, first, last,
                options, cancellation.Token, count =>
                {
                    int percent = (int)(100L * count / options.FrameCount(last - first + 1));
                    if (previous == percent) return;
                    previous = percent;
                    ((IProgress<int>)progress).Report(percent);
                }));
            try { _history.AddFile(destination); }
            catch (Exception ex) { Log.Error("Failed to add the edited GIF to history", ex); }
            if (_closed) return;
            _savedCurrentRange = true;
            BtnSave.Content = "Saved";
            StatusText.Text = $"Saved {Path.GetFileName(destination)} · {written} frames";
            try
            {
                var area = MonitorPlacement.ForWindow(this).WorkingArea;
                RecordingCompletionOverlay.Show(destination, _settings,
                    onEdit: path => new GifEditorWindow(path, _settings, _history, area).Show(),
                    targetWorkingArea: area);
            }
            catch (Exception ex) { Log.Error("Failed to show the GIF completion card", ex); }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            if (!_closed) StatusText.Text = "Export canceled. The original is unchanged.";
        }
        catch (Exception ex)
        {
            Log.Error($"GIF export failed for {_gifPath}", ex);
            if (!_closed) StatusText.Text = "Save failed. Check the file, folder permissions and free space.";
        }
        finally
        {
            _saveCancellation = null;
            _saving = false;
            if (!_closed)
            {
                WindowMotion.StopWaitingPulse(StatusText);
                SetSavingUi(false);
            }
        }
    }

    private void SetSavingUi(bool saving)
    {
        BtnSave.IsEnabled = !saving && !_savedCurrentRange;
        BtnClose.Visibility = saving ? Visibility.Collapsed : Visibility.Visible;
        BtnCancelExport.Visibility = saving ? Visibility.Visible : Visibility.Collapsed;
        BtnCancelExport.IsEnabled = saving;
        BtnPlay.IsEnabled = TimelineTrack.IsEnabled = Options.IsEnabled = !saving;
    }

    /// <summary>Never overwrite a neighbour: the same rule the recording finalizer follows.</summary>
    private static string UniquePath(string path)
    {
        if (!File.Exists(path))
            return path;

        string directory = Path.GetDirectoryName(path)!;
        string name = Path.GetFileNameWithoutExtension(path);
        string extension = Path.GetExtension(path);
        for (int i = 2; i < 1000; i++)
        {
            string candidate = Path.Combine(directory, $"{name} ({i}){extension}");
            if (!File.Exists(candidate))
                return candidate;
        }
        return Path.Combine(directory, $"{name} ({Guid.NewGuid():N}){extension}");
    }
}
