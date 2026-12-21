using System.Runtime.InteropServices;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Core;

/// <summary>A custom-painted form whose rounded outline is part of its premultiplied surface.</summary>
public abstract class LayeredCardForm : WF.Form
{
    internal const int LayeredStyle = 0x00080000;
    private const int DropShadowClassStyle = 0x00020000;
    private readonly AlphaOverlayWindow.ReusableFrame _frame = new();
    private SoftShadow? _shadow;
    private SD.Size _renderedSize;
    private bool _dirty = true;
    private double _opacity = 1;

    protected virtual SD.Rectangle LayeredCardBounds => ClientRectangle;
    protected abstract float LayeredCornerRadius { get; }
    protected virtual bool LayeredContentVisible => true;
    protected virtual int LayeredShadowPadding => 0;
    internal int CaptureCornerRadius => (int)Math.Min(LayeredCornerRadius, Math.Min(ClientSize.Width, ClientSize.Height) / 2);
    internal bool HasCaptureSurface => LayeredContentVisible && Opacity > 0;

    public new double Opacity
    {
        get => _opacity;
        set
        {
            _opacity = Math.Clamp(value, 0, 1);
            if (IsHandleCreated && Visible)
                PresentCard();
        }
    }

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var parameters = base.CreateParams;
            parameters.ExStyle |= LayeredStyle;
            parameters.ClassStyle &= ~DropShadowClassStyle;
            return parameters;
        }
    }

    protected override void OnInvalidated(WF.InvalidateEventArgs e)
    {
        _dirty = true;
        base.OnInvalidated(e);
    }

    protected override void OnVisibleChanged(EventArgs e)
    {
        base.OnVisibleChanged(e);
        if (Visible && IsHandleCreated)
            PresentCard();
        else
            _shadow?.Hide();
    }

    protected override void OnLocationChanged(EventArgs e)
    {
        base.OnLocationChanged(e);
        if (_shadow is { Visible: true })
            _shadow.MoveWith(this, LayeredCardBounds.Location, LayeredShadowPadding);
    }

    protected override void WndProc(ref WF.Message m)
    {
        const int wmPaint = 0x000F;
        const int wmEraseBackground = 0x0014;
        if (m.Msg == wmPaint && m.WParam == 0)
        {
            ValidateRect(m.HWnd, 0);
            if (Visible && !Disposing && (_dirty || _renderedSize != ClientSize))
                PresentCard();
            return;
        }
        if (m.Msg == wmEraseBackground)
        {
            m.Result = 1;
            return;
        }
        base.WndProc(ref m);
    }

    internal bool PresentCard()
    {
        if (!IsHandleCreated || !RenderSurface())
            return false;
        byte alpha = (byte)Math.Round(_opacity * 255);
        bool presented = _frame.Present(Handle, ClientSize, Location, alpha);
        if (presented && Visible && LayeredContentVisible && LayeredShadowPadding > 0)
            PresentShadow(alpha);
        return presented;
    }

    protected void WarmLayeredShadow() => PresentShadow(0);

    private void PresentShadow(byte alpha)
    {
        _shadow ??= new SoftShadow();
        _shadow.UpdateFor(this, LayeredCardBounds, LayeredCornerRadius, LayeredShadowPadding, alpha);
    }

    internal SD.Bitmap CopyLayeredSurface()
    {
        _dirty = true;
        if (!RenderSurface())
            throw new InvalidOperationException("Could not render the layered card.");
        return _frame.Copy(ClientSize);
    }

    private bool RenderSurface()
    {
        SD.Size size = ClientSize;
        if (size.Width <= 0 || size.Height <= 0)
            return false;
        if (!_dirty && _renderedSize == size)
            return true;
        var graphics = _frame.Begin(size);
        if (graphics is null)
            return false;

        if (LayeredContentVisible)
        {
            var state = graphics.Save();
            try
            {
                graphics.Clear(BackColor);
                using var args = new WF.PaintEventArgs(graphics, ClientRectangle);
                OnPaint(args);
            }
            finally { graphics.Restore(state); }

            graphics.Flush(SD.Drawing2D.FlushIntention.Sync);
            var bounds = SD.Rectangle.Intersect(ClientRectangle, LayeredCardBounds);
            ApplyCoverage(_frame, size, bounds, LayeredCornerRadius);
        }

        _renderedSize = size;
        _dirty = false;
        return true;
    }

    private static void ApplyCoverage(AlphaOverlayWindow.ReusableFrame frame, SD.Size size, SD.Rectangle card, float radius)
    {
        // GDI TextRenderer can clear alpha under a glyph. The face is opaque
        // before clipping, so rebuild alpha from the shape, including under text.
        radius = Math.Min(radius, Math.Min(card.Width, card.Height) * 0.5f);
        int corner = (int)Math.Ceiling(radius);
        for (int y = 0; y < size.Height; y++)
        {
            var row = frame.PixelRow(y)[..size.Width];
            if (y < card.Top || y >= card.Bottom)
            {
                row.Clear();
                continue;
            }

            row[..card.Left].Clear();
            row[card.Right..].Clear();
            for (int x = card.Left; x < card.Right; x++)
                row[x] |= 0xff000000;

            int dy = Math.Min(y - card.Top, card.Bottom - 1 - y);
            if (dy >= corner)
                continue;
            for (int dx = 0; dx < corner; dx++)
            {
                uint alpha = (uint)MathF.Round(255 * Coverage(dx, dy, radius));
                int left = card.Left + dx, right = card.Right - 1 - dx;
                row[left] = Premultiply(row[left], alpha);
                if (right != left)
                    row[right] = Premultiply(row[right], alpha);
            }
        }
    }

    internal static float Coverage(int dx, int dy, float radius)
    {
        float x = Math.Max(0, radius - dx - 0.5f);
        float y = Math.Max(0, radius - dy - 0.5f);
        return Math.Clamp(radius + 0.5f - MathF.Sqrt(x * x + y * y), 0, 1);
    }

    private static uint Premultiply(uint rgb, uint alpha) =>
        (alpha << 24) | (((((rgb >> 16) & 255) * alpha + 127) / 255) << 16) |
        (((((rgb >> 8) & 255) * alpha + 127) / 255) << 8) | (((rgb & 255) * alpha + 127) / 255);

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _shadow?.Dispose();
            _frame.Dispose();
        }
        base.Dispose(disposing);
    }

    [DllImport("user32.dll")]
    private static extern bool ValidateRect(nint window, nint rectangle);

    // The shadow has its own click-through surface. The interactive HWND keeps
    // its original size and all zero-alpha corner pixels pass input to Windows.
    private sealed class SoftShadow : AlphaOverlayWindow
    {
        private readonly ReusableFrame _frame = new();
        private SD.Size _cardSize;
        private float _radius;
        private int _padding;
        private byte _alpha;
        private SD.Size _frameSize;

        internal void MoveWith(WF.Form card, SD.Point offset, int padding) =>
            Location = new SD.Point(card.Left + offset.X - padding, card.Top + offset.Y - padding);

        internal void UpdateFor(WF.Form owner, SD.Rectangle card, float radius, int padding, byte alpha)
        {
            MoveWith(owner, card.Location, padding);
            bool changed = _cardSize != card.Size || radius != _radius || _padding != padding;
            if (!changed && _alpha == alpha && Visible)
                return;
            if (changed)
            {
                _frameSize = new SD.Size(card.Width + 2 * padding, card.Height + 2 * padding);
                var g = _frame.Begin(_frameSize);
                if (g is null)
                    return;
                g.Flush(SD.Drawing2D.FlushIntention.Sync);
                float r = Math.Min(radius, Math.Min(card.Width, card.Height) / 2f);
                for (int y = 0; y < _frameSize.Height; y++)
                {
                    var row = _frame.PixelRow(y);
                    int dy = Math.Min(y - padding, padding + card.Height - 1 - y);
                    for (int x = 0; x < _frameSize.Width; x++)
                    {
                        int dx = Math.Min(x - padding, padding + card.Width - 1 - x);
                        if (dx >= 0 && dy >= 0 && (dx >= r || dy >= r))
                            continue;
                        float uncovered = 1 - Coverage(dx, dy, r);
                        if (uncovered <= 0)
                            continue;
                        float px = Math.Max(0, r - dx - 0.5f);
                        int shiftedY = y - Math.Max(1, padding / 4);
                        int shadowDy = Math.Min(shiftedY - padding, padding + card.Height - 1 - shiftedY);
                        float py = Math.Max(0, r - shadowDy - 0.5f);
                        float distance = Math.Max(0, MathF.Sqrt(px * px + py * py) - r);
                        float fade = Math.Max(0, 1 - distance / padding);
                        row[x] = (uint)MathF.Round(42 * fade * fade * uncovered) << 24;
                    }
                }
                _cardSize = card.Size;
                _padding = padding;
                _radius = radius;
            }
            _alpha = alpha;
            if (!Visible)
                Show(owner);
            _frame.Present(Handle, _frameSize, Location, alpha);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) _frame.Dispose();
            base.Dispose(disposing);
        }
    }
}
