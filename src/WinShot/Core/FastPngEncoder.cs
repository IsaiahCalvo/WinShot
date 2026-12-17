using System.Buffers;
using System.Buffers.Binary;
using System.Drawing.Imaging;
using System.IO;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;

namespace WinShot.Core;

/// <summary>PNG Sub rows in a single zlib stream of independent DEFLATE stripes.</summary>
internal static class FastPngEncoder
{
    private static readonly uint[] CrcTable = CreateCrcTable();
    private const int RawStripeBytes = 448 * 1024;
    private const int HashBits = 14;
    private static readonly uint[] Symbols = CreateSymbols();
    private static readonly uint[] Lengths = CreateLengths();
    private static readonly uint[] Distances = CreateDistances();

    internal static void Write(BitmapData data, Stream output)
    {
        int channels = IsOpaque(data) ? 3 : 4;
        output.Write([137, 80, 78, 71, 13, 10, 26, 10]);
        Span<byte> header = stackalloc byte[13];
        BinaryPrimitives.WriteInt32BigEndian(header, data.Width);
        BinaryPrimitives.WriteInt32BigEndian(header[4..], data.Height);
        header[8] = 8;
        header[9] = (byte)(channels == 3 ? 2 : 6);
        header[10..].Clear();
        WriteChunk(output, "IHDR"u8, header);

        int rowBytes = checked(1 + data.Width * channels);
        int rows = Math.Max(1, RawStripeBytes / rowBytes);
        int stripes = (data.Height - 1) / rows + 1;
        var workers = new Stripe[Math.Min(stripes, Math.Min(Environment.ProcessorCount, 16))];
        try
        {
            int capacity = checked(rowBytes * Math.Min(rows, data.Height));
            for (int i = 0; i < workers.Length; i++) workers[i] = new Stripe(capacity);
            uint adler = 1;
            for (int start = 0; start < stripes; start += workers.Length)
            {
                int count = Math.Min(workers.Length, stripes - start);
                void Compress(int i)
                {
                    int first = (start + i) * rows;
                    workers[i].Compress(data, channels, rowBytes, first, Math.Min(rows, data.Height - first));
                }
                if (count == 1) Compress(0);
                else Parallel.For(0, count, Compress);

                for (int i = 0; i < count; i++)
                {
                    var stripe = workers[i];
                    adler = Combine(adler, stripe.Adler, stripe.RawLength);
                    stripe.WriteTo(output, start + i == stripes - 1, adler);
                }
            }
            WriteChunk(output, "IEND"u8, []);
        }
        finally
        {
            foreach (var worker in workers) worker?.Dispose();
        }
    }

    private sealed class Stripe(int capacity) : IDisposable
    {
        // A four-byte match costs at most 31 bits. Nine bits per literal is
        // the worst case. Reserve space for sync, wrapper and wide stores.
        private readonly byte[] _buffer = ArrayPool<byte>.Shared.Rent(checked(capacity + capacity / 8 + 32));
        private int _end;
        private uint _crc;
        public int RawLength { get; private set; }
        public uint Adler { get; private set; }
        public void Dispose() => ArrayPool<byte>.Shared.Return(_buffer);

        public unsafe void Compress(BitmapData data, int channels, int rowBytes, int first, int count)
        {
            RawLength = rowBytes * count;
            byte[] raw = ArrayPool<byte>.Shared.Rent(RawLength);
            bool last = first + count == data.Height;
            try
            {
                int offset = first == 0 ? 2 : 0;
                _buffer[0] = 0x78;
                _buffer[1] = 1;
                fixed (byte* source = raw, dest = _buffer)
                {
                    for (int y = 0; y < count; y++)
                        Filter(BitmapRows.Get(data, first + y), source + y * rowBytes, channels);
                    Adler = Adler32(source, RawLength);
                    int length = Deflate(source, RawLength, dest + offset, last);
                    if (length >= RawLength)
                        length = Store(raw.AsSpan(0, RawLength), _buffer.AsSpan(offset), last);
                    _end = offset + length;
                }
                _crc = UpdateCrc(UpdateCrc(uint.MaxValue, "IDAT"u8), _buffer.AsSpan(0, _end));
            }
            finally { ArrayPool<byte>.Shared.Return(raw); }
        }

        public void WriteTo(Stream output, bool last, uint adler)
        {
            if (last)
            {
                var trailer = _buffer.AsSpan(_end, 4);
                BinaryPrimitives.WriteUInt32BigEndian(trailer, adler);
                _crc = UpdateCrc(_crc, trailer);
                _end += 4;
            }
            WriteChunk(output, "IDAT"u8, _buffer.AsSpan(0, _end), _crc);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe bool IsOpaque(BitmapData data)
    {
        for (int y = 0; y < data.Height; y++)
        {
            var row = BitmapRows.Get(data, y);
            fixed (byte* p = row)
            {
                int i = 0;
                if (Avx2.IsSupported)
                {
                    var all = Vector256.Create((byte)255);
                    for (; i <= row.Length - 32; i += 32)
                        all = Avx2.And(all, Avx.LoadVector256(p + i));
                    if ((Avx2.MoveMask(Avx2.CompareEqual(all, Vector256.Create((byte)255))) & 0x88888888u)
                        != 0x88888888u) return false;
                }
                if (Sse2.IsSupported)
                {
                    var all = Vector128.Create((byte)255);
                    for (; i <= row.Length - 16; i += 16)
                        all = Sse2.And(all, Sse2.LoadVector128(p + i));
                    if ((Sse2.MoveMask(Sse2.CompareEqual(all, Vector128.Create((byte)255))) & 0x8888)
                        != 0x8888) return false;
                }
                for (; i < row.Length; i += 4)
                    if (p[i + 3] != 255) return false;
            }
        }
        return true;
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe void Filter(ReadOnlySpan<byte> row, byte* dest, int channels)
    {
        *dest++ = 1;
        fixed (byte* src = row)
        {
            dest[0] = src[2];
            dest[1] = src[1];
            dest[2] = src[0];
            if (channels == 4) dest[3] = src[3];
            dest += channels;

            int i = 4;
            if (Avx2.IsSupported)
            {
                var lane = channels == 3
                    ? Vector128.Create((byte)2, 1, 0, 6, 5, 4, 10, 9, 8, 14, 13, 12, 128, 128, 128, 128)
                    : Vector128.Create((byte)2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15);
                var order = Vector256.Create(lane, lane);
                for (; i <= row.Length - 32; i += 32)
                {
                    var delta = Avx2.Subtract(Avx.LoadVector256(src + i), Avx.LoadVector256(src + i - 4));
                    var packed = Avx2.Shuffle(delta, order);
                    if (channels == 3)
                    {
                        // Join the two 12-byte lanes without writing past the row.
                        var rgb = Avx2.PermuteVar8x32(packed.AsInt32(), Vector256.Create(0, 1, 2, 4, 5, 6, 3, 7));
                        Sse2.Store(dest, rgb.GetLower().AsByte());
                        Unsafe.WriteUnaligned(dest + 16, rgb.GetUpper().AsUInt64().ToScalar());
                        dest += 24;
                    }
                    else
                    {
                        Avx.Store(dest, packed);
                        dest += 32;
                    }
                }
            }
            for (; i < row.Length; i += 4)
            {
                dest[0] = (byte)(src[i + 2] - src[i - 2]);
                dest[1] = (byte)(src[i + 1] - src[i - 3]);
                dest[2] = (byte)(src[i] - src[i - 4]);
                if (channels == 4) dest[3] = (byte)(src[i + 3] - src[i - 1]);
                dest += channels;
            }
        }
    }

    // RFC 1951 fixed codes are emitted most significant bit first, but extra
    // bits use the bit writer's native low-bit-first order. Pack the bit count
    // in the top byte so each symbol needs only a single lookup.
    private static uint Code(int value, int bits, int extra = 0, int extraBits = 0)
    {
        uint reversed = 0;
        for (int i = 0; i < bits; i++)
            reversed = (reversed << 1) | (uint)((value >> i) & 1);
        return reversed | ((uint)extra << bits) | ((uint)(bits + extraBits) << 24);
    }

    private static uint[] CreateSymbols()
    {
        var symbols = new uint[288];
        for (int i = 0; i < symbols.Length; i++)
            symbols[i] = i switch
            {
                < 144 => Code(48 + i, 8),
                < 256 => Code(400 + i - 144, 9),
                < 280 => Code(i - 256, 7),
                _ => Code(192 + i - 280, 8)
            };
        return symbols;
    }

    private static uint[] CreateLengths()
    {
        var lengths = new uint[259];
        int length = 3;
        for (int symbol = 257; symbol <= 284; symbol++)
        {
            int bits = Math.Max(0, (symbol - 261) / 4);
            uint code = Symbols[symbol];
            for (int extra = 0; extra < 1 << bits && length < 258; extra++)
                lengths[length++] = (code | ((uint)extra << (int)(code >> 24))) + ((uint)bits << 24);
        }
        lengths[258] = Symbols[285];
        return lengths;
    }

    private static uint[] CreateDistances()
    {
        var distances = new uint[32769];
        int distance = 1;
        for (int symbol = 0; symbol < 30; symbol++)
        {
            int bits = Math.Max(0, symbol / 2 - 1);
            for (int extra = 0; extra < 1 << bits; extra++)
                distances[distance++] = Code(symbol, 5, extra, bits);
        }
        return distances;
    }

    private unsafe ref struct BitWriter
    {
        private ulong _bits;
        private int _count;
        public byte* Next;

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void Put(uint code)
        {
            _bits |= (ulong)(code & 0xffffff) << _count;
            _count += (int)(code >> 24);
        }

        // Keep only the partial byte. The next store overwrites unused bytes.
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void FlushBytes()
        {
            Unsafe.WriteUnaligned(Next, _bits);
            Next += _count >> 3;
            _bits >>= _count & ~7;
            _count &= 7;
        }

        public void Align()
        {
            FlushBytes();
            if (_count != 0) Next++;
            _bits = 0;
            _count = 0;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe int MatchLength(byte* a, byte* b, int limit)
    {
        int n = 4;
        if (Avx2.IsSupported)
        {
            while (n <= limit - 32)
            {
                var equal = Avx2.CompareEqual(Avx.LoadVector256(a + n), Avx.LoadVector256(b + n));
                uint different = ~(uint)Avx2.MoveMask(equal);
                if (different != 0) return n + BitOperations.TrailingZeroCount(different);
                n += 32;
            }
        }
        while (n <= limit - 8)
        {
            ulong diff = Unsafe.ReadUnaligned<ulong>(a + n) ^ Unsafe.ReadUnaligned<ulong>(b + n);
            if (diff != 0) return n + BitOperations.TrailingZeroCount(diff) / 8;
            n += 8;
        }
        while (n < limit && a[n] == b[n]) n++;
        return n;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint Hash(uint word) => (word * 2654435761u) >> (32 - HashBits);

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe int Deflate(byte* src, int size, byte* dest, bool last)
    {
        int[] table = ArrayPool<int>.Shared.Rent(1 << HashBits);
        try
        {
            Array.Clear(table, 0, 1 << HashBits);
            var writer = new BitWriter { Next = dest };
            byte* blockStart = dest;
            writer.Put(3u << 24 | 2u); // fixed block, set BFINAL once its end is known
            int i = 0, misses = 0;
            while (i <= size - 4)
            {
                byte* p = src + i;
                uint word = Unsafe.ReadUnaligned<uint>(p);
                uint hash = Hash(word);
                int distance = i - table[hash];
                table[hash] = i;
                if (i > 0 && word == Unsafe.ReadUnaligned<uint>(p - 1)) distance = 1;
                else if (i >= 3 && word == Unsafe.ReadUnaligned<uint>(p - 3)) distance = 3;
                else if (i >= 4 && word == Unsafe.ReadUnaligned<uint>(p - 4)) distance = 4;
                else if ((uint)(distance - 1) >= 32768 || word != Unsafe.ReadUnaligned<uint>(p - distance))
                {
                    writer.Put(Symbols[*p]);
                    i++;
                    // Sparse probes over noisy stretches. Four literals plus the
                    // previous partial byte always fit in the accumulator.
                    if (++misses >= 32)
                    {
                        writer.Put(Symbols[p[1]]);
                        writer.Put(Symbols[p[2]]);
                        writer.Put(Symbols[p[3]]);
                        i += 3;
                    }
                    writer.FlushBytes();
                    if (misses == 64)
                    {
                        misses = 32;
                        int literalBytes = LiteralRun(src, i, size, table);
                        if (literalBytes < 1024) continue;

                        // Fixed literals cost up to nine bits. Store long noisy
                        // regions verbatim, keeping the surrounding UI compressed.
                        writer.Put(Symbols[256]);
                        writer.Put(3u << 24);
                        writer.Align();
                        Unsafe.WriteUnaligned(writer.Next, (ushort)literalBytes);
                        Unsafe.WriteUnaligned(writer.Next + 2, (ushort)~literalBytes);
                        Unsafe.CopyBlockUnaligned(writer.Next + 4, src + i, (uint)literalBytes);
                        writer.Next += 4 + literalBytes;
                        i += literalBytes;
                        blockStart = writer.Next;
                        writer.Put(3u << 24 | 2u);
                    }
                    continue;
                }

                int length = MatchLength(p, p - distance, Math.Min(258, size - i));
                writer.Put(Lengths[length]);
                writer.Put(Distances[distance]);
                writer.FlushBytes();
                i += length;
                // Index the transition out of a run. A glyph can then match
                // across its leading whitespace on a subsequent row.
                if (i < size)
                {
                    uint tail = Unsafe.ReadUnaligned<uint>(src + i - 3);
                    table[Hash(tail)] = i - 3;
                }
                misses = 0;
            }
            for (; i < size; i++) writer.Put(Symbols[src[i]]);
            writer.Put(Symbols[256]);
            // An empty stored block starts at the next bit, not necessarily
            // the next byte. Only LEN and NLEN must start on a byte boundary.
            if (!last) writer.Put(3u << 24);
            writer.Align();
            if (last) *blockStart |= 1;
            else
            {
                Unsafe.WriteUnaligned(writer.Next, 0xffff0000u);
                writer.Next += 4;
            }
            return (int)(writer.Next - dest);
        }
        finally { ArrayPool<int>.Shared.Return(table); }
    }

    // Once matches dry up, sample every 16 bytes until a run or dictionary
    // hit. Missing a possible match affects only the size of this stored block.
    private static unsafe int LiteralRun(byte* src, int start, int size, int[] table)
    {
        int limit = Math.Min(size - start, ushort.MaxValue);
        int length = 0;
        for (; length <= limit - 16; length += 16)
        {
            int i = start + length;
            uint word = Unsafe.ReadUnaligned<uint>(src + i);
            uint hash = Hash(word);
            int prior = table[hash];
            table[hash] = i;
            if (word == 0 || ((uint)(i - prior - 1) < 32768 && word == Unsafe.ReadUnaligned<uint>(src + prior)))
                break;
        }
        return length;
    }

    private static int Store(ReadOnlySpan<byte> raw, Span<byte> dest, bool last)
    {
        int offset = 0;
        while (!raw.IsEmpty)
        {
            int count = Math.Min(ushort.MaxValue, raw.Length);
            dest[offset] = (byte)(last && count == raw.Length ? 1 : 0);
            BinaryPrimitives.WriteUInt16LittleEndian(dest[(offset + 1)..], (ushort)count);
            BinaryPrimitives.WriteUInt16LittleEndian(dest[(offset + 3)..], (ushort)~count);
            raw[..count].CopyTo(dest[(offset + 5)..]);
            offset += count + 5;
            raw = raw[count..];
        }
        return offset;
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe uint Adler32(byte* p, int length)
    {
        uint a = 1, b = 0;
        while (length > 0)
        {
            // 5552 bytes is the largest safe batch before reducing both sums.
            int count = Math.Min(5552, length);
            length -= count;
            if (Avx2.IsSupported && count >= 32)
            {
                var weights = Vector256.Create((sbyte)32, 31, 30, 29, 28, 27, 26, 25,
                    24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1);
                var sum = Vector256<uint>.Zero;
                var prior = Vector256<uint>.Zero;
                var weighted = Vector256<uint>.Zero;
                b += (uint)(count & ~31) * a;
                while (count >= 32)
                {
                    var bytes = Avx.LoadVector256(p);
                    prior += sum;
                    sum += Avx2.SumAbsoluteDifferences(bytes, Vector256<byte>.Zero).AsUInt32();
                    var pairs = Avx2.MultiplyAddAdjacent(bytes, weights);
                    weighted += Avx2.MultiplyAddAdjacent(pairs, Vector256.Create((short)1)).AsUInt32();
                    p += 32;
                    count -= 32;
                }
                a += Vector256.Sum(sum);
                b += Vector256.Sum(weighted + Avx2.ShiftLeftLogical(prior, 5));
            }
            while (count-- > 0) { a += *p++; b += a; }
            a %= 65521;
            b %= 65521;
        }
        return b << 16 | a;
    }

    // Adler-32 for concatenated stripes. Each independent stream starts with
    // s1 = 1, s2 = 0. Carry the previous s1 into every byte of the next s2.
    private static uint Combine(uint previous, uint current, int length)
    {
        const uint prime = 65521;
        uint carry = (previous & 65535) + prime - 1;
        uint s1 = (carry + (current & 65535)) % prime;
        uint s2 = (uint)(((previous >> 16) + (current >> 16) + (ulong)carry * (uint)length) % prime);
        return (s2 << 16) | s1;
    }

    private static void WriteChunk(Stream output, ReadOnlySpan<byte> type, ReadOnlySpan<byte> data, uint? computed = null)
    {
        Span<byte> word = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(word, data.Length);
        output.Write(word);
        output.Write(type);
        output.Write(data);
        uint crc = computed ?? UpdateCrc(UpdateCrc(uint.MaxValue, type), data);
        BinaryPrimitives.WriteUInt32BigEndian(word, ~crc);
        output.Write(word);
    }

    private static uint UpdateCrc(uint crc, ReadOnlySpan<byte> bytes)
    {
        var table = CrcTable;
        while (bytes.Length >= 8)
        {
            uint a = BinaryPrimitives.ReadUInt32LittleEndian(bytes) ^ crc;
            uint b = BinaryPrimitives.ReadUInt32LittleEndian(bytes[4..]);
            crc = table[1792 + (byte)a] ^ table[1536 + (byte)(a >> 8)] ^
                  table[1280 + (byte)(a >> 16)] ^ table[1024 + (a >> 24)] ^
                  table[768 + (byte)b] ^ table[512 + (byte)(b >> 8)] ^
                  table[256 + (byte)(b >> 16)] ^ table[b >> 24];
            bytes = bytes[8..];
        }
        foreach (byte b in bytes) crc = table[(byte)(crc ^ b)] ^ (crc >> 8);
        return crc;
    }

    private static uint[] CreateCrcTable()
    {
        var table = new uint[8 * 256];
        for (uint i = 0; i < 256; i++)
        {
            uint value = i;
            for (int bit = 0; bit < 8; bit++)
                value = (value >> 1) ^ ((value & 1) == 0 ? 0 : 0xedb88320);
            table[i] = value;
        }
        for (int i = 256; i < table.Length; i++)
        {
            uint prior = table[i - 256];
            table[i] = table[(byte)prior] ^ (prior >> 8);
        }
        return table;
    }
}
