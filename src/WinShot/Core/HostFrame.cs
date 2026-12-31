using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.MemoryMappedFiles;

namespace WinShot.Core;

// Open the section before ACK. Hold a read-only handle until the dispatcher
// accepts or supersedes the command, then copy once into an owned GDI bitmap.
internal sealed class HostFrame(MemoryMappedFile file, Rectangle bounds) : IDisposable
{
    internal static HostFrame? Open(Guid id, string geometry)
    {
        if (geometry.Length == 0) return null;
        var fields = geometry.Split(',');
        if (fields.Length != 4 || !int.TryParse(fields[0], out int x) || !int.TryParse(fields[1], out int y) ||
            !int.TryParse(fields[2], out int w) || !int.TryParse(fields[3], out int h) ||
            w <= 0 || h <= 0 || (long)w*h > 128*1024*1024) return null;
        try
        {
            return new(MemoryMappedFile.OpenExisting(@"Local\WinShot.Freeze." + id.ToString("B").ToUpperInvariant(),
                MemoryMappedFileRights.Read), new(x,y,w,h));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return null; }
    }

    internal unsafe Bitmap? Read(Rectangle desktop)
    {
        if (desktop != bounds) return null;
        Bitmap? frame = null;
        try
        {
            int size = checked(bounds.Width*bounds.Height*4);
            using var view = file.CreateViewAccessor(0, size, MemoryMappedFileAccess.Read);
            frame = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
            var data = frame.LockBits(new(Point.Empty, bounds.Size), ImageLockMode.WriteOnly, frame.PixelFormat);
            try
            {
                byte* pixels = null;
                view.SafeMemoryMappedViewHandle.AcquirePointer(ref pixels);
                try { Buffer.MemoryCopy(pixels, (void*)data.Scan0, size, size); }
                finally { view.SafeMemoryMappedViewHandle.ReleasePointer(); }
            }
            finally { frame.UnlockBits(data); }
            return frame;
        }
        catch (Exception ex)
        {
            frame?.Dispose();
            Log.Error("Host frame unavailable", ex);
            return null;
        }
    }

    public void Dispose() => file.Dispose();
}
