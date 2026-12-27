using System.Collections.Concurrent;
using System.Windows;
using System.Windows.Documents;
using System.Windows.Media;
using SD = System.Drawing;
using Gdi = System.Drawing.Drawing2D;

namespace WinShot.Core;

/// <summary>A toolbar glyph that uses WPF's display clock only during transitions.</summary>
public sealed class MorphIconControl : FrameworkElement
{
    public static readonly DependencyProperty ForegroundProperty = TextElement.ForegroundProperty.AddOwner(
        typeof(MorphIconControl), new FrameworkPropertyMetadata(SystemColors.ControlTextBrush,
            FrameworkPropertyMetadataOptions.Inherits | FrameworkPropertyMetadataOptions.AffectsRender));

    private readonly MatrixTransform _fit = new();
    private readonly DrawingGroup _frame = new();
    private readonly List<StrokeDrawing> _strokes = [];
    private readonly Pen _pen = new(null, 1.5)
    {
        StartLineCap = PenLineCap.Round,
        EndLineCap = PenLineCap.Round,
        LineJoin = PenLineJoin.Round,
    };
    private readonly EventHandler _render;
    private MorphIconEngine? _engine;
    private MorphIcon _icon;
    private TimeSpan? _lastFrame;
    private bool _listening;

    public MorphIconControl()
    {
        _render = RenderFrame;
        Unloaded += (_, _) => Stop();
        IsVisibleChanged += (_, _) =>
        {
            if (!IsVisible)
                Stop();
        };
    }

    public Brush Foreground
    {
        get => (Brush)GetValue(ForegroundProperty);
        set => SetValue(ForegroundProperty, value);
    }

    public MorphIcon Icon
    {
        get => _icon;
        set
        {
            if (_icon == value)
                return;

            MorphIcon previous = _icon;
            _icon = value;
            if (IsLoaded && IsVisible)
            {
                _engine ??= new(previous);
                _engine.SetIcon(value, MorphIconEngine.MotionAllowed(Settings));
                if (_engine.IsAnimating)
                {
                    while (_strokes.Count < _engine.StrokeCount)
                    {
                        var stroke = new StrokeDrawing(_pen);
                        _strokes.Add(stroke);
                        _frame.Children.Add(stroke.Drawing);
                    }
                    UpdateFrame(_engine);
                    if (!_listening)
                    {
                        _listening = true;
                        CompositionTarget.Rendering += _render;
                    }
                }
                else
                {
                    Stop();
                }
            }
            InvalidateVisual();
        }
    }

    internal SettingsService? Settings { get; set; }
    internal bool HasPendingTick => _listening;

    protected override void OnRender(DrawingContext dc)
    {
        if (RenderSize.Width <= 0 || RenderSize.Height <= 0)
            return;

        double scale = Math.Min(RenderSize.Width, RenderSize.Height) / 24;
        _fit.Matrix = new Matrix(scale, 0, 0, scale,
            (RenderSize.Width - 24 * scale) / 2, (RenderSize.Height - 24 * scale) / 2);
        _pen.Brush = Foreground;
        dc.PushTransform(_fit);
        if (_listening)
            dc.DrawDrawing(_frame);
        else
            dc.DrawGeometry(null, _pen, MorphIconGeometry.Get(Icon));
        dc.Pop();
    }

    private void RenderFrame(object? sender, EventArgs e)
    {
        MorphIconEngine engine = _engine!;
        if (!MorphIconEngine.MotionAllowed(Settings))
            engine.SetIcon(Icon, animate: false);
        else if (e is RenderingEventArgs frame)
        {
            if (frame.RenderingTime == _lastFrame)
                return;
            float elapsed = (float)(frame.RenderingTime - (_lastFrame ?? frame.RenderingTime)).TotalSeconds;
            _lastFrame = frame.RenderingTime;
            engine.Step(Math.Clamp(elapsed, 0, .1f));
        }

        if (engine.IsAnimating)
            UpdateFrame(engine);
        else
            Stop();
    }

    private void UpdateFrame(MorphIconEngine engine)
    {
        int offset = 0;
        for (int i = 0; i < engine.StrokeCount; i++)
        {
            StrokeDrawing stroke = _strokes[i];
            stroke.SetOpacity(engine.Alphas[i]);
            stroke.MoveTo[0] = new Point(engine.Points[offset++], engine.Points[offset++]);
            for (int point = 0; point < engine.Counts[i] - 1; point++)
                stroke.Points[point] = new Point(engine.Points[offset++], engine.Points[offset++]);
        }
        for (int i = engine.StrokeCount; i < _strokes.Count; i++)
            _strokes[i].SetOpacity(0);
    }

    private void Stop()
    {
        _engine?.Dispose();
        if (!_listening)
            return;

        CompositionTarget.Rendering -= _render;
        _listening = false;
        _lastFrame = null;
        InvalidateVisual();
    }

    private sealed class StrokeDrawing
    {
        private static readonly object[] OpacityValues =
            Enumerable.Range(0, 256).Select(static alpha => (object)(alpha / 255d)).ToArray();

        internal readonly DrawingGroup Drawing = new();
        internal readonly PointCollection MoveTo = new(new Point[1]);
        internal readonly PointCollection Points = new(new Point[MorphIconEngine.SamplesPerStroke - 1]);

        internal StrokeDrawing(Pen pen)
        {
            // Change the first point through the same collection API as the others.
            // Rust repeats the first vertex for closed strokes, so the pen follows
            // the same points through an open-to-closed transition.
            var figure = new PathFigure
            {
                IsFilled = false,
                Segments =
                {
                    new PolyLineSegment { Points = MoveTo, IsStroked = false },
                    new PolyLineSegment { Points = Points },
                },
            };
            var geometry = new PathGeometry { Figures = { figure } };
            Drawing.Children.Add(new GeometryDrawing(null, pen, geometry));
        }

        internal void SetOpacity(float alpha) =>
            Drawing.SetValue(DrawingGroup.OpacityProperty, OpacityValues[(int)MathF.Round(alpha * 255)]);
    }
}

/// <summary>The same spring and paths for the owner-drawn WinForms bars and cards.</summary>
internal sealed class MorphIconAnimator(MorphIcon initialIcon, SettingsService? settings, Action repaint) : IDisposable
{
    private readonly MorphIconEngine _engine = new(initialIcon);
    private SD.PointF[][] _lines = [];
    private SD.Pen? _pen;
    private IDisposable? _clock;
    private double _lastFrame;
    private const int ClockLimitMs = 1500;

    internal MorphIcon Icon => _engine.Icon;
    internal bool HasPendingTick => _clock is not null;

    internal void SetIcon(MorphIcon icon, bool visible = true)
    {
        _engine.SetIcon(icon, visible && MorphIconEngine.MotionAllowed(settings));
        if (_engine.IsAnimating)
        {
            while (_lines.Length < _engine.StrokeCount)
                _lines = [.. _lines, new SD.PointF[MorphIconEngine.SamplesPerStroke]];
            if (_clock is null)
            {
                _lastFrame = 0;
                _clock = Motion.Run(ClockLimitMs, Motion.Linear, Tick, startOnFirstFrame: true);
            }
        }
        else
        {
            StopClock();
        }
        repaint();
    }

    private void Tick(double progress)
    {
        double now = progress * (ClockLimitMs / 1000d);
        if (progress == 1 || !MorphIconEngine.MotionAllowed(settings))
            _engine.SetIcon(Icon, animate: false);
        else
            _engine.Step((float)Math.Clamp(now - _lastFrame, 0, .1));
        _lastFrame = now;

        if (!_engine.IsAnimating)
            StopClock();
        repaint();
    }

    internal void Draw(SD.Graphics g, SD.Rectangle bounds, SD.Color color, float strokeWidth)
    {
        if (color.A == 0 || bounds.Width <= 0 || bounds.Height <= 0)
            return;

        float scale = Math.Min(bounds.Width, bounds.Height) / 24f;
        float left = bounds.Left + (bounds.Width - scale * 24) / 2;
        float top = bounds.Top + (bounds.Height - scale * 24) / 2;
        _pen ??= new SD.Pen(color) { StartCap = Gdi.LineCap.Round, EndCap = Gdi.LineCap.Round, LineJoin = Gdi.LineJoin.Round };
        Gdi.SmoothingMode smoothing = g.SmoothingMode;
        g.SmoothingMode = Gdi.SmoothingMode.AntiAlias;
        try
        {
            if (_engine.IsAnimating)
            {
                _pen.Width = strokeWidth * scale;
                int offset = 0;
                for (int i = 0; i < _engine.StrokeCount; i++)
                {
                    var line = _lines[i];
                    for (int p = 0; p < line.Length; p++)
                        line[p] = new SD.PointF(left + _engine.Points[offset++] * scale,
                            top + _engine.Points[offset++] * scale);
                    int alpha = (int)Math.Round(color.A * _engine.Alphas[i]);
                    if (alpha == 0)
                        continue;
                    _pen.Color = SD.Color.FromArgb(alpha, color);
                    g.DrawLines(_pen, line);
                }
            }
            else
            {
                Gdi.GraphicsState state = g.Save();
                try
                {
                    g.TranslateTransform(left, top);
                    g.ScaleTransform(scale, scale);
                    _pen.Width = strokeWidth;
                    _pen.Color = color;
                    foreach (SD.PointF[] line in MorphIconGeometry.GetLines(Icon))
                        g.DrawLines(_pen, line);
                }
                finally { g.Restore(state); }
            }
        }
        finally { g.SmoothingMode = smoothing; }
    }

    internal void Stop()
    {
        StopClock();
        _engine.Dispose();
    }

    private void StopClock()
    {
        _clock?.Dispose();
        _clock = null;
    }

    public void Dispose()
    {
        Stop();
        _pen?.Dispose();
        _pen = null;
    }
}

internal static class MorphIconGeometry
{
    private static readonly ConcurrentDictionary<MorphIcon, Geometry> Geometries = new();
    private static readonly ConcurrentDictionary<MorphIcon, SD.PointF[][]> Lines = new();

    internal static Geometry Get(MorphIcon icon) => Geometries.GetOrAdd(icon, static key =>
    {
        Geometry geometry = Geometry.Parse(MorphIconPaths.Get(key));
        geometry.Freeze();
        return geometry;
    });

    internal static SD.PointF[][] GetLines(MorphIcon icon) => Lines.GetOrAdd(icon, static key =>
    {
        PathGeometry geometry = Get(key).GetFlattenedPathGeometry(.1, ToleranceType.Absolute);
        var lines = new SD.PointF[geometry.Figures.Count][];
        for (int i = 0; i < lines.Length; i++)
        {
            PathFigure figure = geometry.Figures[i];
            var line = new List<SD.PointF> { ToPointF(figure.StartPoint) };
            foreach (PathSegment segment in figure.Segments)
            {
                if (segment is PolyLineSegment polyline)
                    foreach (Point point in polyline.Points)
                        line.Add(ToPointF(point));
                else if (segment is LineSegment straight)
                    line.Add(ToPointF(straight.Point));
            }
            if (figure.IsClosed)
                line.Add(line[0]);
            lines[i] = line.ToArray();
        }
        return lines;
    });

    private static SD.PointF ToPointF(Point point) => new((float)point.X, (float)point.Y);
}
