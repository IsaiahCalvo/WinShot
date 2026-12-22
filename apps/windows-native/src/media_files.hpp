#pragma once
#include "native.hpp"
#include <algorithm>
#include <stop_token>

namespace ws {
constexpr LONGLONG MediaSecond = 10000000;
constexpr UINT VideoAudioBytesPerSecond = 16000;
inline UINT VideoExportBitrate(UINT width, UINT height, UINT fps, UINT divisor=12) {
    return UINT(std::max(100000ull, static_cast<unsigned long long>(width) * height * fps / divisor));
}
inline void CheckMediaCancellation(std::stop_token stop) {
    if (stop.stop_requested()) Check(HRESULT_FROM_WIN32(ERROR_CANCELLED));
}

struct NativeSettings;
struct GifOutput {
    double aspect{}, scale{1};
    UINT palette{256};
    bool optimize{true};
};
GifOutput RecordingGifOptions(const NativeSettings& settings,UINT width,UINT height);
class GifFile {
    struct State;
    std::shared_ptr<State> state;
public:
    explicit GifFile(const wchar_t* path);
    UINT Count() const;
    Image Frame(UINT index) const;
    UINT Delay(UINT index) const;
    void Save(const wchar_t* path, UINT first, UINT last, UINT fps, bool pingPong, UINT repeats,
        GifOutput output={}, std::stop_token stop={}) const;
};

void SaveGifFrames(const wchar_t* path, UINT count, UINT fps, const std::function<const Image&(UINT)>& frame,GifOutput options={});
void ConvertVideoToGif(const wchar_t* source, const wchar_t* destination, UINT frameCount, UINT fps,const NativeSettings& settings);

struct VideoInfo { UINT width{}, height{}, fps{}, denominator{1}; LONGLONG duration{}; bool audio{}; };
VideoInfo InspectVideo(const wchar_t* path);
Image VideoFrame(const wchar_t* path, LONGLONG time);
std::vector<Image> VideoThumbnails(const wchar_t* path, std::span<const LONGLONG> times, std::stop_token stop);
struct VideoOutput { UINT qualityDivisor{12}, audioChannels{}, audioBytesPerSecond{VideoAudioBytesPerSecond}; };
void SaveVideo(const wchar_t* source, const wchar_t* destination, LONGLONG first, LONGLONG last,
    UINT width, UINT height, UINT fps, bool audio, VideoOutput options={}, std::stop_token stop={});
}
