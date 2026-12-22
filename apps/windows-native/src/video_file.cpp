#include "media_files.hpp"
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <algorithm>
#include <cstring>
#include <utility>

namespace ws {
namespace {
struct Platform {
    Platform() { Check(MFStartup(MF_VERSION, MFSTARTUP_LITE)); }
    ~Platform() { MFShutdown(); }
};
struct Reader {
    Platform platform;
    ComPtr<IMFSourceReader> source;
    VideoInfo info;
    DWORD video{MAXDWORD}, audio{MAXDWORD};
    LONG stride{};

    explicit Reader(const wchar_t* path) {
        ComPtr<IMFAttributes> attributes;
        Check(MFCreateAttributes(&attributes, 1));
        Check(attributes->SetUINT32(MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, TRUE));
        Check(MFCreateSourceReaderFromURL(path, attributes.Get(), &source));
        Check(source->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE));
        for (DWORD i = 0;; ++i) {
            ComPtr<IMFMediaType> type;
            const auto hr = source->GetNativeMediaType(i, 0, &type);
            if (hr == MF_E_INVALIDSTREAMNUMBER) break;
            Check(hr);
            GUID kind{};
            Check(type->GetGUID(MF_MT_MAJOR_TYPE, &kind));
            if (kind == MFMediaType_Video && video == MAXDWORD) {
                video = i;
                Check(MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &info.width, &info.height));
                Check(MFGetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, &info.fps, &info.denominator));
            } else if (kind == MFMediaType_Audio && audio == MAXDWORD) audio = i;
        }
        PROPVARIANT duration{};
        Check(source->GetPresentationAttribute(static_cast<DWORD>(MF_SOURCE_READER_MEDIASOURCE), MF_PD_DURATION, &duration));
        if (duration.vt == VT_UI8 && duration.uhVal.QuadPart <= INT64_MAX)
            info.duration = static_cast<LONGLONG>(duration.uhVal.QuadPart);
        PropVariantClear(&duration);
        info.audio = audio != MAXDWORD;
        if (video == MAXDWORD || !info.duration || !info.width || !info.height || !info.denominator ||
            !info.fps || uint64_t(info.width) * info.height > 67108864) Check(E_INVALIDARG);
    }
    void EnableVideo() {
        ComPtr<IMFMediaType> rgb;
        Check(MFCreateMediaType(&rgb));
        Check(rgb->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
        Check(rgb->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32));
        Check(source->SetCurrentMediaType(video, nullptr, rgb.Get()));
        ReadRgbLayout();
        Check(source->SetStreamSelection(video, TRUE));
    }
    void ReadRgbLayout() {
        ComPtr<IMFMediaType> rgb;
        Check(source->GetCurrentMediaType(video, &rgb));
        GUID subtype{};
        UINT width{}, height{};
        Check(rgb->GetGUID(MF_MT_SUBTYPE, &subtype));
        Check(MFGetAttributeSize(rgb.Get(), MF_MT_FRAME_SIZE, &width, &height));
        if (subtype!=MFVideoFormat_RGB32 || width<info.width || height<info.height) Check(E_FAIL);
        UINT32 pitch{};
        if (SUCCEEDED(rgb->GetUINT32(MF_MT_DEFAULT_STRIDE, &pitch))) stride = static_cast<LONG>(pitch);
        else Check(MFGetStrideForBitmapInfoHeader(MFVideoFormat_RGB32.Data1, width, &stride));
    }
    void Seek(LONGLONG time) {
        PROPVARIANT position{};
        position.vt = VT_I8;
        position.hVal.QuadPart = time;
        Check(source->SetCurrentPosition(GUID_NULL, position));
    }
    template<class Copy> void ReadPixels(IMFSample* sample, Copy&& copy) {
        ComPtr<IMFMediaBuffer> buffer;
        Check(sample->ConvertToContiguousBuffer(&buffer));
        ComPtr<IMF2DBuffer> surface;
        BYTE* data{};
        LONG pitch = stride;
        if (SUCCEEDED(buffer.As(&surface))) {
            Check(surface->Lock2D(&data, &pitch));
            struct Lock { IMF2DBuffer* value; ~Lock() { value->Unlock2D(); } } lock{surface.Get()};
            if (std::abs(int64_t(pitch)) < int64_t(info.width) * 4) Check(E_FAIL);
            copy(data, pitch);
        } else {
            DWORD length{};
            Check(buffer->Lock(&data, nullptr, &length));
            struct Lock { IMFMediaBuffer* value; ~Lock() { value->Unlock(); } } lock{buffer.Get()};
            const auto row = std::abs(int64_t(pitch));
            if (row < int64_t(info.width) * 4 || row * info.height > length) Check(E_FAIL);
            if (pitch < 0) data += row * (info.height - 1);
            copy(data, pitch);
        }
    }
};

ComPtr<IMFMediaType> VideoType(const GUID& subtype, UINT w, UINT h, UINT fps) {
    ComPtr<IMFMediaType> type;
    Check(MFCreateMediaType(&type));
    Check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
    Check(type->SetGUID(MF_MT_SUBTYPE, subtype));
    Check(MFSetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, w, h));
    Check(MFSetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, fps, 1));
    Check(MFSetAttributeRatio(type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1));
    Check(type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
    return type;
}
struct Output {
    std::wstring path;
    explicit Output(const wchar_t* destination) {
        GUID id{};
        Check(CoCreateGuid(&id));
        wchar_t suffix[39]{};
        if (!StringFromGUID2(id, suffix, static_cast<int>(std::size(suffix)))) Check(E_FAIL);
        const std::wstring target(destination);
        path=target.substr(0,target.find_last_of(L"\\/")+1)+suffix+L".partial.mp4";
    }
    ~Output() { if (!path.empty()) DeleteFileW(path.c_str()); }
    void Commit(const wchar_t* destination) {
        if (!MoveFileExW(path.c_str(), destination, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        path.clear();
    }
};
ComPtr<IMFSample> SampleWithBytes(const BYTE* source, DWORD bytes) {
    ComPtr<IMFSample> sample;
    ComPtr<IMFMediaBuffer> buffer;
    Check(MFCreateSample(&sample));
    Check(MFCreateMemoryBuffer(bytes, &buffer));
    BYTE* data{};
    Check(buffer->Lock(&data, nullptr, nullptr));
    memcpy(data, source, bytes);
    Check(buffer->Unlock());
    Check(buffer->SetCurrentLength(bytes));
    Check(sample->AddBuffer(buffer.Get()));
    return sample;
}
}

VideoInfo InspectVideo(const wchar_t* path) { return Reader(path).info; }

static Image ReadVideoFrame(Reader& reader, LONGLONG time, UINT maxWidth, std::stop_token stop={}) {
    time = std::clamp(time, 0LL, reader.info.duration - 1);
    reader.Seek(time);
    ComPtr<IMFSample> current;
    LONG currentStride{};
    for (;;) {
        CheckMediaCancellation(stop);
        DWORD flags{};
        LONGLONG timestamp{};
        ComPtr<IMFSample> sample;
        Check(reader.source->ReadSample(reader.video, 0, nullptr, &flags, &timestamp, &sample));
        // The decoder can announce its RGB layout alongside the first usable sample.
        if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) reader.ReadRgbLayout();
        if (sample && (timestamp <= time || !current)) {
            current = std::move(sample);
            currentStride=reader.stride;
        }
        if ((current && timestamp >= time) || (flags & MF_SOURCE_READERF_ENDOFSTREAM)) break;
    }
    if (!current) Check(E_FAIL);
    reader.stride=currentStride;
    const auto width=std::min(maxWidth,reader.info.width);
    const auto height=std::max(1u,UINT(uint64_t(width)*reader.info.height/reader.info.width));
    Image frame{width,height,std::vector<BYTE>(size_t(width)*height*4)};
    reader.ReadPixels(current.Get(), [&](const BYTE* pixels, LONG stride) {
        for (UINT y = 0; y < frame.height; ++y) {
            auto row = frame.pixels.data() + size_t(y) * frame.width * 4;
            const auto source=pixels+ptrdiff_t(uint64_t(y)*reader.info.height/height)*stride;
            if (width==reader.info.width) memcpy(row,source,size_t(width)*4);
            for (UINT x=0; x<width; ++x) {
                if (width!=reader.info.width) memcpy(row+size_t(x)*4,source+(uint64_t(x)*reader.info.width/width)*4,3);
                row[x*4+3]=255;
            }
        }
    });
    return frame;
}
Image VideoFrame(const wchar_t* path, LONGLONG time) {
    Reader reader(path);
    reader.EnableVideo();
    return ReadVideoFrame(reader,time,reader.info.width);
}
std::vector<Image> VideoThumbnails(const wchar_t* path, std::span<const LONGLONG> times, std::stop_token stop) {
    Reader reader(path);
    reader.EnableVideo();
    std::vector<Image> frames;
    for (const auto time : times) frames.push_back(ReadVideoFrame(reader,time,160,stop));
    return frames;
}

void ConvertVideoToGif(const wchar_t* source,const wchar_t* destination,UINT frameCount,UINT fps,const NativeSettings& settings) {
    Reader reader(source);
    reader.EnableVideo();
    auto options=RecordingGifOptions(settings,reader.info.width,reader.info.height);
    const auto scale=std::exchange(options.scale,1.);
    Image frame{std::max(1u,UINT(reader.info.width*scale)),std::max(1u,UINT(reader.info.height*scale)),{}};
    frame.pixels.resize(size_t(frame.width)*frame.height*4);
    LONGLONG timestamp=-1;
    bool eof=false, decoded=false;
    SaveGifFrames(destination,frameCount,fps,[&](UINT index) -> const Image& {
        const auto at=LONGLONG(index)*MediaSecond/fps;
        while (!eof && (!decoded || timestamp<at)) {
            DWORD flags{};
            ComPtr<IMFSample> sample;
            Check(reader.source->ReadSample(reader.video,0,nullptr,&flags,&timestamp,&sample));
            if (flags&MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) reader.ReadRgbLayout();
            eof=(flags&MF_SOURCE_READERF_ENDOFSTREAM)!=0;
            if (!sample || (decoded && timestamp<at)) continue;
            reader.ReadPixels(sample.Get(),[&](const BYTE* raw,LONG pitch) {
                for (UINT y=0; y<frame.height; ++y) {
                    const auto src=raw+ptrdiff_t(y*reader.info.height/frame.height)*pitch;
                    auto out=frame.pixels.data()+size_t(y)*frame.width*4;
                    for (UINT x=0; x<frame.width; ++x) {
                        std::memcpy(out+size_t(x)*4,src+size_t(x*reader.info.width/frame.width)*4,3);
                        out[size_t(x)*4+3]=255;
                    }
                }
            });
            decoded=true;
        }
        if (!decoded) Check(E_FAIL);
        return frame;
    },options);
}

void SaveVideo(const wchar_t* path, const wchar_t* destination, LONGLONG first, LONGLONG last,
    UINT w, UINT h, UINT fps, bool keepAudio, VideoOutput options, std::stop_token stop) {
    CheckMediaCancellation(stop);
    Reader reader(path);
    if (first < 0 || last <= first || last > reader.info.duration || w < 16 || h < 16 ||
        w > 3840 || h > 2160 || (w & 1) || (h & 1) || !fps || fps > 60) Check(E_INVALIDARG);
    reader.EnableVideo();
    Output output(destination);
    ComPtr<IMFAttributes> attributes;
    Check(MFCreateAttributes(&attributes, 2));
    Check(attributes->SetUINT32(MF_SINK_WRITER_DISABLE_THROTTLING, TRUE));
    Check(attributes->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE));
    ComPtr<IMFSinkWriter> writer;
    Check(MFCreateSinkWriterFromURL(output.path.c_str(), nullptr, attributes.Get(), &writer));
    DWORD video{}, audio{};
    auto h264 = VideoType(MFVideoFormat_H264, w, h, fps);
    Check(h264->SetUINT32(MF_MT_AVG_BITRATE, VideoExportBitrate(w,h,fps,options.qualityDivisor)));
    Check(writer->AddStream(h264.Get(), &video));
    auto rgb = VideoType(MFVideoFormat_RGB32, w, h, fps);
    Check(rgb->SetUINT32(MF_MT_DEFAULT_STRIDE, w * 4));
    Check(writer->SetInputMediaType(video, rgb.Get(), nullptr));
    UINT32 sampleRate{}, channels{}, outputChannels{};
    std::vector<int16_t> convertedAudio;
    if (keepAudio && reader.info.audio) {
        ComPtr<IMFMediaType> pcm;
        Check(reader.source->GetNativeMediaType(reader.audio, 0, &pcm));
        Check(pcm->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &channels));
        Check(pcm->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &sampleRate));
        if (!channels || channels > 2 || (sampleRate != 44100 && sampleRate != 48000)) Check(E_INVALIDARG);
        Check(MFCreateMediaType(pcm.ReleaseAndGetAddressOf()));
        Check(pcm->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio));
        Check(pcm->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM));
        Check(pcm->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, channels));
        Check(pcm->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, sampleRate));
        Check(pcm->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16));
        Check(pcm->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, channels * 2));
        Check(pcm->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, sampleRate * channels * 2));
        Check(reader.source->SetCurrentMediaType(reader.audio, nullptr, pcm.Get()));
        Check(reader.source->SetStreamSelection(reader.audio, TRUE));
        ComPtr<IMFMediaType> aac;
        Check(MFCreateMediaType(&aac));
        Check(pcm->CopyAllItems(aac.Get()));
        Check(aac->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC));
        outputChannels=options.audioChannels ? options.audioChannels : channels;
        Check(aac->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS,outputChannels));
        Check(aac->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND,options.audioBytesPerSecond));
        Check(aac->DeleteItem(MF_MT_AUDIO_BLOCK_ALIGNMENT));
        Check(writer->AddStream(aac.Get(), &audio));
        Check(pcm->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS,outputChannels));
        Check(pcm->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT,outputChannels*2));
        Check(pcm->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND,sampleRate*outputChannels*2));
        Check(writer->SetInputMediaType(audio, pcm.Get(), nullptr));
    }
    Check(writer->BeginWriting());
    reader.Seek(first);
    std::vector<BYTE> scaled(size_t(w) * h * 4);
    uint64_t frames{};
    bool gotVideo{}, videoDone{}, audioDone = !sampleRate;
    const auto videoTime = [&] { return static_cast<LONGLONG>(frames * MediaSecond / fps); };
    auto drainVideo = [&](LONGLONG through) {
        while (gotVideo && first + videoTime() < std::min(last, through)) {
            CheckMediaCancellation(stop);
            const auto time = videoTime();
            ++frames;
            auto converted = SampleWithBytes(scaled.data(), static_cast<DWORD>(scaled.size()));
            Check(converted->SetSampleTime(time));
            Check(converted->SetSampleDuration(std::min(last - first, videoTime()) - time));
            Check(writer->WriteSample(video, converted.Get()));
        }
    };
    while (!videoDone || !audioDone) {
        CheckMediaCancellation(stop);
        DWORD stream{}, flags{};
        LONGLONG time{};
        ComPtr<IMFSample> sample;
        const auto next = videoDone ? reader.audio : audioDone ? reader.video : MF_SOURCE_READER_ANY_STREAM;
        Check(reader.source->ReadSample(next, 0, &stream, &flags, &time, &sample));
        if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) {
            if (stream!=reader.video) Check(E_FAIL);
            reader.ReadRgbLayout();
        }
        const auto done = (flags & MF_SOURCE_READERF_ENDOFSTREAM) || (sample && time >= last);
        if (stream == reader.video) {
            drainVideo(done ? last : time);
            if (done) videoDone = true;
            else if (sample) {
                reader.ReadPixels(sample.Get(), [&](const BYTE* pixels, LONG stride) {
                    for (UINT y = 0; y < h; ++y) {
                        const auto row = pixels + ptrdiff_t(y * reader.info.height / h) * stride;
                        auto target = scaled.data() + size_t(y) * w * 4;
                        for (UINT x = 0; x < w; ++x) memcpy(target + x * 4, row + (x * reader.info.width / w) * 4, 4);
                    }
                });
                gotVideo = true;
            }
        } else if (stream == reader.audio && sampleRate) {
            if (done) audioDone = true;
            else if (sample) {
                ComPtr<IMFMediaBuffer> buffer;
                Check(sample->ConvertToContiguousBuffer(&buffer));
                BYTE* data{};
                DWORD length{};
                Check(buffer->Lock(&data, nullptr, &length));
                struct Lock { IMFMediaBuffer* value; ~Lock() { value->Unlock(); } } lock{buffer.Get()};
                const DWORD block = channels * 2, count = length / block;
                const auto clip = [&](LONGLONG boundary) {
                    const auto delta = std::clamp(boundary - time, 0LL, (LONGLONG(count) + 1) * MediaSecond / sampleRate);
                    return std::min<LONGLONG>(count, (delta * sampleRate + MediaSecond - 1) / MediaSecond);
                };
                const auto begin = clip(first), end = clip(last);
                if (end > begin) {
                    const BYTE* audioData=data+begin*block;
                    if (channels!=outputChannels) {
                        const auto pcm=reinterpret_cast<const int16_t*>(audioData);
                        convertedAudio.resize(size_t(end-begin)*outputChannels);
                        for (size_t i=0; i<size_t(end-begin); ++i) {
                            if (outputChannels==1)
                                convertedAudio[i]=int16_t((int(pcm[2*i])+pcm[2*i+1])/2);
                            else convertedAudio[2*i]=convertedAudio[2*i+1]=pcm[i];
                        }
                        audioData=reinterpret_cast<const BYTE*>(convertedAudio.data());
                    }
                    auto trimmed=SampleWithBytes(audioData,DWORD((end-begin)*outputChannels*2));
                    const auto pts = std::max(0LL, time + begin * MediaSecond / sampleRate - first);
                    Check(trimmed->SetSampleTime(pts));
                    Check(trimmed->SetSampleDuration((end - begin) * MediaSecond / sampleRate));
                    Check(writer->WriteSample(audio, trimmed.Get()));
                }
            }
        } else if (flags & MF_SOURCE_READERF_ENDOFSTREAM) {
            drainVideo(last);
            break;
        }
    }
    if (!frames) Check(E_FAIL);
    Check(writer->Finalize());
    writer.Reset();
    CheckMediaCancellation(stop);
    output.Commit(destination);
}

void TestRecordedMp4(PCWSTR path) {
    Reader reader(path);
    const auto info=reader.info;
    if (info.width!=3840 || info.height!=2160 || info.fps!=60*info.denominator || !info.audio ||
        std::abs(info.duration-2*MediaSecond)>MediaSecond/20) Check(E_FAIL);
    ComPtr<IMFMediaType> type;
    GUID subtype{};
    Check(reader.source->GetNativeMediaType(reader.video,0,&type));
    Check(type->GetGUID(MF_MT_SUBTYPE,&subtype));
    if (subtype!=MFVideoFormat_H264) Check(E_FAIL);
    Check(reader.source->GetNativeMediaType(reader.audio,0,type.ReleaseAndGetAddressOf()));
    Check(type->GetGUID(MF_MT_SUBTYPE,&subtype));
    if (subtype!=MFAudioFormat_AAC) Check(E_FAIL);
    reader.EnableVideo();
    unsigned frames{};
    for (;;) {
        DWORD flags{};
        LONGLONG time{};
        ComPtr<IMFSample> sample;
        Check(reader.source->ReadSample(reader.video,0,nullptr,&flags,&time,&sample));
        if (flags&MF_SOURCE_READERF_ENDOFSTREAM) break;
        if (!sample) continue;
        if (frames>=120 || std::abs(time-LONGLONG(frames)*MediaSecond/60)>1) Check(E_FAIL);
        ++frames;
    }
    if (frames!=120) Check(E_FAIL);
}

void TestVideoTrim(PCWSTR source) {
    const auto before=InspectVideo(source);
    const auto path=std::wstring(source)+L".trim-only.mp4";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    SaveVideo(source,path.c_str(),MediaSecond/4,MediaSecond/2,before.width,before.height,
        before.fps/before.denominator,before.audio);
    const auto after=InspectVideo(path.c_str());
    if (after.width!=before.width || after.height!=before.height || after.audio!=before.audio ||
        after.fps*before.denominator!=before.fps*after.denominator ||
        std::abs(after.duration-MediaSecond/4)>MediaSecond/20) Check(E_FAIL);
    const auto decoded=VideoFrame(path.c_str(),0);
    const auto wanted=VideoFrame(source,MediaSecond/4);
    // The moving colored marker should survive trimming and re-encoding at the chosen timestamp.
    if (decoded.width!=wanted.width || decoded.height!=wanted.height) Check(E_FAIL);
    for (UINT y=200;y<decoded.height;y+=400) for (UINT x=100;x<decoded.width;x+=160) {
        const size_t offset=(size_t(y)*decoded.width+x)*4;
        for (size_t c=0;c<3;++c)
            if (abs(int(decoded.pixels[offset+c])-wanted.pixels[offset+c])>30) Check(E_FAIL);
    }
}

void TestVideoEdit(const wchar_t* source) {
    const auto original = InspectVideo(source);
    if (original.width != 3840 || original.height != 2160 || !original.audio) Check(E_FAIL);
    const auto preview = VideoFrame(source, MediaSecond / 4);
    if (preview.width != 3840 || preview.height != 2160 || preview.pixels[3] != 255) Check(E_FAIL);
    const auto path = std::wstring(source) + L".trim.mp4";
    struct Cleanup { const wchar_t* path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    SaveVideo(source, path.c_str(), MediaSecond / 4, 3 * MediaSecond / 4, 320, 180, 24, true);
    const auto edited = InspectVideo(path.c_str());
    if (edited.width != 320 || edited.height != 180 || edited.fps != 24 * edited.denominator ||
        !edited.audio || std::abs(edited.duration - MediaSecond / 2) > MediaSecond / 10) Check(E_FAIL);
}
}
