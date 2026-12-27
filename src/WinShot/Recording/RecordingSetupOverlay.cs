using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Recording;

/// <summary>
/// Live dimmed overlay + interactive editable region frame shown while Recording Setup
/// (<see cref="FastRecordingOptionsDialog"/>) is open. Supports:
/// - Live aspect-ratio preview synced with the setup dialog
/// - 8 interactive resize handles + body drag
/// - Edge snapping to desktop/window boundaries (and <c>A</c> quick-snap)
/// - Keyboard arrow nudge (Shift = 10 px) and <c>[</c>/<c>]</c> symmetric resize
/// - Double-click inside the frame to start recording immediately
/// </summary>
internal sealed class RecordingSetupOverlay : AlphaOverlayWindow
{
    private const int DimAlpha = 97;
    private readonly ReusableFrame _frame = new();
    private const int MinRegionSide = 64;
    private const int SnapTolerancePx = 10;

    private readonly SD.Rectangle _bounds;
    private readonly double _scale;
    private readonly List<SD.Rectangle> _snapRects = new();
    private SD.Rectangle _region; // screen coordinates
    private double? _aspectRatio;
    private int _dragHandle = -1; // 0..7 = handle, 8 = body move, -1 = none
    private SD.Point _dragStartScreen;
    private SD.Rectangle _dragStartRegion;
    private bool _suppressNotify;

    public event Action<SD.Rectangle>? EditedRegionChanged;
    public event Action? StartRecordingRequested;

    public RecordingSetupOverlay(SD.Rectangle displayBounds, SD.Rectangle initialRegion, double? aspectRatio = null)
    {
        _bounds = displayBounds;
        _scale = RecordingMonitorDpi.ScaleFor(displayBounds);
        _aspectRatio = aspectRatio;
        _region = ClampRegion(initialRegion, displayBounds);

        AutoScaleMode = WF.AutoScaleMode.None;
        Bounds = displayBounds;
        KeyPreview = true;
        SetStyle(WF.ControlStyles.StandardClick | WF.ControlStyles.StandardDoubleClick, true);

        _ = Task.Run(() =>
        {
            try
            {
                var wins = WindowEnumerator.GetTopLevelWindows();
                var rects = wins
                    .Select(w => w.Bounds)
                    .Where(r => r.Width >= MinRegionSide && r.Height >= MinRegionSide && r.IntersectsWith(displayBounds))
                    .ToList();
                if (!IsDisposed && IsHandleCreated)
                    BeginInvoke(() => { _snapRects.Clear(); _snapRects.AddRange(rects); });
            }
            catch (Exception ex) { Log.Error("Recording setup window snap enumeration failed (non-fatal)", ex); }
        });
    }

    internal SD.Rectangle RegionRect => _region;

    protected override bool AcceptsPointerInput => true;

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        try { SetWindowDisplayAffinity(Handle, 0x11); }
        catch (Exception ex) { Log.Error("Could not exclude recording setup overlay from capture", ex); }
        RenderFrame();
    }

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    internal void UpdateFromDialog(SD.Rectangle region, double? aspectRatio)
    {
        _aspectRatio = aspectRatio;
        SD.Rectangle clamped = ClampRegion(region, _bounds);
        if (clamped == _region)
            return;
        _suppressNotify = true;
        try
        {
            _region = clamped;
            RenderFrame();
        }
        finally { _suppressNotify = false; }
    }

    private void SetRegionInternal(SD.Rectangle next)
    {
        SD.Rectangle clamped = ClampRegion(next, _bounds);
        if (clamped == _region)
            return;
        _region = clamped;
        RenderFrame();
        if (!_suppressNotify)
            EditedRegionChanged?.Invoke(_region);
    }

    internal static SD.Rectangle ClampRegion(SD.Rectangle rect, SD.Rectangle bounds)
    {
        int w = Math.Clamp(rect.Width, Math.Min(MinRegionSide, bounds.Width), bounds.Width);
        int h = Math.Clamp(rect.Height, Math.Min(MinRegionSide, bounds.Height), bounds.Height);
        int x = Math.Clamp(rect.X, bounds.Left, Math.Max(bounds.Left, bounds.Right - w));
        int y = Math.Clamp(rect.Y, bounds.Top, Math.Max(bounds.Top, bounds.Bottom - h));
        return new SD.Rectangle(x, y, w, h);
    }

    internal static SD.Rectangle ApplyNudge(SD.Rectangle region, SD.Rectangle bounds, int dx, int dy) =>
        ClampRegion(new SD.Rectangle(region.X + dx, region.Y + dy, region.Width, region.Height), bounds);

    internal static SD.Rectangle ApplyBracketResize(SD.Rectangle region, SD.Rectangle bounds, int delta, double? aspectRatio)
    {
        int w = Math.Clamp(region.Width + (delta * 2), Math.Min(MinRegionSide, bounds.Width), bounds.Width);
        int h = aspectRatio is double r && r > 0
            ? Math.Clamp((int)Math.Round(w / r), Math.Min(MinRegionSide, bounds.Height), bounds.Height)
            : Math.Clamp(region.Height + (delta * 2), Math.Min(MinRegionSide, bounds.Height), bounds.Height);
        int cx = region.X + (region.Width / 2);
        int cy = region.Y + (region.Height / 2);
        return ClampRegion(new SD.Rectangle(cx - (w / 2), cy - (h / 2), w, h), bounds);
    }

    internal static SD.Rectangle SnapToNearestEdge(SD.Rectangle region, SD.Rectangle bounds, IReadOnlyList<SD.Rectangle> targets)
    {
        int left = SnapAxis(region.Left, targets.SelectMany(t => new[] { t.Left, t.Right }).Append(bounds.Left), SnapTolerancePx * 3);
        int top = SnapAxis(region.Top, targets.SelectMany(t => new[] { t.Top, t.Bottom }).Append(bounds.Top), SnapTolerancePx * 3);
        int right = SnapAxis(region.Right, targets.SelectMany(t => new[] { t.Left, t.Right }).Append(bounds.Right), SnapTolerancePx * 3);
        int bottom = SnapAxis(region.Bottom, targets.SelectMany(t => new[] { t.Top, t.Bottom }).Append(bounds.Bottom), SnapTolerancePx * 3);
        if (right - left >= MinRegionSide && bottom - top >= MinRegionSide)
            return ClampRegion(SD.Rectangle.FromLTRB(left, top, right, bottom), bounds);
        return region;
    }

    private static int SnapAxis(int value, IEnumerable<int> edges, int tolerance)
    {
        int best = value;
        int bestDist = tolerance + 1;
        foreach (int edge in edges)
        {
            int d = Math.Abs(edge - value);
            if (d < bestDist)
            {
                bestDist = d;
                best = edge;
            }
        }
        return best;
    }

    private SD.Rectangle LocalRegion => new(_region.X - _bounds.X, _region.Y - _bounds.Y, _region.Width, _region.Height);

    private SD.Point[] HandleCenters(SD.Rectangle r)
    {
        int mx = r.Left + (r.Width / 2);
        int my = r.Top + (r.Height / 2);
        return
        [
            new SD.Point(r.Left, r.Top),
            new SD.Point(mx, r.Top),
            new SD.Point(r.Right, r.Top),
            new SD.Point(r.Right, my),
            new SD.Point(r.Right, r.Bottom),
            new SD.Point(mx, r.Bottom),
            new SD.Point(r.Left, r.Bottom),
            new SD.Point(r.Left, my),
        ];
    }

    private int HitTestHandle(SD.Point local)
    {
        SD.Rectangle r = LocalRegion;
        int hit = Math.Max(8, (int)Math.Round(10 * _scale));
        SD.Point[] centers = HandleCenters(r);
        for (int i = 0; i < centers.Length; i++)
        {
            if (Math.Abs(local.X - centers[i].X) <= hit && Math.Abs(local.Y - centers[i].Y) <= hit)
                return i;
        }
        return r.Contains(local) ? 8 : -1;
    }

    protected override void OnMouseDown(WF.MouseEventArgs e)
    {
        base.OnMouseDown(e);
        if (e.Button != WF.MouseButtons.Left)
            return;

        if (e.Clicks >= 2 && LocalRegion.Contains(e.Location))
        {
            StartRecordingRequested?.Invoke();
            return;
        }

        _dragHandle = HitTestHandle(e.Location);
        if (_dragHandle >= 0)
        {
            _dragStartScreen = PointToScreen(e.Location);
            _dragStartRegion = _region;
            Capture = true;
        }
    }

    protected override void OnMouseMove(WF.MouseEventArgs e)
    {
        base.OnMouseMove(e);
        if (_dragHandle < 0)
        {
            Cursor = HitTestHandle(e.Location) switch
            {
                0 or 4 => WF.Cursors.SizeNWSE,
                2 or 6 => WF.Cursors.SizeNESW,
                1 or 5 => WF.Cursors.SizeNS,
                3 or 7 => WF.Cursors.SizeWE,
                8 => WF.Cursors.SizeAll,
                _ => WF.Cursors.Default,
            };
            return;
        }

        SD.Point cur = PointToScreen(e.Location);
        int dx = cur.X - _dragStartScreen.X;
        int dy = cur.Y - _dragStartScreen.Y;
        SD.Rectangle r = _dragStartRegion;

        if (_dragHandle == 8)
        {
            int nx = r.X + dx;
            int ny = r.Y + dy;
            nx = SnapAxis(nx, _snapRects.Select(s => s.Left).Append(_bounds.Left), SnapTolerancePx);
            ny = SnapAxis(ny, _snapRects.Select(s => s.Top).Append(_bounds.Top), SnapTolerancePx);
            SetRegionInternal(new SD.Rectangle(nx, ny, r.Width, r.Height));
            return;
        }

        int left = r.Left, top = r.Top, right = r.Right, bottom = r.Bottom;
        if (_dragHandle is 0 or 6 or 7)
            left = SnapAxis(Math.Min(right - MinRegionSide, r.Left + dx), _snapRects.SelectMany(s => new[] { s.Left, s.Right }).Append(_bounds.Left), SnapTolerancePx);
        if (_dragHandle is 2 or 3 or 4)
            right = SnapAxis(Math.Max(left + MinRegionSide, r.Right + dx), _snapRects.SelectMany(s => new[] { s.Left, s.Right }).Append(_bounds.Right), SnapTolerancePx);
        if (_dragHandle is 0 or 1 or 2)
            top = SnapAxis(Math.Min(bottom - MinRegionSide, r.Top + dy), _snapRects.SelectMany(s => new[] { s.Top, s.Bottom }).Append(_bounds.Top), SnapTolerancePx);
        if (_dragHandle is 4 or 5 or 6)
            bottom = SnapAxis(Math.Max(top + MinRegionSide, r.Bottom + dy), _snapRects.SelectMany(s => new[] { s.Top, s.Bottom }).Append(_bounds.Bottom), SnapTolerancePx);

        SD.Rectangle next = SD.Rectangle.FromLTRB(left, top, right, bottom);
        if (_aspectRatio is double ratio && ratio > 0)
            next = RecordingAspectPresets.Apply(next, ratio, _bounds);
        SetRegionInternal(next);
    }

    protected override void OnMouseUp(WF.MouseEventArgs e)
    {
        base.OnMouseUp(e);
        if (_dragHandle >= 0)
        {
            _dragHandle = -1;
            Capture = false;
        }
    }

    protected override void OnKeyDown(WF.KeyEventArgs e)
    {
        base.OnKeyDown(e);
        int step = e.Shift ? 10 : 1;
        switch (e.KeyCode)
        {
            case WF.Keys.Left:
                SetRegionInternal(ApplyNudge(_region, _bounds, -step, 0));
                e.Handled = true;
                break;
            case WF.Keys.Right:
                SetRegionInternal(ApplyNudge(_region, _bounds, step, 0));
                e.Handled = true;
                break;
            case WF.Keys.Up:
                SetRegionInternal(ApplyNudge(_region, _bounds, 0, -step));
                e.Handled = true;
                break;
            case WF.Keys.Down:
                SetRegionInternal(ApplyNudge(_region, _bounds, 0, step));
                e.Handled = true;
                break;
            case WF.Keys.OemOpenBrackets:
                SetRegionInternal(ApplyBracketResize(_region, _bounds, -step * 4, _aspectRatio));
                e.Handled = true;
                break;
            case WF.Keys.OemCloseBrackets:
                SetRegionInternal(ApplyBracketResize(_region, _bounds, step * 4, _aspectRatio));
                e.Handled = true;
                break;
            case WF.Keys.A:
                SetRegionInternal(SnapToNearestEdge(_region, _bounds, _snapRects));
                e.Handled = true;
                break;
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) _frame.Dispose();
        base.Dispose(disposing);
    }

    private void RenderFrame()
    {
        if (!IsHandleCreated || IsDisposed || _frame.Begin(_bounds.Size) is not { } g)
            return;

        g.Clear(SD.Color.FromArgb(DimAlpha, SD.Color.Black));
        SD.Rectangle local = LocalRegion;
        // Layered windows pass mouse input through pixels at zero alpha.
        g.CompositingMode = CompositingMode.SourceCopy;
        using (var inside = new SD.SolidBrush(SD.Color.FromArgb(1, SD.Color.Black)))
            g.FillRectangle(inside, local);
        g.CompositingMode = CompositingMode.SourceOver;

        g.SmoothingMode = SmoothingMode.AntiAlias;
        using var border = new SD.Pen(ThemePalette.Accent, Math.Max(2f, (float)(2.0 * _scale)));
        g.DrawRectangle(border, local.X, local.Y, Math.Max(1, local.Width - 1), Math.Max(1, local.Height - 1));

        float r = Math.Max(4f, (float)(4.5 * _scale));
        using var handleFill = new SD.SolidBrush(SD.Color.White);
        using var handleStroke = new SD.Pen(ThemePalette.Accent, Math.Max(1.5f, (float)(1.5 * _scale)));
        foreach (SD.Point c in HandleCenters(local))
        {
            g.FillEllipse(handleFill, c.X - r, c.Y - r, r * 2, r * 2);
            g.DrawEllipse(handleStroke, c.X - r, c.Y - r, r * 2, r * 2);
        }
        _frame.Present(Handle, _bounds.Size, _bounds.Location);
    }
}
