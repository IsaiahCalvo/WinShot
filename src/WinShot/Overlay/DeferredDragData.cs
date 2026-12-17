using System.ComponentModel;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Overlay;

/// <summary>
/// OLE can probe formats on every DragEnter. Only GetData touches the image or waits
/// for the file. WinForms handles DROPFILES packing and the shell's private formats.
/// </summary>
internal sealed class DeferredDragData : IDataObject, IDisposable
{
    private const short FileDrop = 15, Bitmap = 2, Dib = 8;
    private const int InvalidFormat = unchecked((int)0x80040064);
    private const int InvalidMedium = unchecked((int)0x80040069);
    private readonly Task<string> _file;
    private readonly bool _hasBitmap;
    private readonly WF.DataObject _formats = new();
    private IDataObject Shell => _formats;
    private readonly TaskCompletionSource _released = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private SD.Bitmap? _image;

    internal DeferredDragData(Task<string> file, SD.Bitmap? image)
    {
        _file = file;
        _image = image;
        _hasBitmap = image is not null;
        _formats.SetData(WF.DataFormats.FileDrop, false, null);
        if (_hasBitmap)
        {
            _formats.SetData(WF.DataFormats.Bitmap, false, null);
            _formats.SetData(WF.DataFormats.Dib, false, null);
        }
    }

    // The card delays disposal and edits until DoDragDrop exits. OLE owns each
    // returned handle independently, even for repeated requests from one target.
    internal Task Released => _released.Task;

    public void Dispose()
    {
        _image = null;
        _released.TrySetResult();
    }

    public int QueryGetData(ref FORMATETC format)
    {
        if (format.cfFormat is not (FileDrop or Bitmap or Dib))
            return Shell.QueryGetData(ref format);
        if (format.dwAspect != DVASPECT.DVASPECT_CONTENT || format.lindex != -1 ||
            (format.cfFormat != FileDrop && !_hasBitmap))
            return InvalidFormat;
        var medium = format.cfFormat == Bitmap ? TYMED.TYMED_GDI : TYMED.TYMED_HGLOBAL;
        return (format.tymed & medium) != 0 ? 0 : InvalidMedium;
    }

    public void GetData(ref FORMATETC format, out STGMEDIUM medium)
    {
        if (format.cfFormat is FileDrop or Bitmap or Dib)
            Marshal.ThrowExceptionForHR(QueryGetData(ref format));

        if (format.cfFormat is Bitmap or Dib)
        {
            // A target may retain the COM object beyond the modal drag loop.
            var image = _image;
            using var saved = image is null ? new SD.Bitmap(_file.GetAwaiter().GetResult()) : null;
            image ??= saved!;
            lock (image)
                medium = format.cfFormat == Dib
                    ? new STGMEDIUM { tymed = TYMED.TYMED_HGLOBAL, unionmember = CreateDib(image) }
                    : new STGMEDIUM { tymed = TYMED.TYMED_GDI, unionmember = image.GetHbitmap() };
            return;
        }
        if (format.cfFormat == FileDrop)
            _formats.SetData(WF.DataFormats.FileDrop, false, new[] { _file.GetAwaiter().GetResult() });
        Shell.GetData(ref format, out medium);
    }

    // A packed BI_RGB DIB starts with BITMAPINFOHEADER (no file header).
    // Copy straight into the target's movable block, with the last scanline first.
    private static nint CreateDib(SD.Bitmap image)
    {
        const int header = 40;
        const uint moveableZeroInit = 0x02 | 0x40;
        int stride = checked(image.Width * 4);
        int bytes = checked(stride * image.Height);
        nint handle = GlobalAlloc(moveableZeroInit, checked((nuint)(header + bytes)));
        if (handle == 0) throw new Win32Exception();
        try
        {
            nint start = GlobalLock(handle);
            if (start == 0) throw new Win32Exception();
            try
            {
                Marshal.WriteInt32(start, 0, header);
                Marshal.WriteInt32(start, 4, image.Width);
                Marshal.WriteInt32(start, 8, image.Height);
                Marshal.WriteInt16(start, 12, 1);
                Marshal.WriteInt16(start, 14, 32);
                Marshal.WriteInt32(start, 20, bytes);
                var bits = image.LockBits(new SD.Rectangle(SD.Point.Empty, image.Size),
                    ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                try
                {
                    for (int y = 0; y < bits.Height; y++)
                        CopyMemory(start + header + (bits.Height - 1 - y) * stride,
                            bits.Scan0 + y * bits.Stride, (nuint)stride);
                }
                finally { image.UnlockBits(bits); }
            }
            finally { GlobalUnlock(handle); }
            return handle;
        }
        catch
        {
            GlobalFree(handle);
            throw;
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)] private static extern nint GlobalAlloc(uint flags, nuint size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern nint GlobalLock(nint handle);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(nint handle);
    [DllImport("kernel32.dll")] private static extern nint GlobalFree(nint handle);
    [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")]
    private static extern void CopyMemory(nint destination, nint source, nuint length);

    public IEnumFORMATETC EnumFormatEtc(DATADIR direction) => Shell.EnumFormatEtc(direction);
    public void GetDataHere(ref FORMATETC format, ref STGMEDIUM medium)
    {
        if (format.cfFormat is FileDrop or Bitmap or Dib) throw new COMException(null, InvalidMedium);
        Shell.GetDataHere(ref format, ref medium);
    }
    public void SetData(ref FORMATETC format, ref STGMEDIUM medium, bool release) =>
        Shell.SetData(ref format, ref medium, release);
    public int GetCanonicalFormatEtc(ref FORMATETC input, out FORMATETC output) =>
        Shell.GetCanonicalFormatEtc(ref input, out output);
    public int DAdvise(ref FORMATETC format, ADVF flags, IAdviseSink sink, out int connection) =>
        Shell.DAdvise(ref format, flags, sink, out connection);
    public void DUnadvise(int connection) => Shell.DUnadvise(connection);
    public int EnumDAdvise(out IEnumSTATDATA? enumerator) => Shell.EnumDAdvise(out enumerator);
}
