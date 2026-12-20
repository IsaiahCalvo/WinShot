using System;
using System.Runtime.InteropServices;

internal static class AbiSmoke
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct Rect
    {
        public int X, Y, Width, Height;
        public Rect(int x, int y, int width, int height)
            => (X, Y, Width, Height) = (x, y, width, height);
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Buffer
    {
        public IntPtr Data;
        public UIntPtr Length;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct GifConfig
    {
        public uint Fps, SpeedNum, SpeedDen, PingPong;
    }

    [DllImport("winshot_ffi", CallingConvention = CallingConvention.Cdecl)]
    private static extern uint winshot_core_abi_version();

    [DllImport("winshot_ffi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int winshot_geometry_intersect(Rect a, Rect b, out Rect output);

    [DllImport("winshot_ffi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int winshot_gif_timeline(ushort[] delays, UIntPtr len, uint first, uint last, GifConfig config, out Buffer output);

    [DllImport("winshot_ffi", CallingConvention = CallingConvention.Cdecl)]
    private static extern void winshot_buffer_free(Buffer value);

    public static int Main()
    {
        if (winshot_core_abi_version() != 1) return 1;
        var display = new Rect(-1920, 0, 1920, 1080);
        var region = new Rect(-5, 0, 10, 10);
        if (winshot_geometry_intersect(region, display, out var crop) != 0 || crop.X != -5 || crop.Width != 5)
            return 2;

        var config = new GifConfig { Fps = 30, SpeedNum = 1, SpeedDen = 1, PingPong = 1 };
        if (winshot_gif_timeline(new ushort[] { 7, 7, 7 }, (UIntPtr)3, 0, 2, config, out var timeline) != 0)
            return 3;
        try
        {
            if (timeline.Length.ToUInt64() != 24) return 4;
            byte[] bytes = new byte[24];
            Marshal.Copy(timeline.Data, bytes, 0, bytes.Length);
            return bytes[4] == 3 && bytes[10] == 4 && bytes[18] == 1 ? 0 : 5;
        }
        finally
        {
            winshot_buffer_free(timeline);
        }
    }
}

