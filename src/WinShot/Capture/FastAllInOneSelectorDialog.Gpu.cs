using WinShot.Core;
using WinShot.Recording;
using WinShot.Scrolling;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

public sealed partial class FastAllInOneSelectorDialog
{
    private GpuDesktopSnapshot? _gpu;
    private readonly Dictionary<SD.Rectangle, GpuSelectorSurface> _presenters = [];
    private SD.Bitmap? _loupeTile;
    private SD.Rectangle _loupeBounds;
    private bool _presenting;

    internal bool UsesGpu => _gpu is not null;

    private void SetPaneBuffering(bool enabled)
    {
        DoubleBuffered = enabled;
        foreach (var pane in _panes)
            if (!pane.IsDisposed) pane.SetBuffering(enabled);
    }

    private void RetryOccluded(byte alpha)
    {
        if (_sessionEnded) return;
        Retry(this, _monitorBounds);
        foreach (var pane in _panes)
            if (!pane.IsDisposed) Retry(pane, pane.MonitorBounds);

        // A lost frozen frame falls back to the live dim, including during a fade
        // that originally targeted an opaque frozen frame.
        if (!HasFullSurfaceBackground && alpha > SelectorChrome.LiveAlpha)
            SetLiveAlpha();

        void Retry(WF.Form form, SD.Rectangle bounds)
        {
            if (UsesGpu && _presenters.TryGetValue(bounds, out var presenter) && presenter.Occluded)
                PresentGpu(form, bounds, alpha == SelectorFreeze.FrozenAlpha);
        }
    }

    private bool PresentGpu(WF.Form form, SD.Rectangle bounds, bool requireVisible = false)
    {
        if (_gpu is not { } snapshot) return false;
        if (_presenting)
        {
            form.Invalidate();
            return true;
        }

        _presenting = true;
        try
        {
            var plane = snapshot[bounds];
            if (!_presenters.TryGetValue(bounds, out var presenter) || !presenter.Matches(plane, form.Handle))
            {
                presenter?.Dispose();
                presenter = new GpuSelectorSurface(plane, form.Handle);
                _presenters[bounds] = presenter;
            }

            var bright = BrightSelection() is { } rect ? ToLocal(rect, bounds) : SD.Rectangle.Empty;
            presenter.Render(plane, bright, GpuInkBounds(bounds, bright), g => PaintSurface(g, bounds),
                borderAlpha: 255);
            if (requireVisible && presenter.Occluded)
                throw new InvalidOperationException("The selector swap chain is still occluded after the fade.");
            return true;
        }
        catch (Exception ex)
        {
            Log.Error("All-in-one GPU presentation failed, switching to CPU", ex);
            try { _frozen = snapshot.ReadBackCrop(_vs); }
            catch (Exception lost) { Log.Error("All-in-one GPU frame could not be read back", lost); }
            ReleaseGpuSnapshot();
            ReleasePresenters();
            if (_frozen is null) SetLiveAlpha();
            InvalidateAllSurfaces();
            return false;
        }
        finally { _presenting = false; }
    }

    private void SetLiveAlpha()
    {
        if (IsHandleCreated) CaptureExclusion.SetLayeredAlpha(Handle, SelectorChrome.LiveAlpha);
        foreach (var pane in _panes)
            if (pane.IsHandleCreated) CaptureExclusion.SetLayeredAlpha(pane.Handle, SelectorChrome.LiveAlpha);
    }

    private SD.Rectangle GpuInkBounds(SD.Rectangle bounds, SD.Rectangle bright)
    {
        var surface = new SD.Rectangle(SD.Point.Empty, bounds.Size);
        double scale = RecordingMonitorDpi.ScaleFor(bounds);
        var ink = SD.Rectangle.Empty;
        if (_pendingPx is not null && !_dragging && bright.IntersectsWith(surface))
        {
            ink = bright;
            int margin = SelectionHandles.OutsetAt(scale) + 2;
            ink.Inflate(margin, margin);
        }
        if (!bounds.Contains(_currentScreen)) return ink;
        if (_options.IsCrosshairVisible((WF.Control.ModifierKeys & WF.Keys.Control) != 0))
            return surface;
        if (!_magnifierOn) return ink;
        var lens = FastSelectorLoupeRenderer.DirtyRect(bounds.Size, _vs, ToLocal(_currentScreen, bounds),
            _currentScreen, scale);
        return ink.IsEmpty ? lens : SD.Rectangle.Union(ink, lens);
    }

    private void UpdateLoupeTile(GpuDesktopSnapshot snapshot)
    {
        var needed = SD.Rectangle.Intersect(_vs,
            new SD.Rectangle(_currentScreen.X - 8, _currentScreen.Y - 8, 17, 17));
        if (_loupeTile is not null && _loupeBounds.Contains(needed)) return;
        var bounds = SD.Rectangle.Intersect(_vs,
            new SD.Rectangle(_currentScreen.X - 32, _currentScreen.Y - 32, 64, 64));
        if (bounds.Width <= 0 || bounds.Height <= 0) return;
        var tile = snapshot.ReadBackCrop(bounds);
        _loupeTile?.Dispose();
        _loupeTile = tile;
        _loupeBounds = bounds;
    }

    private void ReleaseGpuSnapshot()
    {
        if (_gpu is null) return;
        _loupeTile?.Dispose();
        _loupeTile = null;
        _gpu.Dispose();
        _gpu = null;
        foreach (var presenter in _presenters.Values) presenter.ReleaseInk();
        SetPaneBuffering(true);
    }

    private void ReleasePresenters()
    {
        foreach (var presenter in _presenters.Values) presenter.Dispose();
        _presenters.Clear();
    }
}
