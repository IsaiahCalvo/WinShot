using System.Diagnostics;
using System.Runtime.InteropServices;
using WinShot.Core;
using static WinShot.Core.NativeWinRt;

namespace WinShot.Recording;

/// <summary>One shared-mode WASAPI client per endpoint. Poll both on the recorder
/// thread. The clients buffer a second of audio, independent of the video cadence.</summary>
internal sealed unsafe class NativeAudioCapture : IDisposable
{
    [DllImport("ole32.dll")]
    private static extern int CoCreateInstance(in Guid clsid, nint outer, int context, in Guid iid, out nint result);
    [DllImport("ole32.dll")] private static extern int PropVariantClear(ref Variant value);

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct Variant
    {
        [FieldOffset(0)] internal ushort Type;
        [FieldOffset(8)] internal nint Text;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PropertyKey { internal Guid Format; internal uint Id; }

    private static ComPtr Enumerator()
    {
        Check(CoCreateInstance(new("BCDE0395-E52F-467C-8E3D-C4579291692E"), 0, 1,
            new("A95664D2-9614-4F35-A746-DE8DB63617E6"), out var ptr));
        return new(ptr);
    }

    internal static IReadOnlyList<RecordingDevice> EnumerateInputDevices()
    {
        using var devices = Enumerator();
        nint ptr;
        Check(((delegate* unmanaged[Stdcall]<nint, int, int, nint*, int>)devices[3])(devices.Ptr, 1, 1, &ptr));
        using var inputs = new ComPtr(ptr);
        var result = new List<RecordingDevice>();
        int count = inputs.Get<int>(3);
        for (int i = 0; i < count; i++)
        {
            try
            {
                using var endpoint = inputs.Indexed(4, i);
                nint id = endpoint.Get<nint>(5);
                try
                {
                    string name = Marshal.PtrToStringUni(id)!;
                    using var store = endpoint.Indexed(4, 0); // STGM_READ
                    PropertyKey key = new() { Format = new("A45C254E-DF1C-4EFD-8020-67D146A850E0"), Id = 14 };
                    Variant value = default;
                    Check(((delegate* unmanaged[Stdcall]<nint, PropertyKey*, Variant*, int>)store[5])(store.Ptr, &key, &value));
                    try { result.Add(new(name, value.Type == 31 ? Marshal.PtrToStringUni(value.Text) ?? name : name)); }
                    finally { PropVariantClear(ref value); }
                }
                finally { Marshal.FreeCoTaskMem(id); }
            }
            catch (Exception ex) { Log.Error("Cannot read microphone properties", ex); }
        }
        return result;
    }

    private const int Rate = 48000;
    private readonly List<Endpoint> _sources = [];
    private readonly short[] _pcm = new short[960 * 2];
    private long _written;
    internal bool Enabled => _sources.Count != 0;

    internal NativeAudioCapture(NativeRecordingOptions options)
    {
        if (options.Audio.IsInputDeviceEnabled) Open(false, options.Microphone, options.ForceMono);
        if (options.Audio.IsOutputDeviceEnabled) Open(true, null, false);
    }

    private void Open(bool loopback, string? id, bool mono)
    {
        try { _sources.Add(new Endpoint(loopback, id, mono)); }
        catch (Exception ex) { Log.Error(loopback ? "System audio unavailable" : "Microphone unavailable", ex); }
    }

    internal void SetRunning(bool running)
    {
        foreach (var source in _sources) source.SetRunning(running);
    }

    private static long Time(long frame) => frame * TimeSpan.TicksPerSecond / Rate;
    internal static short Clip(float sample) => (short)Math.Clamp(MathF.Round(sample * 32768), -32768, 32767);

    internal void Pump(Mp4Writer writer, long ticks, bool flush = false)
    {
        if (!Enabled) return;
        long end = ticks * Rate / TimeSpan.TicksPerSecond;
        foreach (var source in _sources) source.Read(end, _written);
        // Allow 60 ms for device/driver latency before committing silence.
        if (!flush) end -= Rate * 60 / 1000;
        while (end - _written >= (flush ? 1 : 960))
        {
            int count = (int)Math.Min(960, end - _written);
            for (int i = 0; i < count; i++)
            {
                float left = 0, right = 0;
                int slot = (int)((_written + i) % Resampler.Capacity) * 2;
                foreach (var source in _sources)
                {
                    left += source.Converter.Samples[slot];
                    right += source.Converter.Samples[slot + 1];
                    source.Converter.Samples[slot] = source.Converter.Samples[slot + 1] = 0;
                }
                _pcm[2 * i] = Clip(left);
                _pcm[2 * i + 1] = Clip(right);
            }
            writer.Audio(_pcm.AsSpan(0, count * 2), Time(_written), Time(_written + count) - Time(_written));
            _written += count;
        }
    }

    public void Dispose()
    {
        foreach (var source in _sources) source.Dispose();
    }

    [StructLayout(LayoutKind.Sequential, Pack = 2)]
    private struct Format
    {
        internal ushort Tag, Channels;
        internal int Hz, BytesPerSecond;
        internal ushort Block, Bits, Extra, ValidBits;
        internal uint Mask;
        internal Guid Subtype;
    }

    private sealed class Endpoint : IDisposable
    {
        internal readonly Resampler Converter;
        private readonly ComPtr _client, _capture;
        private readonly int _rate;
        private bool _running, _lost;

        internal Endpoint(bool loopback, string? id, bool mono)
        {
            using var devices = Enumerator();
            nint device;
            if (!string.IsNullOrWhiteSpace(id))
            {
                fixed (char* name = id)
                    Check(((delegate* unmanaged[Stdcall]<nint, char*, nint*, int>)devices[5])(devices.Ptr, name, &device));
            }
            else
                Check(((delegate* unmanaged[Stdcall]<nint, int, int, nint*, int>)devices[4])(
                    devices.Ptr, loopback ? 0 : 1, 0, &device));
            using var endpoint = new ComPtr(device);
            Guid iid = new("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
            nint client;
            Check(((delegate* unmanaged[Stdcall]<nint, Guid*, int, nint, nint*, int>)endpoint[3])(
                device, &iid, 23, 0, &client));
            _client = new(client);
            try
            {
                var format = (Format*)_client.Get<nint>(8); // GetMixFormat
                try
                {
                    _rate = format->Hz;
                    int block = format->Block;
                    int tag = format->Tag == 0xfffe && format->Extra >= 22 ? *(int*)&format->Subtype : format->Tag;
                    bool floating = tag == 3 && format->Bits == 32;
                    if ((!floating && !(tag == 1 && format->Bits == 16)) || _rate <= 0 ||
                        format->Channels == 0 || block < format->Channels * (format->Bits / 8))
                        throw new NotSupportedException("Unsupported WASAPI mix format.");
                    Converter = new Resampler(_rate, block, format->Channels == 1 ? 0 : format->Bits / 8, floating, mono);
                    Check(((delegate* unmanaged[Stdcall]<nint, int, int, long, long, Format*, nint, int>)_client[3])(
                        client, 0, loopback ? 0x20000 : 0, TimeSpan.TicksPerSecond, 0, format, 0));
                }
                finally { Marshal.FreeCoTaskMem((nint)format); }
                iid = new("C8ADBD64-E71E-48A0-A4DE-185C395CD317");
                _capture = _client.Object(14, (nint)(&iid));
            }
            catch { _client.Dispose(); throw; }
        }

        internal void SetRunning(bool running)
        {
            if (_lost || _running == running) return;
            try
            {
                _client.Call(running ? 10 : 11);
                _running = running;
                if (!running) _client.Call(12); // Reset discards paused packets
                Converter.Reset();
            }
            catch (Exception ex) { Lost(ex); }
        }

        private void Lost(Exception error)
        {
            _lost = true;
            Log.Error("Audio device lost during recording", error);
        }

        internal void Read(long end, long written)
        {
            if (_lost || !_running) return;
            try
            {
                while (_capture.Get<int>(5) > 0)
                {
                    int frames, flags;
                    long qpc;
                    byte* data;
                    Check(((delegate* unmanaged[Stdcall]<nint, byte**, int*, int*, long*, long*, int>)_capture[3])(
                        _capture.Ptr, &data, &frames, &flags, null, &qpc));
                    if (frames == 0) break;
                    try
                    {
                        long age = Stopwatch.GetElapsedTime(0).Ticks - qpc;
                        long start = end - ((flags & 4) != 0 || qpc == 0
                            ? (long)frames * Rate / _rate : age * Rate / TimeSpan.TicksPerSecond);
                        Converter.Convert(new ReadOnlySpan<byte>(data, checked(frames * Converter.Block)),
                            frames, flags, start, written);
                    }
                    finally { _capture.Set(4, frames); }
                }
            }
            catch (Exception ex) { Lost(ex); }
        }

        public void Dispose()
        {
            SetRunning(false);
            _capture.Dispose();
            _client.Dispose();
        }
    }

    internal sealed class Resampler(int rate, int block, int rightOffset, bool floating, bool mono)
    {
        internal const int Capacity = Rate * 2;
        internal readonly float[] Samples = new float[Capacity * 2];
        internal int Block { get; } = block;
        private long _next = -1;
        private double _phase;
        private float _lastL, _lastR;
        internal void Reset() => _next = -1;

        private float Sample(byte* ptr) => floating ? *(float*)ptr : *(short*)ptr / 32768f;

        internal void Convert(ReadOnlySpan<byte> packet, int frames, int flags, long start, long written)
        {
            bool silent = (flags & 2) != 0;
            if (_next < 0 || (flags & 1) != 0 || Math.Abs(start - _next) > Rate / 50)
            {
                _next = Math.Max(written, start);
                _phase = 0;
                _lastL = _lastR = 0;
            }
            fixed (byte* first = packet)
            {
                if (!silent && (first == null || packet.Length < checked(frames * Block)))
                    throw new InvalidOperationException("Short audio packet.");
                Resample(first, frames, silent, written);
            }
        }

        private void Resample(byte* data, int frames, bool silent, long written)
        {
            // Preserve fractional position and the previous stereo pair across packets.
            double step = rate / (double)Rate;
            for (int i = 0; i < frames; i++, data += Block)
            {
                float l = silent ? 0 : Sample(data);
                float r = silent ? 0 : Sample(data + rightOffset);
                if (mono) l = r = (l + r) * 0.5f;
                while (_phase < 1)
                {
                    if (_next >= written && _next < written + Capacity)
                    {
                        int slot = (int)(_next % Capacity) * 2;
                        Samples[slot] = _lastL + (l - _lastL) * (float)_phase;
                        Samples[slot + 1] = _lastR + (r - _lastR) * (float)_phase;
                    }
                    _next++;
                    _phase += step;
                }
                _phase--;
                _lastL = l;
                _lastR = r;
            }
        }
    }
}
