#include "media_files.hpp"
#include "settings.hpp"
#include "rust_core.hpp"
#include <wincodec.h>
#include <algorithm>
#include <cstring>
#include <cmath>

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
unsigned RoundEven(double value) {
    const auto whole=unsigned(value);
    const auto fraction=value-whole;
    return whole + (fraction>.5 || (fraction==.5 && whole%2));
}
Image GifTransform(const Image& image, GifOutput output) {
    auto w=image.width, h=image.height;
    if (output.aspect>0) {
        if (w>h*output.aspect) w=std::max(1u,RoundEven(h*output.aspect));
        else h=std::max(1u,RoundEven(w/output.aspect));
    }
    const auto left=(image.width-w)/2, top=(image.height-h)/2;
    const auto width=std::max(1u,RoundEven(w*output.scale)), height=std::max(1u,RoundEven(h*output.scale));
    Image resized{width,height,std::vector<BYTE>(size_t(width)*height*4)};
    for (UINT y=0;y<height;++y) for (UINT x=0;x<width;++x)
        memcpy(resized.pixels.data()+(size_t(y)*width+x)*4,
            image.pixels.data()+(size_t(top+uint64_t(y)*h/height)*image.width+left+uint64_t(x)*w/width)*4,4);
    return resized;
}
std::vector<BYTE> SelectPalette(IWICPalette* palette,IWICBitmap* bitmap,const Image& image,UINT limit) {
    std::array<WICColor,256> colors{};
    std::vector<BYTE> indices(image.pixels.size()/4);
    UINT count{};
    for (size_t i=0;i<indices.size();++i) {
        const auto* p=image.pixels.data()+i*4;
        const WICColor color=0xff000000u | (UINT(p[2])<<16) | (UINT(p[1])<<8) | p[0];
        const auto end=colors.begin()+count;
        const auto found=std::find(colors.begin(),end,color);
        if (found==end) {
            if (count==limit) {
                Check(palette->InitializeFromBitmap(bitmap,limit,FALSE));
                return {};
            }
            colors[count++]=color;
        }
        indices[i]=BYTE(found-colors.begin());
    }
    Check(palette->InitializeCustom(colors.data(),std::max(2u,count)));
    return indices;
}
std::vector<BYTE> EncodeGif(const std::vector<Step>& timeline, UINT repeats,
    const std::function<const Image&(UINT)>& imageAt, GifOutput outputOptions={},bool* usedExactPalette=nullptr) {
    if (timeline.empty() || repeats > USHRT_MAX || outputOptions.palette<2 || outputOptions.palette>256) Check(E_INVALIDARG);
    auto factory = Wic();
    ComPtr<IStream> stream;
    Check(CreateStreamOnHGlobal(nullptr, TRUE, &stream));
    ComPtr<IWICBitmapEncoder> encoder;
    Check(factory->CreateEncoder(GUID_ContainerFormatGif, nullptr, &encoder));
    Check(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache));
    ComPtr<IWICPalette> palette;
    Check(factory->CreatePalette(&palette));
    for (const auto step : timeline) {
        const auto& source=imageAt(step.index);
        Image transformed;
        if (outputOptions.aspect>0 || outputOptions.scale!=1) transformed=GifTransform(source,outputOptions);
        const auto& image=transformed.pixels.empty() ? source : transformed;
        ComPtr<IWICBitmap> bitmap;
        Check(factory->CreateBitmapFromMemory(image.width, image.height, GUID_WICPixelFormat32bppBGRA,
            image.width * 4, static_cast<UINT>(image.pixels.size()), const_cast<BYTE*>(image.pixels.data()), &bitmap));
        std::vector<BYTE> indices;
        if (outputOptions.optimize) indices=SelectPalette(palette.Get(),bitmap.Get(),image,outputOptions.palette);
        else Check(palette->InitializeFromBitmap(bitmap.Get(),outputOptions.palette,FALSE));
        if (usedExactPalette) *usedExactPalette=!indices.empty();
        ComPtr<IWICBitmapFrameEncode> frame;
        Check(encoder->CreateNewFrame(&frame, nullptr));
        Check(frame->Initialize(nullptr));
        Check(frame->SetSize(image.width, image.height));
        Check(frame->SetPalette(palette.Get()));
        auto format = GUID_WICPixelFormat8bppIndexed;
        Check(frame->SetPixelFormat(&format));
        if (format != GUID_WICPixelFormat8bppIndexed) Check(E_FAIL);
        ComPtr<IWICMetadataQueryWriter> metadata;
        Check(frame->GetMetadataQueryWriter(&metadata));
        PROPVARIANT delay{};
        delay.vt = VT_UI2;
        delay.uiVal = step.delay;
        Check(metadata->SetMetadataByName(L"/grctlext/Delay", &delay));
        if (indices.empty()) {
            ComPtr<IWICFormatConverter> indexed;
            Check(factory->CreateFormatConverter(&indexed));
            Check(indexed->Initialize(bitmap.Get(),GUID_WICPixelFormat8bppIndexed,WICBitmapDitherTypeNone,
                palette.Get(),0,WICBitmapPaletteTypeCustom));
            Check(frame->WriteSource(indexed.Get(),nullptr));
        } else Check(frame->WritePixels(image.height,image.width,UINT(indices.size()),indices.data()));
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
    std::vector<UINT> delays;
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
        state->delays.push_back(Metadata(metadata.Get(),L"/grctlext/Delay"));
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
UINT GifFile::Delay(UINT index) const { return state->delays.at(index); }
void SaveGifFrames(const wchar_t* path, UINT count, UINT fps, const std::function<const Image&(UINT)>& frame,GifOutput options) {
    if (!count) Check(E_INVALIDARG);
    const auto bytes=EncodeGif(Timeline(0,count-1,fps,false),0,frame,options);
    WriteLocalFile(path,bytes.data(),bytes.size());
}
void GifFile::Save(const wchar_t* path, UINT first, UINT last, UINT fps, bool pingPong, UINT repeats,
    GifOutput output, std::stop_token stop) const {
    if (last >= Count()) Check(E_INVALIDARG);
    const auto bytes = EncodeGif(Timeline(first, last, fps, pingPong), repeats,
        [&](UINT index) -> const Image& { CheckMediaCancellation(stop); return state->images.at(index); },output);
    CheckMediaCancellation(stop);
    WriteLocalFile(path, bytes.data(), bytes.size());
}

GifOutput RecordingGifOptions(const NativeSettings& settings,UINT w,UINT h) {
    constexpr UINT edges[]{0,480,720,1080}, colors[]{256,128,32};
    GifOutput options;
    const auto ceiling=edges[settings.gifSize];
    options.scale=ceiling ? std::min(1.,double(ceiling)/std::max(w,h)) :
        std::min({1.,960./w,540./h});
    options.palette=colors[settings.gifQuality];
    options.optimize=settings.optimizeGif!=0;
    return options;
}
void TestGifPreferences(PCWSTR base,unsigned control) {
    const auto config=std::wstring(base)+L".recording-gif.ini";
    const auto path=std::wstring(base)+L".recording-options.gif";
    struct Cleanup {
        PCWSTR config,path;
        ~Cleanup() { DeleteFileW(config); DeleteFileW(path); }
    } cleanup{config.c_str(),path.c_str()};
    Image frame{640,40,std::vector<BYTE>(640*40*4,255)};
    for (UINT y=0;y<40;++y) for (UINT x=0;x<640;++x) {
        auto pixel=frame.pixels.data()+4*(y*640+x);
        if (control==92) { pixel[0]=BYTE(x%3*127); pixel[1]=70; pixel[2]=120; }
        else { pixel[0]=BYTE(x%256); pixel[1]=BYTE(y*5); pixel[2]=120; }
    }
    auto prefs=DefaultSettings();
    Image before;
    UINT previousColors{};
    for (unsigned setting=0;setting<2;++setting) {
        if (control==90) prefs.gifQuality=setting*2;
        if (control==91) prefs.gifSize=setting;
        if (control==92) prefs.optimizeGif=1-setting;
        WriteSettingsFile(config,prefs);
        const auto reopened=ReadSettingsFile(config);
        if (reopened.gifQuality!=prefs.gifQuality || reopened.gifSize!=prefs.gifSize ||
            reopened.optimizeGif!=prefs.optimizeGif) Check(E_FAIL);
        const auto opts=RecordingGifOptions(reopened,frame.width,frame.height);
        if (control==92) {
            bool exact{};
            const auto bytes=EncodeGif({{0,8}},0,[&](UINT)->const Image& { return frame; },opts,&exact);
            if (exact!=!setting) Check(E_FAIL);
            WriteLocalFile(path.c_str(),bytes.data(),bytes.size());
        } else SaveGifFrames(path.c_str(),1,12,[&](UINT)->const Image& { return frame; },opts);
        GifFile file(path.c_str());
        auto output=file.Frame(0);
        if (file.Count()!=1) Check(E_FAIL);
        if (control==91 && (output.width!=(setting ? 480u : 640u) || output.height!=(setting ? 30u : 40u))) Check(E_FAIL);
        auto factory=Wic();
        ComPtr<IWICBitmapDecoder> decoder;
        ComPtr<IWICBitmapFrameDecode> decoded;
        ComPtr<IWICPalette> palette;
        Check(factory->CreateDecoderFromFilename(path.c_str(),nullptr,GENERIC_READ,WICDecodeMetadataCacheOnDemand,&decoder));
        Check(decoder->GetFrame(0,&decoded));
        Check(factory->CreatePalette(&palette));
        Check(decoded->CopyPalette(palette.Get()));
        UINT colors{};
        Check(palette->GetColorCount(&colors));
        if (control==90 && setting && (colors>=previousColors || colors>32 || output.pixels==before.pixels)) Check(E_FAIL);
        if (control==92 && (output.width!=frame.width || output.height!=frame.height ||
            (!setting && (colors>4 || output.pixels!=frame.pixels)))) Check(E_FAIL);
        previousColors=colors; before=std::move(output);
    }
}
void TestGifOutput(PCWSTR base,bool paletteTest) {
    const auto path=std::wstring(base)+L".gif-output.gif";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    const auto verify=[&](const Image& input,GifOutput options,UINT maxPalette) {
        const auto encode=[&] { return EncodeGif({{0,5}},1,[&](UINT) -> const Image& { return input; },options); };
        const auto bytes=encode();
        if (encode()!=bytes) Check(HRESULT_FROM_WIN32(ERROR_INVALID_DATA));
        WriteLocalFile(path.c_str(),bytes.data(),bytes.size());
        auto factory=Wic();
        ComPtr<IWICBitmapDecoder> decoder;
        ComPtr<IWICBitmapFrameDecode> frame;
        ComPtr<IWICPalette> palette;
        Check(factory->CreateDecoderFromFilename(path.c_str(),nullptr,GENERIC_READ,WICDecodeMetadataCacheOnDemand,&decoder));
        Check(decoder->GetFrame(0,&frame));
        Check(factory->CreatePalette(&palette));
        Check(frame->CopyPalette(palette.Get()));
        UINT count{};
        Check(palette->GetColorCount(&count));
        if (count<2 || count>maxPalette || (count & (count-1))) Check(HRESULT_FROM_WIN32(ERROR_INVALID_INDEX));
        return GifFile(path.c_str()).Frame(0);
    };
    if (paletteTest) {
        const Image flat{5,1,{4,31,99,255,2,11,33,255,8,6,5,255,4,31,99,255,2,11,33,255}};
        if (verify(flat,{},4).pixels!=flat.pixels) Check(HRESULT_FROM_WIN32(ERROR_BAD_FORMAT));
        Image gradient{32,32,std::vector<BYTE>(32*32*4,255)};
        for (UINT i=0;i<1024;++i) {
            gradient.pixels[i*4]=BYTE(i%32*8);
            gradient.pixels[i*4+1]=BYTE(i/32*8);
            gradient.pixels[i*4+2]=100;
        }
        const auto high=verify(gradient,{},256);
        const auto low=verify(gradient,{0,1,32},32);
        if (high.pixels==low.pixels || high.width!=32 || high.height!=32 || low.width!=32 || low.height!=32) Check(E_FAIL);
        unsigned totalError{};
        for (size_t i=0;i<gradient.pixels.size();i+=4) {
            if (abs(int(high.pixels[i+2])-100)>8) Check(HRESULT_FROM_WIN32(ERROR_INVALID_DATA));
            totalError+=unsigned(abs(int(high.pixels[i])-gradient.pixels[i])+
                abs(int(high.pixels[i+1])-gradient.pixels[i+1]));
        }
        if (totalError>12*2*1024) Check(HRESULT_FROM_WIN32(ERROR_INVALID_PIXEL_FORMAT));
    } else {
        Image input{203,101,std::vector<BYTE>(203*101*4,255)};
        for (UINT y=0;y<input.height;++y) for (UINT x=0;x<input.width;++x)
            input.pixels[(size_t(y)*input.width+x)*4]=x<51 ? 10 : x>=152 ? 20 : 30;
        const auto crop=verify(input,{1,0.5},4);
        if (crop.width!=50 || crop.height!=50) Check(HRESULT_FROM_WIN32(ERROR_BAD_LENGTH));
        for (size_t i=0;i<crop.pixels.size();i+=4)
            if (crop.pixels[i]!=30) Check(HRESULT_FROM_WIN32(ERROR_INVALID_PIXEL_FORMAT));
        const auto native=verify(input,{},4);
        if (native.width!=203 || native.height!=101 || native.pixels!=input.pixels) Check(E_FAIL);
    }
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
