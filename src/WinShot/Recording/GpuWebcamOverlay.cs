using System.Drawing;
using System.Drawing.Imaging;
using static WinShot.Core.NativeDxgi;

namespace WinShot.Recording;

/// <summary>Upload only fresh camera frames and restore the desktop patch after encoding.</summary>
internal sealed class GpuWebcamOverlay : IDisposable
{
    private const string Shader = """
        cbuffer Placement : register(b0) { int4 visible; int4 image; int4 mask; };
        Texture2D<float4> camera : register(t0);
        SamplerState linearClamp : register(s0);

        float4 Vertex(uint id : SV_VertexID) : SV_Position {
            return float4(id == 1 ? 3 : -1, id == 2 ? -3 : 1, 0, 1);
        }

        float4 Pixel(float4 position : SV_Position) : SV_Target {
            float2 p = position.xy;
            float radius = mask.x;
            float2 corner = clamp(p, visible.xy + radius, visible.zw - radius);
            clip(radius - length(p - corner));
            float2 uv = (p - image.xy) / (image.zw - image.xy);
            return float4(camera.Sample(linearClamp, uv).rgb, 1);
        }
        """;
    private static readonly Lazy<byte[]> VertexCode = new(() => CompileShader(Shader, "Vertex", "vs_4_0"));
    private static readonly Lazy<byte[]> PixelCode = new(() => CompileShader(Shader, "Pixel", "ps_4_0"));

    private readonly GpuRecordingPipeline _gpu;
    private nint _vertex, _pixel, _constants, _target, _sampler, _camera, _view, _backup;
    private Bitmap? _uploaded;
    private Size _cameraSize, _backupSize;
    private Rectangle _restore;

    internal GpuWebcamOverlay(GpuRecordingPipeline gpu)
    {
        _gpu = gpu;
        try
        {
            _vertex = CreateShader(gpu.Device, VertexCode.Value, vertex: true);
            _pixel = CreateShader(gpu.Device, PixelCode.Value, vertex: false);
            _constants = SelectorConstants(gpu.Device);
            _target = TextureView(gpu.Device, gpu.Canvas, target: true);
            _sampler = LinearClampSampler(gpu.Device);
        }
        catch { Dispose(); throw; }
    }

    internal long UploadedBytes { get; private set; }

    internal void Draw(Bitmap frame, Size canvas, RecordingWebcamOverlayLayout layout)
    {
        var (visible, image, radius) = NativeWebcamCapture.Placement(canvas, layout, frame.Size);
        if (_cameraSize != frame.Size)
        {
            ReleaseCom(ref _view);
            ReleaseCom(ref _camera);
            _camera = ShaderTexture(_gpu.Device, frame.Width, frame.Height);
            _view = TextureView(_gpu.Device, _camera);
            _cameraSize = frame.Size;
        }
        if (!ReferenceEquals(_uploaded, frame))
        {
            var data = frame.LockBits(new Rectangle(Point.Empty, frame.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            try { UploadPixels(_gpu.Context, _camera, data.Scan0, checked((uint)data.Stride)); }
            finally { frame.UnlockBits(data); }
            UploadedBytes += 4L * frame.Width * frame.Height;
            _uploaded = frame;
        }
        if (_backupSize != visible.Size)
        {
            ReleaseCom(ref _backup);
            _backup = RenderTexture(_gpu.Device, visible.Width, visible.Height, Bgra);
            _backupSize = visible.Size;
        }
        var source = new Box
        {
            Left = (uint)visible.Left, Top = (uint)visible.Top,
            Right = (uint)visible.Right, Bottom = (uint)visible.Bottom, Back = 1
        };
        CopyRegion(_gpu.Context, _backup, 0, 0, _gpu.Canvas, source);
        _restore = visible;
        DrawSelector(_gpu.Context, _vertex, _pixel, _constants, _view, 0, _target, visible.Width, visible.Height,
            Bounds(visible), Bounds(image), radius, 0, visible.Left, visible.Top, _sampler);
    }

    private static Rect Bounds(Rectangle area) => new()
    {
        Left = area.Left, Top = area.Top, Right = area.Right, Bottom = area.Bottom
    };

    internal void Restore()
    {
        if (_restore.IsEmpty) return;
        var box = new Box { Right = (uint)_restore.Width, Bottom = (uint)_restore.Height, Back = 1 };
        CopyRegion(_gpu.Context, _gpu.Canvas, (uint)_restore.Left, (uint)_restore.Top, _backup, box);
        _restore = Rectangle.Empty;
    }

    public void Dispose()
    {
        ReleaseCom(ref _view);
        ReleaseCom(ref _camera);
        ReleaseCom(ref _backup);
        ReleaseCom(ref _sampler);
        ReleaseCom(ref _target);
        ReleaseCom(ref _constants);
        ReleaseCom(ref _pixel);
        ReleaseCom(ref _vertex);
    }
}
