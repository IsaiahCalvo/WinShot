#include "media_files.hpp"
#include "rust_core.hpp"
#include <wincodec.h>
#include <algorithm>
#include <cstring>

namespace ws {
namespace {
ComPtr<IWICImagingFactory> Wic() {
    ComPtr<IWICImagingFactory> factory;
    Check(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)));
    return factory;
}
UINT Metadata(IWICMetadataQueryReader* reader, const wchar_t* name, UINT fallback = 0) {
    PROPVARIANT value{};
    if (FAILED(reader->GetMetadataByName(name, &value))) return fallback;
    const auto number = value.vt == VT_UI2 ? value.uiVal : value.vt == VT_UI1 ? value.bVal : fallback;
    PropVariantClear(&value);
    return number;
}
struct Step { UINT index; USHORT delay; };
std::vector<Step> Timeline(UINT first, UINT last, UINT fps, bool reverse) {
    if (last < first || fps < 1 || fps > 100 || last - first >= 10000) Check(E_INVALIDARG);
    std::vector<Step> result;
#ifdef WINSHOT_USE_RUST_CORE
    std::vector<std::uint16_t> delays(last-first+1, 1);
    CoreBuffer timeline;
    if (winshot_gif_timeline(delays.data(), delays.size(), 0, last-first,
        {fps,1,1,reverse ? 1u : 0u}, &timeline.value) != WINSHOT_OK || timeline.value.len % 6) Check(E_FAIL);
    for (size_t i = 0; i < timeline.value.len; i += 6) {
        const auto p = timeline.value.data+i;
        const auto index = UINT(p[0]) | UINT(p[1])<<8 | UINT(p[2])<<16 | UINT(p[3])<<24;
        if (index > last-first) Check(E_FAIL);
        result.push_back({index+first, USHORT(UINT(p[4]) | UINT(p[5])<<8)});
    }
#else
    auto add = [&](UINT index) {
        auto n = result.size();
        const auto rounded = [&](size_t frame) { return (frame * 100 + fps / 2) / fps; };
        result.push_back({index, static_cast<USHORT>(rounded(n + 1) - rounded(n))});
    };
    for (auto i = first;; ++i) { add(i); if (i == last) break; }
    if (reverse) for (auto i = last; i > first + 1;) add(--i);
#endif
    return result;
}
std::vector<BYTE> EncodeGif(const std::vector<Step>& timeline, UINT repeats,
    const std::function<const Image&(UINT)>& imageAt) {
    if (timeline.empty() || repeats > USHRT_MAX) Check(E_INVALIDARG);
    auto factory = Wic();
    ComPtr<IStream> stream;
    Check(CreateStreamOnHGlobal(nullptr, TRUE, &stream));
    ComPtr<IWICBitmapEncoder> encoder;
    Check(factory->CreateEncoder(GUID_ContainerFormatGif, nullptr, &encoder));
    Check(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache));
    ComPtr<IWICPalette> palette;
    Check(factory->CreatePalette(&palette));
    Check(palette->InitializePredefined(WICBitmapPaletteTypeFixedHalftone256, FALSE));
    Check(encoder->SetPalette(palette.Get()));
    for (const auto step : timeline) {
        const auto& image = imageAt(step.index);
        ComPtr<IWICBitmap> bitmap;
        Check(factory->CreateBitmapFromMemory(image.width, image.height, GUID_WICPixelFormat32bppBGRA,
            image.width * 4, static_cast<UINT>(image.pixels.size()), const_cast<BYTE*>(image.pixels.data()), &bitmap));
        ComPtr<IWICFormatConverter> indexed;
        Check(factory->CreateFormatConverter(&indexed));
        Check(indexed->Initialize(bitmap.Get(), GUID_WICPixelFormat8bppIndexed, WICBitmapDitherTypeNone,
            palette.Get(), 0, WICBitmapPaletteTypeCustom));
        ComPtr<IWICBitmapFrameEncode> frame;
        Check(encoder->CreateNewFrame(&frame, nullptr));
        Check(frame->Initialize(nullptr));
        Check(frame->SetSize(image.width, image.height));
        auto format = GUID_WICPixelFormat8bppIndexed;
        Check(frame->SetPixelFormat(&format));
        if (format != GUID_WICPixelFormat8bppIndexed) Check(E_FAIL);
        ComPtr<IWICMetadataQueryWriter> metadata;
        Check(frame->GetMetadataQueryWriter(&metadata));
        PROPVARIANT delay{};
        delay.vt = VT_UI2;
        delay.uiVal = step.delay;
        Check(metadata->SetMetadataByName(L"/grctlext/Delay", &delay));
        Check(frame->WriteSource(indexed.Get(), nullptr));
        Check(frame->Commit());
    }
    Check(encoder->Commit());
    STATSTG size{};
    Check(stream->Stat(&size, STATFLAG_NONAME));
    if (size.cbSize.QuadPart < 14 || size.cbSize.QuadPart > 256 * 1024 * 1024) Check(E_FAIL);
    std::vector<BYTE> output(static_cast<size_t>(size.cbSize.QuadPart));
    Check(stream->Seek({}, STREAM_SEEK_SET, nullptr));
    ULONG read{};
    Check(stream->Read(output.data(), static_cast<ULONG>(output.size()), &read));
    if (read != output.size() || memcmp(output.data(), "GIF", 3)) Check(E_FAIL);
    if (repeats != 1) {
        // The GIF extension stores repeat count after the first playback, or zero for forever.
        const UINT loops = repeats ? repeats - 1 : 0;
        const BYTE extension[]{0x21, 0xff, 11, 'N','E','T','S','C','A','P','E','2','.','0',
            3, 1, BYTE(loops), BYTE(loops >> 8), 0};
        const size_t at = 13 + ((output[10] & 0x80) ? 3u * (2u << (output[10] & 7)) : 0u);
        if (at >= output.size()) Check(E_FAIL);
        output.insert(output.begin() + at, std::begin(extension), std::end(extension));
    }
    return output;
}
}

struct GifFile::State {
    std::vector<Image> images;
};
GifFile::GifFile(const wchar_t* path) : state(std::make_shared<State>()) {
    auto factory = Wic();
    ComPtr<IWICBitmapDecoder> decoder;
    Check(factory->CreateDecoderFromFilename(path, nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder));
    GUID format{};
    Check(decoder->GetContainerFormat(&format));
    if (format != GUID_ContainerFormatGif) Check(E_INVALIDARG);
    ComPtr<IWICMetadataQueryReader> global;
    Check(decoder->GetMetadataQueryReader(&global));
    const auto width = Metadata(global.Get(), L"/logscrdesc/Width"), height = Metadata(global.Get(), L"/logscrdesc/Height");
    UINT frames{};
    Check(decoder->GetFrameCount(&frames));
    const auto bytes = uint64_t(width) * height * 4;
    if (!bytes || !frames || bytes > 192 * 1024 * 1024 / frames) Check(E_INVALIDARG);
    Image canvas{width, height, std::vector<BYTE>(static_cast<size_t>(bytes), 255)};
    state->images.reserve(frames);
    for (UINT index = 0; index < frames; ++index) {
        ComPtr<IWICBitmapFrameDecode> frame;
        Check(decoder->GetFrame(index, &frame));
        ComPtr<IWICMetadataQueryReader> metadata;
        Check(frame->GetMetadataQueryReader(&metadata));
        const auto left = Metadata(metadata.Get(), L"/imgdesc/Left"), top = Metadata(metadata.Get(), L"/imgdesc/Top");
        const auto disposal = Metadata(metadata.Get(), L"/grctlext/Disposal");
        UINT w{}, h{};
        Check(frame->GetSize(&w, &h));
        if (left > width || top > height || w > width - left || h > height - top) Check(E_INVALIDARG);
        ComPtr<IWICFormatConverter> converter;
        Check(factory->CreateFormatConverter(&converter));
        Check(converter->Initialize(frame.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone,
            nullptr, 0, WICBitmapPaletteTypeCustom));
        std::vector<BYTE> pixels(size_t(w) * h * 4);
        Check(converter->CopyPixels(nullptr, w * 4, static_cast<UINT>(pixels.size()), pixels.data()));
        auto next = canvas;
        for (UINT y = 0; y < h; ++y) for (UINT x = 0; x < w; ++x) {
            const auto original = pixels.data() + (size_t(y) * w + x) * 4;
            auto destination = next.pixels.data() + (size_t(y + top) * width + x + left) * 4;
            if (original[3]) memcpy(destination, original, 4);
        }
        if (disposal != 3) {
            canvas = next;
            if (disposal == 2) for (UINT y = 0; y < h; ++y)
                memset(canvas.pixels.data() + (size_t(y + top) * width + left) * 4, 255, size_t(w) * 4);
        }
        state->images.push_back(std::move(next));
    }
}
UINT GifFile::Count() const { return static_cast<UINT>(state->images.size()); }
Image GifFile::Frame(UINT index) const { return state->images.at(index); }
void SaveGifFrames(const wchar_t* path, UINT count, UINT fps, const std::function<const Image&(UINT)>& frame) {
    if (!count) Check(E_INVALIDARG);
    const auto bytes=EncodeGif(Timeline(0,count-1,fps,false),0,frame);
    WriteLocalFile(path,bytes.data(),bytes.size());
}
void GifFile::Save(const wchar_t* path, UINT first, UINT last, UINT fps, bool pingPong, UINT repeats) const {
    if (last >= Count()) Check(E_INVALIDARG);
    const auto bytes = EncodeGif(Timeline(first, last, fps, pingPong), repeats,
        [&](UINT index) -> const Image& { return state->images.at(index); });
    WriteLocalFile(path, bytes.data(), bytes.size());
}

void TestGifLoops() {
    const Image frame{1,1,{0,0,255,255}};
    constexpr BYTE signature[]{0x21,0xFF,11,'N','E','T','S','C','A','P','E','2','.','0'};
    for (const UINT plays : {1u,0u,4u,514u}) {
        const auto bytes = EncodeGif({{0,3}},plays,[&](UINT) -> const Image& { return frame; });
        const auto block = std::search(bytes.begin(),bytes.end(),std::begin(signature),std::end(signature));
        if (plays == 1) {
            if (block != bytes.end()) Check(E_FAIL);
            continue;
        }
        if (bytes.end()-block < 19) Check(E_FAIL);
        const UINT repeats = plays ? plays-1 : 0;
        const BYTE expected[]{3,1,BYTE(repeats),BYTE(repeats>>8),0};
        if (!std::equal(std::begin(expected),std::end(expected),block+std::size(signature))) Check(E_FAIL);
    }
}

void TestGifEdit(const wchar_t* base) {
    const auto sequence = Timeline(2, 5, 24, true);
    const UINT expected[]{2, 3, 4, 5, 4, 3};
    UINT delay{};
    if (sequence.size() != std::size(expected) || Timeline(0, 0, 30, true).size() != 1) Check(E_FAIL);
    for (size_t index = 0; index < sequence.size(); ++index) {
        if (sequence[index].index != expected[index]) Check(E_FAIL);
        delay += sequence[index].delay;
    }
    if (delay != 25) Check(E_FAIL);
    Image pixels{2, 2, {0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255}};
    const auto gif = EncodeGif(sequence, 0, [&](UINT) -> const Image& { return pixels; });
    const auto path = std::wstring(base) + L".timeline.gif";
    struct Cleanup { const wchar_t* path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    WriteLocalFile(path.c_str(), gif.data(), gif.size());
    const GifFile decoded(path.c_str());
    if (decoded.Count() != 6 || decoded.Frame(5).pixels != pixels.pixels) Check(E_FAIL);
    auto factory = Wic();
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICMetadataQueryReader> metadata;
    Check(factory->CreateDecoderFromFilename(path.c_str(), nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder));
    Check(decoder->GetFrame(2, &frame));
    Check(frame->GetMetadataQueryReader(&metadata));
    if (Metadata(metadata.Get(), L"/grctlext/Delay") != sequence[2].delay) Check(E_FAIL);
    constexpr std::string_view loop = "NETSCAPE2.0";
    if (std::search(gif.begin(), gif.end(), loop.begin(), loop.end()) == gif.end()) Check(E_FAIL);
}
}
