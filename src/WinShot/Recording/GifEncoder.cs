using System.Drawing.Imaging;
using System.IO;
using System.Text;
using SD = System.Drawing;

namespace WinShot.Recording;

/// <summary>
/// Streaming GIF89a writer. Each frame is octree-quantized to a 256-color
/// local palette and LZW-compressed straight to the output stream, so memory
/// stays bounded no matter how long the recording runs. Not thread-safe:
/// feed it from a single encoder thread.
/// </summary>
public sealed class GifEncoder : IDisposable
{
    private const int MinCodeSize = 8;            // 256-color frames
    private const int ClearCode = 1 << MinCodeSize;
    private const int EndCode = ClearCode + 1;
    private const int MaxLzwCode = 4094;          // reset shy of the 4096 hard cap

    private readonly Stream _out;
    private readonly int _width;
    private readonly int _height;
    private readonly double _delayCentiseconds;
    private double _requestedTime;
    private long _writtenTime;
    private readonly int _paletteColors;
    private bool _finished;

    // Reused per-frame buffers so a long recording does not churn the GC.
    private readonly byte[] _indices;
    private readonly byte[] _palette = new byte[256 * 3];
    private readonly int[] _exactKeys = new int[1024];
    private readonly byte[] _exactIndices = new byte[1024];

    // The octree has five levels. Pre-aggregate exactly those leaves, retaining
    // full channel sums so the palette averages don't lose the low three bits.
    private struct Bin
    {
        public int Count;
        public long R, G, B;
    }

    private const int BinCount = 1 << 15;
    private Bin[]? _bins;
    private readonly ushort[] _touched = new ushort[BinCount];
    private readonly byte[] _indexMap = new byte[BinCount];
    private readonly OctreeQuantizer _quantizer;

    // High 32 bits identify the dictionary, then 20 key bits and 12 code bits.
    private readonly ulong[] _lzw = new ulong[8192];
    private uint _generation;

    // LZW bit packer state.
    private readonly byte[] _block = new byte[255];
    private int _blockLen;
    private int _bitBuffer;
    private int _bitCount;

    /// <summary>Takes ownership of <paramref name="output"/> and writes the GIF header immediately.</summary>
    public GifEncoder(Stream output, int width, int height, int fps, int paletteColors = 256, ushort? repeats = 0)
    {
        if (width < 1 || width > ushort.MaxValue || height < 1 || height > ushort.MaxValue)
            throw new ArgumentOutOfRangeException(nameof(width), $"Invalid GIF dimensions {width}×{height}.");

        _out = output;
        _width = width;
        _height = height;
        _indices = new byte[checked(width * height)];
        _delayCentiseconds = Math.Max(2, 100.0 / Math.Max(1, fps));
        _paletteColors = Math.Clamp(paletteColors, 16, 256);

        _quantizer = new OctreeQuantizer(_paletteColors);
        WriteHeader(repeats);
    }

    private void WriteHeader(ushort? repeats)
    {
        _out.Write(Encoding.ASCII.GetBytes("GIF89a"));

        // Logical screen descriptor: no global color table, 8-bit color resolution.
        WriteU16(_width);
        WriteU16(_height);
        _out.WriteByte(0x70);
        _out.WriteByte(0); // background color index
        _out.WriteByte(0); // pixel aspect ratio

        // A missing extension means one play. Zero means forever, positive values
        // count additional passes after the first.
        if (repeats is null) return;
        _out.WriteByte(0x21);
        _out.WriteByte(0xFF);
        _out.WriteByte(0x0B);
        _out.Write(Encoding.ASCII.GetBytes("NETSCAPE2.0"));
        _out.WriteByte(0x03);
        _out.WriteByte(0x01);
        WriteU16(repeats.Value);
        _out.WriteByte(0); // block terminator
    }

    public void AddFrame(SD.Bitmap frame) => AddFrame(frame, _delayCentiseconds);

    internal void AddFrame(SD.Bitmap frame, double centiseconds)
    {
        if (_finished) throw new InvalidOperationException("Encoder already finished.");
        if (frame.Width != _width || frame.Height != _height)
            throw new ArgumentException($"Frame is {frame.Width}×{frame.Height}, expected {_width}×{_height}.", nameof(frame));

        var format = frame.PixelFormat == PixelFormat.Format32bppRgb
            ? PixelFormat.Format32bppRgb : PixelFormat.Format32bppArgb;
        var data = frame.LockBits(new SD.Rectangle(0, 0, _width, _height), ImageLockMode.ReadOnly, format);
        try
        {
            Array.Clear(_palette);
            if (!TryIndexExact(data)) Quantize(data);
        }
        finally { frame.UnlockBits(data); }

        // Round the timeline, not each interval. At 30 fps this gives 3,4,3...
        _requestedTime += Math.Clamp(centiseconds, 2, ushort.MaxValue);
        long end = (long)Math.Round(_requestedTime, MidpointRounding.AwayFromZero);
        WriteGraphicControlExtension(checked((int)(end - _writtenTime)));
        _writtenTime = end;
        WriteImageDescriptorAndPalette();
        WriteLzwImageData(_indices, _width * _height);
    }

    // Flat UI frames often fit the palette exactly. Stop on the first excess
    // colour and overwrite the partial indices in the quantized path.
    private unsafe bool TryIndexExact(BitmapData data)
    {
        Array.Fill(_exactKeys, -1);
        int colors = 0, pos = 0;
        for (int y = 0; y < _height; y++)
        {
            int* row = (int*)((byte*)data.Scan0 + (nint)y * data.Stride);
            for (int x = 0; x < _width; x++)
            {
                int rgb = row[x] & 0xffffff;
                int slot = (int)(((uint)rgb * 2654435761u) >> 22);
                while (_exactKeys[slot] != rgb)
                {
                    if (_exactKeys[slot] == -1)
                    {
                        if (colors == _paletteColors) return false;
                        _exactKeys[slot] = rgb;
                        _palette[colors * 3] = (byte)(rgb >> 16);
                        _palette[colors * 3 + 1] = (byte)(rgb >> 8);
                        _palette[colors * 3 + 2] = (byte)rgb;
                        _exactIndices[slot] = (byte)colors++;
                        break;
                    }
                    slot = (slot + 1) & 1023;
                }
                _indices[pos++] = _exactIndices[slot];
            }
        }
        return true;
    }

    private static int BinIndex(uint p) =>
        (int)(((p >> 9) & 0x7c00) | ((p >> 6) & 0x3e0) | ((p >> 3) & 31));

    private unsafe void Quantize(BitmapData data)
    {
        var bins = _bins ??= new Bin[BinCount];
        int used = 0;
        try
        {
            for (int y = 0; y < _height; y++)
            {
                uint* row = (uint*)((byte*)data.Scan0 + (nint)y * data.Stride);
                for (int x = 0; x < _width; x++)
                {
                    uint rgb = row[x];
                    int key = BinIndex(rgb);
                    ref Bin bin = ref bins[key];
                    if (bin.Count++ == 0) _touched[used++] = (ushort)key;
                    bin.R += (byte)(rgb >> 16);
                    bin.G += (byte)(rgb >> 8);
                    bin.B += (byte)rgb;
                }
            }

            _quantizer.Reset();
            for (int i = 0; i < used; i++)
            {
                int key = _touched[i];
                _quantizer.AddColor(key, in bins[key]);
            }
            _quantizer.BuildPalette(_palette);
            for (int i = 0; i < used; i++)
            {
                int key = _touched[i];
                _indexMap[key] = (byte)_quantizer.GetPaletteIndex(key);
            }
        }
        finally
        {
            for (int i = 0; i < used; i++) bins[_touched[i]] = default;
        }

        int pos = 0;
        for (int y = 0; y < _height; y++)
        {
            uint* row = (uint*)((byte*)data.Scan0 + (nint)y * data.Stride);
            for (int x = 0; x < _width; x++)
                _indices[pos++] = _indexMap[BinIndex(row[x])];
        }
    }

    /// <summary>Writes the GIF trailer. Idempotent.</summary>
    public void Finish()
    {
        if (_finished) return;
        _finished = true;
        _out.WriteByte(0x3B);
        _out.Flush();
    }

    public void Dispose()
    {
        try { Finish(); }
        catch { /* stream may already be broken; Dispose must not throw */ }
        _out.Dispose();
    }

    private void WriteGraphicControlExtension(int delay)
    {
        _out.WriteByte(0x21);
        _out.WriteByte(0xF9);
        _out.WriteByte(0x04);
        _out.WriteByte(0x04); // disposal method 1 (do not dispose), no transparency
        WriteU16(delay);
        _out.WriteByte(0);    // transparent color index (unused)
        _out.WriteByte(0);    // block terminator
    }

    private void WriteImageDescriptorAndPalette()
    {
        _out.WriteByte(0x2C);
        WriteU16(0);
        WriteU16(0);
        WriteU16(_width);
        WriteU16(_height);
        _out.WriteByte(0x87); // local color table, 256 entries, not interlaced
        _out.Write(_palette, 0, _palette.Length);
    }

    // ---- LZW (GIF variant: variable code size, LSB-first, 255-byte sub-blocks) ----

    private ulong NextDictionary()
    {
        if (++_generation == 0)
        {
            Array.Clear(_lzw);
            _generation = 1;
        }
        return (ulong)_generation << 32;
    }

    private void WriteLzwImageData(byte[] indices, int count)
    {
        _out.WriteByte(MinCodeSize);
        ulong generation = NextDictionary();
        _blockLen = 0;
        _bitBuffer = 0;
        _bitCount = 0;
        int codeSize = MinCodeSize + 1;
        int nextCode = EndCode + 1;

        WriteCode(ClearCode, codeSize);
        int prefix = indices[0];
        for (int i = 1; i < count; i++)
        {
            int k = indices[i];
            int key = (prefix << 8) | k;
            int slot = (int)(((uint)key * 2654435761u) >> 19);
            ulong tag = generation | ((ulong)(uint)key << 12);
            while ((_lzw[slot] >> 32) == _generation && (_lzw[slot] & ~4095UL) != tag)
                slot = (slot + 1) & 8191;
            if ((_lzw[slot] & ~4095UL) == tag)
            {
                prefix = (int)(_lzw[slot] & 4095);
                continue;
            }

            WriteCode(prefix, codeSize);
            _lzw[slot] = tag | (uint)nextCode++;
            // The decoder adds entries one emission behind the encoder, so it
            // bumps its code size one step later than our counter suggests:
            // grow at 2^codeSize + 1, not 2^codeSize (capped at 12 bits).
            if (nextCode == (1 << codeSize) + 1 && codeSize < 12)
                codeSize++;
            if (nextCode >= MaxLzwCode)
            {
                WriteCode(ClearCode, codeSize);
                generation = NextDictionary();
                codeSize = MinCodeSize + 1;
                nextCode = EndCode + 1;
            }
            prefix = k;
        }

        WriteCode(prefix, codeSize);
        // The last prefix can itself advance the decoder to a wider end code.
        if (nextCode == (1 << codeSize) && codeSize < 12) codeSize++;
        WriteCode(EndCode, codeSize);
        if (_bitCount > 0)
        {
            WriteDataByte((byte)_bitBuffer);
            _bitBuffer = 0;
            _bitCount = 0;
        }
        FlushBlock();
        _out.WriteByte(0); // image data terminator
    }

    private void WriteCode(int code, int bits)
    {
        _bitBuffer |= code << _bitCount;
        _bitCount += bits;
        while (_bitCount >= 8)
        {
            WriteDataByte((byte)_bitBuffer);
            _bitBuffer >>= 8;
            _bitCount -= 8;
        }
    }

    private void WriteDataByte(byte b)
    {
        _block[_blockLen++] = b;
        if (_blockLen == 255)
            FlushBlock();
    }

    private void FlushBlock()
    {
        if (_blockLen == 0) return;
        _out.WriteByte((byte)_blockLen);
        _out.Write(_block, 0, _blockLen);
        _blockLen = 0;
    }

    private void WriteU16(int value)
    {
        _out.WriteByte((byte)(value & 0xFF));
        _out.WriteByte((byte)((value >> 8) & 0xFF));
    }

    // ---- Octree color quantization ----

    private sealed class OctreeNode
    {
        public OctreeNode?[]? Children;
        public bool IsLeaf;
        public long R, G, B, Count;
        public int PaletteIndex;
    }

    /// <summary>
    /// Octree quantizer with a bounded tree: colors descend five levels
    /// (rgb555 paths, at most ~37k nodes regardless of input) while the color
    /// sums keep full 8-bit precision. Reduction happens once at palette-build
    /// time, merging the least-populated branches bottom-up, which avoids the
    /// quality collapse of reduce-while-adding on high-color frames.
    /// </summary>
    private sealed class OctreeQuantizer
    {
        private const int Depth = 5;

        private readonly OctreeNode _root = new() { Children = new OctreeNode?[8] };
        private readonly List<OctreeNode>[] _levels; // internal nodes by level; leaves live at Depth
        private readonly int _maxColors;
        private int _leafCount;

        public OctreeQuantizer(int maxColors)
        {
            _maxColors = maxColors;
            _levels = new List<OctreeNode>[Depth];
            for (int i = 0; i < _levels.Length; i++)
                _levels[i] = new List<OctreeNode>();
        }

        // Reuse the previous tree's storage even if the next frame visits
        // different branches. Growth is bounded by the full five-level tree.
        private readonly List<OctreeNode> _pool = new();
        private int _used;

        public void Reset()
        {
            _used = _leafCount = 0;
            foreach (var level in _levels) level.Clear();
            _levels[0].Add(_root);
            _root.Count = _root.R = _root.G = _root.B = 0;
            _root.IsLeaf = false;
            Array.Clear(_root.Children!);
        }

        private OctreeNode RentNode()
        {
            if (_used == _pool.Count) _pool.Add(new OctreeNode());
            var node = _pool[_used++];
            node.Count = node.R = node.G = node.B = 0;
            node.IsLeaf = false;
            if (node.Children != null) Array.Clear(node.Children);
            return node;
        }

        public void AddColor(int key, in Bin bin)
        {
            int r = key >> 10, g = key >> 5, b = key;
            int weight = bin.Count;
            var node = _root;
            node.Count += weight; // Count is the subtree weight, used to merge sparse branches first
            for (int level = 0; level < Depth; level++)
            {
                int shift = 4 - level;
                int idx = (((r >> shift) & 1) << 2) | (((g >> shift) & 1) << 1) | ((b >> shift) & 1);
                var child = node.Children![idx];
                if (child is null)
                {
                    child = RentNode();
                    if (level == Depth - 1)
                    {
                        child.IsLeaf = true;
                        _leafCount++;
                    }
                    else
                    {
                        child.Children ??= new OctreeNode?[8];
                        _levels[level + 1].Add(child);
                    }
                    node.Children[idx] = child;
                }
                child.Count += weight;
                node = child;
            }

            node.R += bin.R;
            node.G += bin.G;
            node.B += bin.B;
        }

        /// <summary>
        /// Reduces to at most the palette size, fills RGB triplets into
        /// <paramref name="palette768"/>, and returns the color count.
        /// Call once, before <see cref="GetPaletteIndex"/>.
        /// </summary>
        public int BuildPalette(byte[] palette768)
        {
            // Bottom-up: a level is only processed once everything below it is
            // a leaf, so every merge folds leaf children into their parent.
            for (int level = Depth - 1; level >= 0 && _leafCount > _maxColors; level--)
            {
                var list = _levels[level];
                list.Sort(static (a, b) => a.Count.CompareTo(b.Count));
                foreach (var node in list)
                {
                    if (_leafCount <= _maxColors) break;
                    Merge(node);
                }
            }

            int index = 0;
            Walk(_root, palette768, ref index);
            return index;
        }

        private void Merge(OctreeNode node)
        {
            if (node.IsLeaf) return;
            int mergedChildren = 0;
            for (int i = 0; i < 8; i++)
            {
                var child = node.Children![i];
                if (child is null) continue;
                node.R += child.R;
                node.G += child.G;
                node.B += child.B; // Count is already the subtree total
                node.Children[i] = null;
                mergedChildren++;
            }
            node.IsLeaf = true;
            _leafCount += 1 - mergedChildren;
        }

        private static void Walk(OctreeNode node, byte[] palette, ref int index)
        {
            if (node.IsLeaf)
            {
                long c = Math.Max(1, node.Count);
                node.PaletteIndex = index;
                palette[index * 3] = (byte)(node.R / c);
                palette[index * 3 + 1] = (byte)(node.G / c);
                palette[index * 3 + 2] = (byte)(node.B / c);
                index++;
                return;
            }
            foreach (var child in node.Children!)
            {
                if (child is not null)
                    Walk(child, palette, ref index);
            }
        }

        public int GetPaletteIndex(int key)
        {
            int r = key >> 10, g = key >> 5, b = key;
            var node = _root;
            for (int level = 0; !node.IsLeaf; level++)
            {
                int shift = 4 - level;
                int idx = (((r >> shift) & 1) << 2) | (((g >> shift) & 1) << 1) | ((b >> shift) & 1);
                var child = node.Children![idx];
                if (child is null)
                {
                    // Only reachable for colors that were never added; fall back
                    // to any populated branch instead of crashing.
                    child = Array.Find(node.Children, c => c is not null)
                        ?? throw new InvalidOperationException("Octree palette lookup failed.");
                }
                node = child;
            }
            return node.PaletteIndex;
        }
    }
}
