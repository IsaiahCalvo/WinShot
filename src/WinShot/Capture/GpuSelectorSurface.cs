using System.Drawing;
using System.Drawing.Imaging;
using WinShot.Core;
using static WinShot.Core.NativeDxgi;

namespace WinShot.Capture;

/// <summary>One persistent swap chain per parked pane. The desktop and the
/// cutout stay on the GPU. Only the foreground controls use GDI+.</summary>
internal sealed class GpuSelectorSurface : IDisposable
{
    private static readonly string Source = $$"""
        Texture2D<float4> desktop : register(t0);
        Texture2D<float4> chrome : register(t1);
        cbuffer Layout { int4 bright; int4 ink; int4 style; };
        static const float3 accent = float3({{ThemePalette.Accent.R}}, {{ThemePalette.Accent.G}}, {{ThemePalette.Accent.B}}) / 255.0;
        static const float dim = {{255 - SelectorChrome.LiveAlpha}}.0 / 255.0;
        float4 VS(uint id : SV_VertexID) : SV_Position {
            return float4(id == 1 ? 3 : -1, id == 2 ? -3 : 1, 0, 1);
        }
        bool inside(int2 p, int4 r) { return all(p >= r.xy) && all(p < r.zw); }
        float4 Dim(float4 position : SV_Position) : SV_Target {
            return float4(desktop.Load(int3(int2(position.xy), 0)).rgb * dim, 1);
        }
        float4 PS(float4 position : SV_Position) : SV_Target {
            int2 p = int2(position.xy);
            float3 rgb = desktop.Load(int3(p, 0)).rgb;
            if (!inside(p, bright)) rgb *= dim;
            else if (style.z > 0) {
                // Signed distance to the same rounded pane used by the CPU.
                float radius = style.z;
                float2 edge = min(position.xy - bright.xy, bright.zw - position.xy);
                float2 q = radius - edge;
                float d = length(max(q, 0)) + min(max(q.x, q.y), 0) - radius;
                float3 face = lerp(rgb, accent, saturate(d + 1.5) * style.x / 255.0);
                rgb = lerp(rgb * dim, face, saturate(0.5 - d));
            }
            else {
                // Test the original half-open rectangle. Clipping first would
                // add a blue border at every monitor seam.
                if (any(p == bright.xy) || any(p + 1 == bright.zw))
                    rgb = lerp(rgb, accent, style.x / 255.0);
                rgb = lerp(rgb, accent, style.y / 255.0);
            }
            if (inside(p, ink)) {
                float4 top = chrome.Load(int3(p - ink.xy, 0));
                // TextRenderer uses GDI. It can write opaque glyph RGB with
                // a zero alpha byte onto an otherwise premultiplied control.
                if (top.a == 0 && any(top.rgb != 0)) top.a = 1;
                rgb = top.rgb + rgb * (1 - top.a);
            }
            return float4(rgb, 1);
        }
        """;

    private static readonly Lazy<byte[]> Vertex = new(() => CompileShader(Source, "VS", "vs_4_0"));
    private static readonly Lazy<byte[]> Pixel = new(() => CompileShader(Source, "PS", "ps_4_0"));
    private static readonly Lazy<byte[]> Dim = new(() => CompileShader(Source, "Dim", "ps_4_0"));
    internal static void WarmShaders() { _ = Vertex.Value; _ = Pixel.Value; _ = Dim.Value; }

    private readonly nint _hwnd, _device;
    private readonly Size _size;
    private nint _chain, _target, _vertex, _pixel, _dim, _constants, _overlay, _overlayView;
    private Bitmap? _ink;
    internal nint Output { get; private set; }
    internal bool Occluded { get; private set; }

    internal GpuSelectorSurface(GpuDesktopSnapshot.Plane plane, nint hwnd)
    {
        _hwnd = hwnd;
        _size = plane.Bounds.Size;
        _device = plane.Device;
        try
        {
            WarmShaders();
            _vertex = CreateShader(_device, Vertex.Value, vertex: true);
            _pixel = CreateShader(_device, Pixel.Value, vertex: false);
            _dim = CreateShader(_device, Dim.Value, vertex: false);
            _constants = SelectorConstants(_device);
            if (hwnd != 0) _chain = WindowChain(_device, hwnd, _size.Width, _size.Height);
            Output = hwnd == 0 ? RenderTexture(_device, _size.Width, _size.Height, Bgra) : BackBuffer(_chain);
            _target = TextureView(_device, Output, target: true);
        }
        catch { Dispose(); throw; }
    }

    internal bool Matches(GpuDesktopSnapshot.Plane plane, nint hwnd) =>
        _device == plane.Device && _size == plane.Bounds.Size && _hwnd == hwnd;

    internal void Render(GpuDesktopSnapshot.Plane plane, Rectangle bright, Rectangle ink = default,
        Action<Graphics>? paint = null, int borderAlpha = 0, int washAlpha = 0, int cornerRadius = 0)
    {
        static Rect Edges(Rectangle r) => new() { Left = r.Left, Top = r.Top, Right = r.Right, Bottom = r.Bottom };
        ink.Intersect(new Rectangle(Point.Empty, _size));
        if (ink.Width > 0 && ink.Height > 0)
        {
            if (_ink?.Size != ink.Size)
            {
                ReleaseInk();
                _overlay = ShaderTexture(_device, ink.Width, ink.Height);
                _overlayView = TextureView(_device, _overlay);
                _ink = new Bitmap(ink.Width, ink.Height, PixelFormat.Format32bppPArgb);
            }
            using (var g = Graphics.FromImage(_ink))
            {
                g.Clear(Color.Transparent);
                g.TranslateTransform(-ink.X, -ink.Y);
                paint!(g);
            }
            var data = _ink.LockBits(new Rectangle(Point.Empty, ink.Size), ImageLockMode.ReadOnly, _ink.PixelFormat);
            try
            {
                lock (plane.Sync) UploadPixels(plane.Context, _overlay, data.Scan0, (uint)data.Stride);
            }
            finally { _ink.UnlockBits(data); }
        }

        nint view = TextureView(_device, plane.Texture);
        try
        {
            lock (plane.Sync)
            {
                bool plain = !bright.IntersectsWith(new Rectangle(Point.Empty, _size)) && ink.IsEmpty;
                DrawSelector(plane.Context, _vertex, plain ? _dim : _pixel, plain ? 0 : _constants,
                    view, _overlayView, _target, _size.Width, _size.Height, Edges(bright), Edges(ink),
                    borderAlpha, washAlpha, cornerRadius: cornerRadius);
                if (_chain != 0) Occluded = !Present(_chain);
            }
        }
        finally { ReleaseCom(ref view); }
    }

    internal void ReleaseInk()
    {
        _ink?.Dispose();
        _ink = null;
        ReleaseCom(ref _overlayView);
        ReleaseCom(ref _overlay);
    }

    public void Dispose()
    {
        ReleaseInk();
        ReleaseCom(ref _constants);
        ReleaseCom(ref _dim);
        ReleaseCom(ref _pixel);
        ReleaseCom(ref _vertex);
        ReleaseCom(ref _target);
        nint output = Output;
        Output = 0;
        ReleaseCom(ref output);
        ReleaseCom(ref _chain);
    }
}
