#pragma once
#include "native.hpp"
#include <algorithm>

namespace ws {
constexpr LONGLONG MediaSecond = 10000000;
constexpr UINT VideoAudioBytesPerSecond = 16000;
inline UINT VideoExportBitrate(UINT width, UINT height, UINT fps) {
    return UINT(std::max(100000ull, static_cast<unsigned long long>(width) * height * fps / 12));
}

struct GifOutput {
    double aspect{}, scale{1};
    UINT palette{256};
};
class GifFile {
    struct State;
    std::shared_ptr<State> state;
public:
    explicit GifFile(const wchar_t* path);
    UINT Count() const;
    Image Frame(UINT index) const;
    void Save(const wchar_t* path, UINT first, UINT last, UINT fps, bool pingPong, UINT repeats, GifOutput output={}) const;
};

void SaveGifFrames(const wchar_t* path, UINT count, UINT fps, const std::function<const Image&(UINT)>& frame);
void ConvertVideoToGif(const wchar_t* source, const wchar_t* destination, UINT frameCount, UINT fps);

struct VideoInfo { UINT width{}, height{}, fps{}, denominator{1}; LONGLONG duration{}; bool audio{}; };
VideoInfo InspectVideo(const wchar_t* path);
Image VideoFrame(const wchar_t* path, LONGLONG time);
void SaveVideo(const wchar_t* source, const wchar_t* destination, LONGLONG first, LONGLONG last,
    UINT width, UINT height, UINT fps, bool audio);
}
