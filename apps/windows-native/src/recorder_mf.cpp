#include "native.hpp"
#include "rust_core.hpp"
#include "chrome.hpp"
#include "layered_ui.hpp"
#include "media_files.hpp"
#include "recorder_camera.hpp"
#include "settings.hpp"
#include <d3d11_4.h>
#include <dwmapi.h>
#include <windowsx.h>
#include <mferror.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mftransform.h>
#include <codecapi.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <commdlg.h>
#include <wincodec.h>
#include <wrl/implements.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <deque>

namespace ws {
namespace {
constexpr UINT Rate = 60, AudioRate = 48000;
constexpr UINT VideoSlots = 10;
constexpr LONGLONG Units = 10000000;
constexpr UINT Channels = 2, Block = Channels * sizeof(short);
constexpr auto HudClass = L"WinShotX.Native.Recorder";
constexpr const wchar_t* AspectNames[]{L"Freeform",L"1:1",L"5:4",L"4:3",L"7:5",L"3:2",L"16:10",
    L"16:9",L"1.85:1",L"2.35:1",L"4:5",L"3:4",L"2:3",L"9:16"};
constexpr double Ratios[]{0,1,1.25,4.0/3,1.4,1.5,1.6,16.0/9,1.85,2.35,0.8,0.75,2.0/3,9.0/16};

LONGLONG TimeAt(UINT64 index, UINT rate) { return static_cast<LONGLONG>(index * Units / rate); }
double CpuMilliseconds() {
    FILETIME created{}, exit{}, kernel{}, user{};
    GetProcessTimes(GetCurrentProcess(), &created, &exit, &kernel, &user);
    auto ticks = [](FILETIME t) { return (uint64_t(t.dwHighDateTime) << 32) | t.dwLowDateTime; };
    return (ticks(kernel) + ticks(user)) / 10000.0;
}
struct MediaFoundation {
    MediaFoundation() { Check(MFStartup(MF_VERSION, MFSTARTUP_LITE)); }
    ~MediaFoundation() { MFShutdown(); }
};

void VideoType(IMFMediaType* type, const GUID& format, UINT width, UINT height, UINT rate) {
    Check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
    Check(type->SetGUID(MF_MT_SUBTYPE, format));
    Check(MFSetAttributeSize(type, MF_MT_FRAME_SIZE, width, height));
    Check(MFSetAttributeRatio(type, MF_MT_FRAME_RATE, rate, 1));
    Check(MFSetAttributeRatio(type, MF_MT_PIXEL_ASPECT_RATIO, 1, 1));
    Check(type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
}
void AudioType(IMFMediaType* type, bool aac) {
    Check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio));
    Check(type->SetGUID(MF_MT_SUBTYPE, aac ? MFAudioFormat_AAC : MFAudioFormat_PCM));
    Check(type->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, Channels));
    Check(type->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, AudioRate));
    Check(type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16));
    Check(type->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, aac ? 16000u : AudioRate * Block));
    if (aac) Check(type->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0));
    else Check(type->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, Block));
}

bool HardwareEncoder(IMFSinkWriter* writer, DWORD stream, ID3D11Device* gpu) {
    ComPtr<IMFSinkWriterEx> extended;
    Check(writer->QueryInterface(IID_PPV_ARGS(&extended)));
    for (DWORD index = 0;; ++index) {
        GUID category{};
        ComPtr<IMFTransform> transform;
        if (FAILED(extended->GetTransformForStream(stream, index, &category, &transform))) break;
        if (category != MFT_CATEGORY_VIDEO_ENCODER) continue;
        ComPtr<IMFAttributes> attributes;
        if (SUCCEEDED(transform->GetAttributes(&attributes))) {
            UINT32 length{};
            if (SUCCEEDED(attributes->GetStringLength(MFT_ENUM_HARDWARE_URL_Attribute, &length)) && length) return true;
        }
        ComPtr<IPersist> persist;
        GUID clsid{};
        if (FAILED(transform.As(&persist)) || FAILED(persist->GetClassID(&clsid))) continue;
        ComPtr<IDXGIDevice> dxgi;
        ComPtr<IDXGIAdapter> adapter;
        DXGI_ADAPTER_DESC desc{};
        Check(gpu->QueryInterface(IID_PPV_ARGS(&dxgi)));
        Check(dxgi->GetAdapter(&adapter));
        Check(adapter->GetDesc(&desc));
        ComPtr<IMFAttributes> filter;
        Check(MFCreateAttributes(&filter, 1));
        Check(filter->SetBlob(MFT_ENUM_ADAPTER_LUID, reinterpret_cast<const UINT8*>(&desc.AdapterLuid), sizeof(LUID)));
        MFT_REGISTER_TYPE_INFO input{MFMediaType_Video, MFVideoFormat_NV12};
        MFT_REGISTER_TYPE_INFO output{MFMediaType_Video, MFVideoFormat_H264};
        IMFActivate** list{};
        UINT count{};
        Check(MFTEnum2(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE, &input, &output, filter.Get(), &list, &count));
        bool match{};
        for (UINT i = 0; i < count; ++i) {
            GUID candidate{};
            match |= SUCCEEDED(list[i]->GetGUID(MFT_TRANSFORM_CLSID_Attribute, &candidate)) && clsid == candidate;
            list[i]->Release();
        }
        CoTaskMemFree(list);
        if (match) return true;
    }
    return false;
}

struct VideoSlotsAvailable final : Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>, IMFVideoSampleAllocatorNotify> {
    SRWLOCK lock = SRWLOCK_INIT;
    CONDITION_VARIABLE changed = CONDITION_VARIABLE_INIT;
    UINT available = VideoSlots;

    HRESULT Acquire() {
        AcquireSRWLockExclusive(&lock);
        // The allocator returns a credit only after the sink releases its sample.
        // Keep the producer asleep while every surface is in use.
        const auto deadline = GetTickCount64() + 2000;
        while (!available) {
            const auto now = GetTickCount64();
            if (now >= deadline ||
                !SleepConditionVariableSRW(&changed, &lock, static_cast<DWORD>(deadline - now), 0)) {
                const auto error = now >= deadline ? ERROR_TIMEOUT : GetLastError();
                if (available) break;
                ReleaseSRWLockExclusive(&lock);
                return HRESULT_FROM_WIN32(error);
            }
        }
        --available;
        ReleaseSRWLockExclusive(&lock);
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE NotifyRelease() override {
        AcquireSRWLockExclusive(&lock);
        const bool wake = available++ == 0;
        ReleaseSRWLockExclusive(&lock);
        if (wake) WakeConditionVariable(&changed);
        return S_OK;
    }
};
struct WriterCompletion final : Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>, IMFSinkWriterCallback> {
    Handle done{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
    std::atomic<HRESULT> status{E_PENDING};
    HRESULT STDMETHODCALLTYPE OnFinalize(HRESULT result) override {
        status.store(result);
        return SetEvent(done.value) ? S_OK : HRESULT_FROM_WIN32(GetLastError());
    }
    HRESULT STDMETHODCALLTYPE OnMarker(DWORD, LPVOID) override { return S_OK; }
};

struct Encoder {
    MediaFoundation mf;
    ComPtr<ID3D11Device> gpu;
    ComPtr<ID3D11VideoDevice> video;
    ComPtr<ID3D11VideoContext> context;
    ComPtr<ID3D11VideoProcessorEnumerator> enumerator;
    ComPtr<ID3D11VideoProcessor> processor;
    ComPtr<IMFDXGIDeviceManager> manager;
    ComPtr<VideoSlotsAvailable> videoSlots;
    ComPtr<IMFVideoSampleAllocatorEx> allocator;
    ComPtr<WriterCompletion> completion;
    struct OutputView {
        ID3D11Texture2D* texture{};
        UINT slice{};
        ComPtr<ID3D11VideoProcessorOutputView> view;
    };
    std::vector<OutputView> outputViews;
    ComPtr<IMFSinkWriter> writer;
    DWORD stream{}, audioStream{MAXDWORD};
    UINT width{}, height{}, rate{};
    UINT64 audioFrames{};
    bool hardware{};
    EncodeResult* profile{};

    Encoder(ID3D11Device* device, const wchar_t* path, UINT w, UINT h, bool audio, UINT fps=Rate,
        unsigned quality=0,UINT* selectedBitrate=nullptr,SIZE source={})
        : gpu(device), width(w), height(h), rate(fps) {
        ComPtr<ID3D11DeviceContext> immediate;
        gpu->GetImmediateContext(&immediate);
        Check(gpu.As(&video));
        Check(immediate.As(&context));
        ComPtr<ID3D11Multithread> threads;
        Check(immediate.As(&threads));
        threads->SetMultithreadProtected(TRUE);
        const UINT sw=source.cx ? UINT(source.cx) : w, sh=source.cy ? UINT(source.cy) : h;
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC desc{D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
            {rate, 1}, sw, sh, {rate, 1}, w, h, D3D11_VIDEO_USAGE_OPTIMAL_SPEED};
        Check(video->CreateVideoProcessorEnumerator(&desc, &enumerator));
        Check(video->CreateVideoProcessor(enumerator.Get(), 0, &processor));
        context->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);
        if (sw!=w || sh!=h) {
            const RECT src{0,0,LONG(sw),LONG(sh)}, dst{0,0,LONG(w),LONG(h)};
            context->VideoProcessorSetStreamSourceRect(processor.Get(),0,TRUE,&src);
            context->VideoProcessorSetStreamDestRect(processor.Get(),0,TRUE,&dst);
        }

        UINT token{};
        Check(MFCreateDXGIDeviceManager(&token, &manager));
        Check(manager->ResetDevice(gpu.Get(), token));
        ComPtr<IMFAttributes> attributes;
        Check(MFCreateAttributes(&attributes, 5));
        Check(attributes->SetUnknown(MF_SINK_WRITER_D3D_MANAGER, manager.Get()));
        Check(attributes->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE));
        Check(attributes->SetUINT32(MF_SINK_WRITER_DISABLE_THROTTLING, TRUE));
        Check(attributes->SetUINT32(MF_LOW_LATENCY, TRUE));
        completion = Microsoft::WRL::Make<WriterCompletion>();
        if (!completion || !completion->done) Check(E_OUTOFMEMORY);
        Check(attributes->SetUnknown(MF_SINK_WRITER_ASYNC_CALLBACK, completion.Get()));
        Check(MFCreateSinkWriterFromURL(path, nullptr, attributes.Get(), &writer));
        ComPtr<IMFMediaType> output, input;
        Check(MFCreateMediaType(&output));
        Check(MFCreateMediaType(&input));
        VideoType(output.Get(), MFVideoFormat_H264, w, h,rate);
        constexpr UINT bitrateMultipliers[]{3,2,5};
        Check(output->SetUINT32(MF_MT_AVG_BITRATE,w*h*bitrateMultipliers[quality]));
        if (selectedBitrate) Check(output->GetUINT32(MF_MT_AVG_BITRATE,selectedBitrate));
        VideoType(input.Get(), MFVideoFormat_NV12, w, h,rate);
        Check(MFCreateVideoSampleAllocatorEx(IID_PPV_ARGS(&allocator)));
        Check(allocator->SetDirectXManager(manager.Get()));
        ComPtr<IMFAttributes> pool;
        Check(MFCreateAttributes(&pool, 2));
        Check(pool->SetUINT32(MF_SA_D3D11_USAGE, D3D11_USAGE_DEFAULT));
        Check(pool->SetUINT32(MF_SA_D3D11_BINDFLAGS, D3D11_BIND_RENDER_TARGET));
        Check(allocator->InitializeSampleAllocatorEx(VideoSlots, VideoSlots, pool.Get(), input.Get()));
        outputViews.reserve(VideoSlots);
        videoSlots = Microsoft::WRL::Make<VideoSlotsAvailable>();
        if (!videoSlots) Check(E_OUTOFMEMORY);
        ComPtr<IMFVideoSampleAllocatorCallback> release;
        Check(allocator.As(&release));
        Check(release->SetCallback(videoSlots.Get()));
        Check(writer->AddStream(output.Get(), &stream));
        ComPtr<IMFAttributes> encoding;
        if (uint64_t(w)*h >= 3840ull*2160) {
            Check(MFCreateAttributes(&encoding, 1));
            // Favor real-time encoding at 4K while keeping the same bitrate and frame size.
            Check(encoding->SetUINT32(CODECAPI_AVEncCommonQualityVsSpeed, 33));
        }
        if (!encoding || FAILED(writer->SetInputMediaType(stream, input.Get(), encoding.Get())))
            Check(writer->SetInputMediaType(stream, input.Get(), nullptr));
        if (audio) {
            Check(MFCreateMediaType(output.ReleaseAndGetAddressOf()));
            Check(MFCreateMediaType(input.ReleaseAndGetAddressOf()));
            AudioType(output.Get(), true);
            AudioType(input.Get(), false);
            Check(writer->AddStream(output.Get(), &audioStream));
            Check(writer->SetInputMediaType(audioStream, input.Get(), nullptr));
        }
        Check(writer->BeginWriting());
        hardware = HardwareEncoder(writer.Get(), stream, gpu.Get());
        if (!hardware) Check(MF_E_TOPO_CODEC_NOT_FOUND);
    }
    void Finish() {
        Check(writer->Finalize());
        if (WaitForSingleObject(completion->done.value, 30000) != WAIT_OBJECT_0)
            Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
        Check(completion->status.load());
        writer.Reset();
    }
    ComPtr<ID3D11VideoProcessorInputView> InputView(ID3D11Texture2D* bgra) {
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC input{};
        input.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        ComPtr<ID3D11VideoProcessorInputView> view;
        Check(video->CreateVideoProcessorInputView(bgra, enumerator.Get(), &input, &view));
        return view;
    }
    void Frame(ID3D11VideoProcessorInputView* input, UINT64 index) {
        ComPtr<IMFSample> sample;
        const auto wait = Now();
        Check(videoSlots->Acquire());
        Check(allocator->AllocateSample(&sample));
        if (profile) profile->sampleAllocateMs += Milliseconds(wait);
        ComPtr<IMFMediaBuffer> buffer;
        Check(sample->GetBufferByIndex(0, &buffer));
        ComPtr<IMFDXGIBuffer> surface;
        Check(buffer.As(&surface));
        ComPtr<ID3D11Texture2D> nv12;
        Check(surface->GetResource(IID_PPV_ARGS(&nv12)));
        UINT slice{};
        Check(surface->GetSubresourceIndex(&slice));
        auto outputView = std::find_if(outputViews.begin(), outputViews.end(), [&](const OutputView& view) {
            return view.texture == nv12.Get() && view.slice == slice;
        });
        if (outputView == outputViews.end()) {
            D3D11_TEXTURE2D_DESC desc{};
            nv12->GetDesc(&desc);
            D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC output{};
            if (desc.ArraySize == 1) output.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
            else {
                output.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2DARRAY;
                output.Texture2DArray.FirstArraySlice = slice;
                output.Texture2DArray.ArraySize = 1;
            }
            OutputView cached{nv12.Get(), slice, {}};
            Check(video->CreateVideoProcessorOutputView(nv12.Get(), enumerator.Get(), &output, &cached.view));
            outputViews.push_back(std::move(cached));
            outputView = std::prev(outputViews.end());
        }
        D3D11_VIDEO_PROCESSOR_STREAM source{};
        source.Enable = TRUE;
        source.pInputSurface = input;
        const auto blit = profile ? Now() : Clock{};
        Check(context->VideoProcessorBlt(processor.Get(), outputView->view.Get(), static_cast<UINT>(index), 1, &source));
        if (profile) profile->gpuConversionSubmitMs += Milliseconds(blit);
        Check(buffer->SetCurrentLength(width * height * 3 / 2));
        Check(sample->SetSampleTime(TimeAt(index, rate)));
        Check(sample->SetSampleDuration(TimeAt(index + 1, rate) - TimeAt(index, rate)));
        const auto write = profile ? Now() : Clock{};
        Check(writer->WriteSample(stream, sample.Get()));
        if (profile) profile->videoWriterMs += Milliseconds(write);
    }
    void Audio(const BYTE* data, UINT frames) {
        if (audioStream == MAXDWORD || !frames) return;
        ComPtr<IMFMediaBuffer> buffer;
        Check(MFCreateMemoryBuffer(frames * Block, &buffer));
        BYTE* destination{};
        Check(buffer->Lock(&destination, nullptr, nullptr));
        if (data) memcpy(destination, data, frames * Block);
        else memset(destination, 0, frames * Block);
        Check(buffer->Unlock());
        Check(buffer->SetCurrentLength(frames * Block));
        ComPtr<IMFSample> sample;
        Check(MFCreateSample(&sample));
        Check(sample->AddBuffer(buffer.Get()));
        Check(sample->SetSampleTime(TimeAt(audioFrames, AudioRate)));
        Check(sample->SetSampleDuration(TimeAt(audioFrames + frames, AudioRate) - TimeAt(audioFrames, AudioRate)));
        Check(writer->WriteSample(audioStream, sample.Get()));
        audioFrames += frames;
    }
};

struct RecordingFile {
    std::wstring temporary;
    explicit RecordingFile(const wchar_t* destination, bool gif=false) {
        GUID guid{};
        Check(CoCreateGuid(&guid));
        wchar_t value[39]{};
        if (!StringFromGUID2(guid, value, static_cast<int>(std::size(value)))) Check(E_FAIL);
        temporary = std::wstring(destination) + L"." + value + (gif ? L".partial.gif" : L".partial.mp4");
        Handle file(CreateFileW(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL, nullptr));
        if (!file) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    ~RecordingFile() { if (!temporary.empty()) DeleteFileW(temporary.c_str()); }
    std::wstring Commit(std::wstring destination) {
        // Another writer may have completed a take while the Save dialog was open.
        const auto dot=destination.find_last_of(L'.');
        const auto extension=dot==destination.npos ? L"" : destination.substr(dot);
        const auto stem=destination.substr(0,dot);
        for (unsigned n=2; n<=10001; ++n) {
            if (MoveFileExW(temporary.c_str(),destination.c_str(),MOVEFILE_WRITE_THROUGH)) {
                temporary.clear();
                return destination;
            }
            const auto error=GetLastError();
            if (error!=ERROR_FILE_EXISTS && error!=ERROR_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(error));
            destination=stem+L" ("+std::to_wstring(n)+L")"+extension;
        }
        Check(HRESULT_FROM_WIN32(ERROR_FILE_EXISTS));
        return {};
    }
};

struct AudioInput {
    ComPtr<IAudioClient> client;
    ComPtr<IAudioCaptureClient> capture;
    std::deque<short> queue;
    explicit AudioInput(EDataFlow flow) {
        ComPtr<IMMDeviceEnumerator> devices;
        ComPtr<IMMDevice> endpoint;
        Check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&devices)));
        Check(devices->GetDefaultAudioEndpoint(flow, eConsole, &endpoint));
        Check(endpoint->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER, nullptr,
            reinterpret_cast<void**>(client.GetAddressOf())));
        const WAVEFORMATEX wave{WAVE_FORMAT_PCM, Channels, AudioRate, AudioRate * Block, Block, 16, 0};
        const DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY |
            (flow == eRender ? AUDCLNT_STREAMFLAGS_LOOPBACK : 0);
        Check(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 1000000, 0, &wave, nullptr));
        Check(client->GetService(IID_PPV_ARGS(&capture)));
    }
    void Pull() {
        UINT available{};
        Check(capture->GetNextPacketSize(&available));
        while (available) {
            BYTE* data{};
            DWORD flags{};
            UINT frames{};
            Check(capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr));
            try {
                if (flags & AUDCLNT_BUFFERFLAGS_SILENT) queue.insert(queue.end(), size_t(frames)*Channels, 0);
                else {
                    const auto samples = reinterpret_cast<const short*>(data);
                    queue.insert(queue.end(), samples, samples+size_t(frames)*Channels);
                }
            } catch (...) { capture->ReleaseBuffer(frames); throw; }
            Check(capture->ReleaseBuffer(frames));
            Check(capture->GetNextPacketSize(&available));
        }
        const size_t limit = AudioRate * Channels / 4;
        if (queue.size() > limit) queue.erase(queue.begin(), queue.end()-limit);
    }
    short Next() {
        if (queue.empty()) return 0;
        const auto sample = queue.front();
        queue.pop_front();
        return sample;
    }
};
short MixSample(short a, short b) { return short(std::clamp(int(a)+b, SHRT_MIN, SHRT_MAX)); }
struct Loopback {
    std::unique_ptr<AudioInput> mic, system;
    Loopback(bool microphone, bool loopback) {
        if (microphone) mic = std::make_unique<AudioInput>(eCapture);
        if (loopback) system = std::make_unique<AudioInput>(eRender);
    }
    void Start() {
        if (mic) Check(mic->client->Start());
        if (system) Check(system->client->Start());
    }
    void Stop() {
        for (auto input : {mic.get(), system.get()}) if (input) {
            Check(input->client->Stop());
            Check(input->client->Reset());
            input->queue.clear();
        }
    }
    void Drain(Encoder& encoder, UINT64 dueFrames, bool finish = false) {
        for (auto input : {mic.get(), system.get()}) if (input) input->Pull();
        const UINT hold = finish ? 0 : AudioRate/30;
        while (encoder.audioFrames + hold < dueFrames) {
            std::array<short, 2048> samples{};
            const auto frames = static_cast<UINT>(std::min<UINT64>(samples.size()/Channels,
                dueFrames-hold-encoder.audioFrames));
            for (size_t i = 0; i < size_t(frames)*Channels; ++i)
                samples[i] = MixSample(mic ? mic->Next() : 0, system ? system->Next() : 0);
            encoder.Audio(reinterpret_cast<BYTE*>(samples.data()),frames);
        }
    }
};
RECT Fit(RECT area, RECT bounds, unsigned ratio) {
    if (ratio > 0 && ratio < std::size(Ratios)) {
#ifdef WINSHOT_USE_RUST_CORE
        const winshot_rect rect{area.left, area.top, Width(area), Height(area)};
        const winshot_rect limit{bounds.left, bounds.top, Width(bounds), Height(bounds)};
        winshot_rect fitted{};
        if (winshot_geometry_recording_aspect(rect, limit, ratio, &fitted) != WINSHOT_OK) Check(E_INVALIDARG);
        area = {fitted.x, fitted.y, fitted.x + fitted.width, fitted.y + fitted.height};
#else
        const auto shape = Ratios[ratio];
        int w = Width(area), h = int(std::nearbyint(w / shape));
        if (h > Height(bounds) || h < 2) {
            h = std::clamp(Height(area), 2, Height(bounds));
            w = int(std::nearbyint(h * shape));
        }
        if (w > Width(bounds)) { w = Width(bounds); h = int(std::nearbyint(w / shape)); }
        w = std::clamp(w, 2, Width(bounds));
        h = std::clamp(h, 2, Height(bounds));
        const auto x = std::clamp(area.left + Width(area)/2 - w/2, bounds.left, bounds.right - w);
        const auto y = std::clamp(area.top + Height(area)/2 - h/2, bounds.top, bounds.bottom - h);
        area = {x, y, x + w, y + h};
#endif
    }
    area.right = area.left + (Width(area) & ~1);
    area.bottom = area.top + (Height(area) & ~1);
    return area;
}

constexpr int HudWidth=456, HudHeight=177, LiveWidth=238, LiveHeight=40;
constexpr RECT GifRow{8,76,448,106}, VideoRow{8,110,448,140}, AspectRow{116,0,208,56};
constexpr ui::RoundedPanel SetupPanels[]{{{0,0,HudWidth,56},12},{{0,66,HudWidth,150},12},{{182,156,274,177},11}};
constexpr ui::RoundedPanel LivePanel{{0,0,LiveWidth,LiveHeight},20};
constexpr PCWSTR HudOptions[]{L"Microphone",L"System audio",L"Webcam",L"Mouse clicks",L"Shortcut keys"};
struct Hud {
    HWND window{};
    unsigned ratio{}, seconds{}, countdown{};
    RECT area{}, desktop{};
    int focus=-1;
    bool gif{}, discard{}, showTimer{true};
    std::array<bool, std::size(HudOptions)> options{};
    bool begin{}, paused{}, closed{}, recording{}, restart{};
    ComPtr<ID3D11Device> device;
    ui::LayeredWindow layer;
    ui::RoundedFrame frame;
    UINT dpi{96};
    Graphics graphics;
    int Scale(int value) const { return MulDiv(value,dpi,96); }
    SIZE Size() const { return {Scale(recording ? LiveWidth : HudWidth),Scale(recording ? LiveHeight : HudHeight)}; }
    int Margin() const { return ui::ShadowMargin(dpi); }
    std::span<ui::RoundedPanel> Panels(std::array<ui::RoundedPanel,3>& scaled) const {
        const auto panels=recording ? std::span(&LivePanel,1) : std::span<const ui::RoundedPanel>(SetupPanels);
        for (size_t i=0; i<panels.size(); ++i) {
            const auto& box=panels[i].box;
            scaled[i]={{Scale(box.left),Scale(box.top),Scale(box.right),Scale(box.bottom)},
                panels[i].radius*float(dpi)/96};
        }
        return {scaled.data(),panels.size()};
    }
    ~Hud() { if (window) DestroyWindow(window); }
};
RECT HudOption(size_t i) {
    const LONG x=209+LONG(i)*48;
    return {x+4,8,x+44,48};
}
D2D1_RECT_F HudBox(RECT r) { return {float(r.left),float(r.top),float(r.right),float(r.bottom)}; }
Image HudPixels(Graphics& g,ID3D11Device* device,const Hud& hud) {
    const auto label=ui::Format(g,13), centered=ui::Format(g,13,true), bold=ui::Format(g,16,true,true);
    const auto end=ui::Format(g,13);
    Check(end->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_TRAILING));
    const int width=hud.recording ? LiveWidth : HudWidth, height=hud.recording ? LiveHeight : HudHeight;
    const auto size=hud.Size();
    return RenderPixels(g,device,size.cx,size.cy,[&] {
        g.draw->SetTransform(D2D1::Matrix3x2F::Scale(float(size.cx)/width,float(size.cy)/height));
        g.draw->Clear(ui::Canvas);
        if (hud.countdown) {
            ui::Text(g,L"Starting in "+std::to_wstring(hud.countdown)+L"  ·  Esc to cancel",
                {0,0,LiveWidth,LiveHeight},centered.Get());
        } else if (hud.recording) {
            const auto dot=D2D1::ColorF(hud.paused ? 0xFF9F0A : 0xFF453A);
            g.Round({11,16,19,24},4,dot);
            if (hud.showTimer) {
                wchar_t timer[16]{};
                swprintf_s(timer,L"%02u:%02u",hud.seconds/60,hud.seconds%60);
                const auto time=ui::Format(g,14,true,false,L"Consolas");
                ui::Text(g,timer,{25,0,81,40},time.Get());
            }
            const ui::Icon icons[]{hud.paused?ui::Icon::Play:ui::Icon::Pause,ui::Icon::Refresh,ui::Icon::Stop,ui::Icon::Trash};
            for (int i=0; i<4; ++i) {
                const float x=81+38*float(i);
                const D2D1_RECT_F box{x+2,4,x+36,36};
                if (hud.focus==i) g.Round(box,8,ui::Field);
                ui::Glyph(g,icons[i],box,17,i>=2?dot:ui::Ink);
            }
        } else {
            const auto selected=hud.ratio ? Fit(hud.area,hud.desktop,hud.ratio) : hud.area;
            const auto dims=std::to_wstring(Width(selected))+L" \u00d7 "+std::to_wstring(Height(selected));
            ui::Text(g,dims,{0,0,116,56},bold.Get());
            g.Fill({116,9,117,47},ui::Hairline);
            ui::Text(g,AspectNames[hud.ratio],HudBox(AspectRow),centered.Get());
            const ui::Icon icons[]{ui::Icon::Mic,ui::Icon::Speaker,ui::Icon::Video,ui::Icon::Cursor,ui::Icon::Keyboard};
            for (size_t i=0; i<hud.options.size(); ++i) {
                const auto cell=HudOption(i);
                g.Fill({float(cell.left-4),9,float(cell.left-3),47},ui::Hairline);
                if (hud.options[i]) g.Round(HudBox(cell),7,ui::Accent);
                ui::Glyph(g,icons[i],HudBox(cell),21);
            }
            g.Round(HudBox(GifRow),6,ui::Field);
            g.Round(HudBox(VideoRow),6,ui::Accent);
            ui::Text(g,L"Record GIF",{19,76,330,106},label.Get());
            ui::Text(g,L"Alt+\u21b5",{360,76,436,106},end.Get(),ui::Muted);
            ui::Text(g,L"Record video",{19,110,330,140},label.Get());
            ui::Text(g,L"\u21b5",{360,110,436,140},end.Get());
            // The shared frame adds the rounded mask after all the panel content is drawn.
            g.Fill({181,155,275,178},ui::Chrome);
            ui::Text(g,L"Esc to cancel",{182,156,274,177},centered.Get(),ui::Muted);
        }
        g.draw->SetTransform(D2D1::Matrix3x2F::Identity());
    });
}
ui::RoundedFrame HudFrame(const Hud& hud, const Image& content) {
    std::array<ui::RoundedPanel,3> panels{};
    return ui::RoundFrame(content,hud.Panels(panels),hud.Margin());
}
void RefreshHud(Hud& hud, const POINT* position=nullptr) {
    const auto area=hud.ratio && !hud.recording ? Fit(hud.area,hud.desktop,hud.ratio) : hud.area;
    const auto state=hud.countdown ? L"Starting in "+std::to_wstring(hud.countdown) :
        !hud.recording ? std::wstring(L"Ready") : std::wstring(hud.paused ? L"Paused" : L"Recording")+
        (hud.showTimer ? L" "+std::to_wstring(hud.seconds)+L"s" : L"");
    SetWindowTextW(hud.window,(state+L" · "+(hud.gif ? L"GIF" : L"MP4")+L" · "+
        std::to_wstring(Width(area))+L" × "+std::to_wstring(Height(area))).c_str());
    hud.frame=HudFrame(hud,HudPixels(hud.graphics,hud.device.Get(),hud));
    hud.layer.Present(hud.window,hud.frame,position);
}
void PositionHud(Hud& hud) {
    MONITORINFO info{sizeof(info)};
    GetMonitorInfoW(MonitorFromRect(&hud.area,MONITOR_DEFAULTTONEAREST),&info);
    const auto [w,h]=hud.Size();
    const auto x=std::clamp((hud.area.left+hud.area.right-w)/2,info.rcWork.left,
        std::max(info.rcWork.left,info.rcWork.right-w));
    const auto gap=hud.Scale(12);
    const auto preferred=hud.area.bottom+gap+h<=info.rcWork.bottom ? hud.area.bottom+gap : hud.area.top-h-gap;
    const auto y=std::clamp(preferred,info.rcWork.top,std::max(info.rcWork.top,info.rcWork.bottom-h));
    const POINT origin{x-hud.Margin(),y-hud.Margin()};
    RefreshHud(hud,&origin);
}
void ActivateHud(Hud& hud,int action) {
    if (action==0) hud.paused=!hud.paused;
    else if (action==1) hud.restart=true;
    else if (action==2) hud.closed=true;
    else if (action==3 && MessageBoxW(hud.window,L"Discard this recording?",L"WinShot X",
        MB_YESNO|MB_DEFBUTTON2|MB_ICONWARNING)==IDYES) hud.discard=hud.closed=true;
}
POINT HudClient(const Hud& hud, LPARAM lp) {
    const auto size=hud.Size();
    const int w=hud.recording ? LiveWidth : HudWidth, h=hud.recording ? LiveHeight : HudHeight;
    return {((GET_X_LPARAM(lp)-hud.Margin())*2+1)*w/(2*size.cx),
        ((GET_Y_LPARAM(lp)-hud.Margin())*2+1)*h/(2*size.cy)};
}
LRESULT CALLBACK HudProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_NCCREATE) {
        const auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto hud = reinterpret_cast<Hud*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!hud) return DefWindowProcW(window, message, wp, lp);
    try {
        switch (message) {
        case WM_NCHITTEST: {
            POINT p{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
            ScreenToClient(window,&p);
            p.x-=hud->Margin();
            p.y-=hud->Margin();
            std::array<ui::RoundedPanel,3> panels{};
            return ui::PanelHit(p,hud->Panels(panels)) ? HTCLIENT : HTTRANSPARENT;
        }
        case WM_WINDOWPOSCHANGED:
            hud->layer.Follow(window);
            break;
        case WM_DPICHANGED:
            if (hud->window && hud->dpi!=HIWORD(wp)) {
                hud->dpi=HIWORD(wp);
                const auto& suggested=*reinterpret_cast<const RECT*>(lp);
                const POINT origin{suggested.left,suggested.top};
                RefreshHud(*hud,&origin);
            }
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            BeginPaint(window, &paint);
            EndPaint(window, &paint);
            if (hud->frame.face.width) hud->layer.Present(window,hud->frame);
            return 0;
        }
        case WM_LBUTTONUP: {
            if (hud->countdown) return 0;
            const POINT p=HudClient(*hud,lp);
            if (hud->recording) {
                if (p.x>=81 && p.x<233 && p.y>=0 && p.y<40) ActivateHud(*hud,(p.x-81)/38);
            } else if (PtInRect(&GifRow,p) || PtInRect(&VideoRow,p)) {
                hud->gif=PtInRect(&GifRow,p)!=FALSE;
                hud->begin=true;
            } else if (PtInRect(&AspectRow,p)) {
                auto menu = CreatePopupMenu();
                for (UINT i = 0; i < std::size(AspectNames); ++i)
                    AppendMenuW(menu, MF_STRING | (i == hud->ratio ? MF_CHECKED : 0), i+1, AspectNames[i]);
                POINT anchor{hud->Margin()+hud->Scale(AspectRow.left),hud->Margin()+hud->Scale(AspectRow.bottom)};
                ClientToScreen(window,&anchor);
                const auto choice = TrackPopupMenu(menu,TPM_RETURNCMD,anchor.x,anchor.y,0,window,nullptr);
                DestroyMenu(menu);
                if (choice) hud->ratio = choice-1;
            } else if (!hud->recording) {
                for (size_t i = 0; i < hud->options.size(); ++i) {
                    const auto box = HudOption(i);
                    if (PtInRect(&box,p)) hud->options[i] = !hud->options[i];
                }
            }
            RefreshHud(*hud);
            return 0;
        }
        case WM_LBUTTONDOWN:
            if (hud->recording && HudClient(*hud,lp).x<81) {
                POINT p{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
                ClientToScreen(window,&p);
                ReleaseCapture();
                SendMessageW(window,WM_NCLBUTTONDOWN,HTCAPTION,MAKELPARAM(p.x,p.y));
            }
            return 0;
        case WM_SYSKEYDOWN:
            if (wp==VK_RETURN && !hud->recording) { hud->gif=true; hud->begin=true; return 0; }
            break;
        case WM_KEYDOWN:
            if (hud->countdown && wp!=VK_ESCAPE) return 0;
            if (wp==VK_ESCAPE) {
                if (hud->recording && GetKeyState(VK_SHIFT)<0) ActivateHud(*hud,3);
                else hud->closed=true;
            } else if (wp==VK_RETURN && !hud->recording) hud->begin=true;
            else if (hud->recording) {
                if (wp==VK_TAB || wp==VK_LEFT || wp==VK_RIGHT) {
                    const bool reverse=wp==VK_LEFT || (wp==VK_TAB && GetKeyState(VK_SHIFT)<0);
                    hud->focus=hud->focus<0 ? (reverse ? 3 : 0) : (hud->focus+(reverse?3:1))%4;
                } else if (wp==VK_SPACE || wp==VK_RETURN) ActivateHud(*hud,std::max(0,hud->focus));
                RefreshHud(*hud);
            }
            return 0;
        case WM_APPCOMMAND:
            if (hud->recording && !hud->countdown && GET_APPCOMMAND_LPARAM(lp)==APPCOMMAND_MEDIA_PLAY_PAUSE) {
                ActivateHud(*hud,0);
                RefreshHud(*hud);
                return TRUE;
            }
            break;
        case WM_CLOSE: hud->closed = true; return 0;
        }
    } catch (...) { hud->closed = true; }
    return DefWindowProcW(window, message, wp, lp);
}

HINSTANCE HudWindowClass() {
    const auto instance = GetModuleHandleW(nullptr);
    WNDCLASSW window{0, HudProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW), nullptr, nullptr, HudClass};
    if (!RegisterClassW(&window) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    return instance;
}
void OpenHud(Hud& hud, HWND owner) {
    const auto instance=HudWindowClass();
    Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr, 0, D3D11_SDK_VERSION, &hud.device, nullptr, nullptr));
    hud.graphics.Open(hud.device.Get());
    hud.graphics.Text();
    hud.window=CreateWindowExW(WS_EX_LAYERED|WS_EX_TOOLWINDOW|WS_EX_TOPMOST,HudClass,L"WinShot X Recorder",WS_POPUP,
        hud.area.left,hud.area.top,HudWidth,HudHeight,owner,nullptr,instance,&hud);
    if (!hud.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(hud.window);
    hud.dpi=GetDpiForWindow(hud.window);
    PositionHud(hud);
    ShowWindow(hud.window, SW_SHOW);
    SetForegroundWindow(hud.window);
}
void Pump(Hud& hud, bool blocking) {
    MSG msg{};
    while (blocking ? GetMessageW(&msg, nullptr, 0, 0) > 0 : PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
        if (msg.message == WM_QUIT) {
            hud.closed = true;
            PostQuitMessage(static_cast<int>(msg.wParam));
            return;
        }
        if (msg.message==WM_HOTKEY && !msg.hwnd)
            SendMessageW(GetWindow(hud.window,GW_OWNER),WM_HOTKEY,msg.wParam,msg.lParam);
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
        if (blocking) return;
    }
    if (blocking) {
        hud.closed = true;
        if (msg.message == WM_QUIT) PostQuitMessage(static_cast<int>(msg.wParam));
    }
}

struct InputOverlay {
    static inline InputOverlay* active{};
    HHOOK mouse{}, keyboard{};
    POINT click{};
    Clock clicked{}, typed{}, typing{};
    wchar_t chord[64]{};
    bool paused{}, commandsOnly{}, renderKeys{};
    ~InputOverlay() {
        if (mouse) UnhookWindowsHookEx(mouse);
        if (keyboard) UnhookWindowsHookEx(keyboard);
        if (active == this) active = nullptr;
    }
    void Open(bool clicks, bool keys, const NativeSettings& settings) {
        commandsOnly=settings.commandsOnly!=0;
        renderKeys=keys;
        active = this;
        if (clicks && !(mouse = SetWindowsHookExW(WH_MOUSE_LL, Mouse, GetModuleHandleW(nullptr), 0)))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        if ((keys || settings.hideCursorTyping) &&
            !(keyboard = SetWindowsHookExW(WH_KEYBOARD_LL, Key, GetModuleHandleW(nullptr), 0)))
            Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    static LRESULT CALLBACK Mouse(int code, WPARAM message, LPARAM data) {
        if (code == HC_ACTION && active && !active->paused &&
            (message == WM_LBUTTONDOWN || message == WM_RBUTTONDOWN || message == WM_MBUTTONDOWN)) {
            const auto input = reinterpret_cast<const MSLLHOOKSTRUCT*>(data);
            if (!(input->flags & LLMHF_LOWER_IL_INJECTED)) {
                active->click = input->pt;
                active->clicked = Now();
            }
        }
        return CallNextHookEx(nullptr, code, message, data);
    }
    static LRESULT CALLBACK Key(int code, WPARAM message, LPARAM data) {
        if (code == HC_ACTION && active && !active->paused && (message == WM_KEYDOWN || message == WM_SYSKEYDOWN)) {
            const auto input = reinterpret_cast<const KBDLLHOOKSTRUCT*>(data);
            const bool ctrl = (GetAsyncKeyState(VK_CONTROL) < 0);
            const bool alt = (input->flags & LLKHF_ALTDOWN) != 0;
            const bool shift = (GetAsyncKeyState(VK_SHIFT) < 0);
            const auto key = input->vkCode;
            if (input->flags & LLKHF_LOWER_IL_INJECTED) return CallNextHookEx(nullptr,code,message,data);
            // Never place the contents of plain typing into a recording.
            if (!ctrl && !alt && ((key>='A' && key<='Z') || (key>='0' && key<='9') ||
                key==VK_PACKET || key==VK_SPACE || (key>=VK_OEM_1 && key<=VK_OEM_8))) {
                active->typing=Now();
                if (active->renderKeys && !active->commandsOnly) {
                    wcscpy_s(active->chord,L"Typing");
                    active->typed=active->typing;
                }
            } else if (active->renderKeys &&
                (((ctrl || alt) && key >= 'A' && key <= 'Z') || (key >= VK_F1 && key <= VK_F24) ||
                    (key >= VK_PRIOR && key <= VK_DOWN) || key == VK_ESCAPE)) {
                wchar_t name[28]{};
                const auto codePoint=input->scanCode ? input->scanCode : MapVirtualKeyW(key,MAPVK_VK_TO_VSC);
                const LONG scan = LONG((codePoint << 16) | ((input->flags & LLKHF_EXTENDED) << 24));
                if (GetKeyNameTextW(scan, name, static_cast<int>(std::size(name)))) {
                    swprintf_s(active->chord, L"%s%s%s%s", ctrl ? L"Ctrl+" : L"", alt ? L"Alt+" : L"",
                        shift ? L"Shift+" : L"", name);
                    active->typed = Now();
                }
            }
        }
        return CallNextHookEx(nullptr, code, message, data);
    }
};

D2D1_RECT_F KeyBox(int width,int height,unsigned position) {
    const int w=std::min(width,200), h=std::min(height,30);
    const int x=std::clamp(position%3==0 ? 6 : position%3==1 ? (width-w)/2 : width-w-6,0,width-w);
    const int y=std::clamp(position<3 ? 6 : height-h-6,0,height-h);
    return {float(x),float(y),float(x+w),float(y+h)};
}
SIZE VideoDimensions(int width,int height,UINT dpi,const NativeSettings& settings) {
    constexpr SIZE limits[]{{16384,16384},{3840,2160},{1920,1080},{1280,720}};
    auto limit=limits[settings.maxResolution];
    if (width<height) std::swap(limit.cx,limit.cy);
    const double scale=std::min({1.,settings.scaleVideo ? 96./std::max(96u,dpi) : 1.,
        double(limit.cx)/width,double(limit.cy)/height});
    return {std::max(2L,std::lround(width*scale/2)*2),std::max(2L,std::lround(height*scale/2)*2)};
}
void DrawRecordingCursor(ID3D11DeviceContext1* context,ID3D11RenderTargetView* target,
    RECT area,POINT pointer,bool enabled) {
    if (!enabled || !PtInRect(&area,pointer)) return;
    const auto x=pointer.x-area.left,y=pointer.y-area.top;
    const RECT cross[]{{x-5,y,x+6,y+1},{x,y-5,x+1,y+6}};
    constexpr float cyan[]{0.08f,0.78f,1,1};
    context->ClearView(target,cyan,cross,UINT(std::size(cross)));
}
struct RecordingDisplay {
    Display* display{};
    RECT slice{};
    std::shared_ptr<WgcStream> wgc;
    void Copy(Desktop& desktop, RECT area, ID3D11Texture2D* target) {
        if (!wgc && display->duplication) {
            try { desktop.Refresh(*display, 0, false); }
            catch (HRESULT error) {
                if (error != DXGI_ERROR_ACCESS_LOST && error != DXGI_ERROR_UNSUPPORTED &&
                    error != DXGI_ERROR_WAIT_TIMEOUT) throw;
                display->duplication.Reset();
            }
        }
        if (!display->duplication) {
            if (!wgc) wgc = OpenWgc(*display);
            PollWgc(*wgc, *display);
        }
        if (!display->snapshot) return;
        const auto x = static_cast<UINT>(slice.left - display->bounds.left);
        const auto y = static_cast<UINT>(slice.top - display->bounds.top);
        const D3D11_BOX box{x, y, 0, x + Width(slice), y + Height(slice), 1};
        display->context->CopySubresourceRegion(target, 0, slice.left - area.left, slice.top - area.top,
            0, display->snapshot.Get(), 0, &box);
    }
};
}

EncodeResult TestRecorder(const wchar_t* path, unsigned frames) {
    constexpr UINT w = 3840, h = 2160;
    ComPtr<ID3D11Device> gpu;
    ComPtr<ID3D11DeviceContext> immediate;
    Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
        D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
        nullptr, 0, D3D11_SDK_VERSION, &gpu, nullptr, &immediate));
    ComPtr<ID3D11DeviceContext1> context;
    Check(immediate.As(&context));
    Encoder encoder(gpu.Get(), path, w, h, true);
    EncodeResult result{};
    encoder.profile = &result;
    constexpr UINT fixtureCount = 8;
    std::array<ComPtr<ID3D11VideoProcessorInputView>, fixtureCount> fixtures;
    const auto fixtureClock = Now();
    const auto fixtureCpu = CpuMilliseconds();
    for (UINT i = 0; i < fixtures.size(); ++i) {
        auto texture = Texture(gpu.Get(), w, h, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET);
        ComPtr<ID3D11RenderTargetView> view;
        Check(gpu->CreateRenderTargetView(texture.Get(), nullptr, &view));
        const float background[]{0.1f,0.16f,0.22f,1};
        const float marker[]{0.28f,0.8f,0.97f,1};
        const LONG left = LONG(i * 321), top = LONG(i * 177);
        const D3D11_RECT box{left,top,left+600,top+400};
        context->ClearRenderTargetView(view.Get(), background);
        context->ClearView(view.Get(), marker, &box, 1);
        fixtures[i] = encoder.InputView(texture.Get());
    }
    // Fence fixture rendering before timing BGRA-to-NV12 processing and encoding.
    ComPtr<ID3D11Device5> device5;
    ComPtr<ID3D11DeviceContext4> context4;
    ComPtr<ID3D11Fence> fence;
    Handle ready(CreateEventW(nullptr, FALSE, FALSE, nullptr));
    if (!ready) Check(HRESULT_FROM_WIN32(GetLastError()));
    Check(gpu.As(&device5));
    Check(immediate.As(&context4));
    Check(device5->CreateFence(0, D3D11_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)));
    Check(context4->Signal(fence.Get(), 1));
    immediate->Flush();
    Check(fence->SetEventOnCompletion(1, ready.value));
    if (WaitForSingleObject(ready.value, 5000) != WAIT_OBJECT_0) Check(E_FAIL);
    result.fixtureMs = Milliseconds(fixtureClock);
    result.fixtureCpuMs = CpuMilliseconds() - fixtureCpu;
    const auto cpu = CpuMilliseconds();
    const auto clock = Now();
    for (UINT index = 0; index < frames; ++index) {
        const auto submit = Now();
        encoder.Frame(fixtures[index % fixtureCount].Get(), index);
        result.frameSubmitMs += Milliseconds(submit);
        constexpr UINT batch = 4;
        if ((index + 1) % batch == 0 || index + 1 == frames) {
            const auto audio = Now();
            const auto due = UINT64(index + 1) * AudioRate / Rate;
            encoder.Audio(nullptr, static_cast<UINT>(due - encoder.audioFrames));
            result.audioSubmitMs += Milliseconds(audio);
        }
    }
    const auto finalize = Now();
    encoder.Finish();
    result.finalizeMs = Milliseconds(finalize);
    const auto ms = Milliseconds(clock);
    result.fps = frames * 1000.0 / ms;
    result.cpuPercent = (CpuMilliseconds() - cpu) * 100.0 / ms;
    result.hardware = encoder.hardware;
    result.frames = frames;
    return result;
}

void TestConfiguredRecording(ID3D11Device* device,PCWSTR base,bool gif) {
    const auto stem=std::wstring(base)+L".cadence";
    const auto config=stem+L".ini", video=stem+L".mp4", output=stem+L".gif";
    struct Delete {
        const std::wstring &config,&video,&output;
        ~Delete() { DeleteFileW(config.c_str()); DeleteFileW(video.c_str()); DeleteFileW(output.c_str()); }
    } remove{config,video,output};
    auto settings=DefaultSettings();
    const auto texture=Texture(device,128,96,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_RENDER_TARGET);
    for (const auto option : {0u,1u}) {
        if (gif) settings.gifRate=option;
        else settings.recordingRate=option;
        WriteSettingsFile(config,settings);
        const auto reopened=ReadSettingsFile(config);
        const auto rate=RecordingFps(reopened,gif);
        const UINT expected=gif ? (option ? 6u : 12u) : (option ? 30u : 60u);
        if (rate!=expected) Check(E_FAIL);
        DeleteFileW(video.c_str());
        {
            const auto sourceRate=gif ? Rate : rate;
            Encoder encoder(device,video.c_str(),128,96,false,sourceRate);
            const auto frame=encoder.InputView(texture.Get());
            for (UINT i=0;i<sourceRate;++i) encoder.Frame(frame.Get(),i);
            encoder.Finish();
        }
        const auto info=InspectVideo(video.c_str());
        if (!gif) {
            if (info.fps!=expected*info.denominator || std::abs(info.duration-MediaSecond)>10000)
                Check(HRESULT_FROM_WIN32(ERROR_INVALID_TIME));
            continue;
        }
        ConvertVideoToGif(video.c_str(),output.c_str(),rate,rate,reopened);
        if (GifFile(output.c_str()).Count()!=expected) Check(HRESULT_FROM_WIN32(ERROR_INVALID_DATA));
        ComPtr<IWICImagingFactory> factory;
        ComPtr<IWICBitmapDecoder> decoder;
        Check(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&factory)));
        Check(factory->CreateDecoderFromFilename(output.c_str(),nullptr,GENERIC_READ,WICDecodeMetadataCacheOnDemand,&decoder));
        unsigned duration{};
        for (UINT i=0;i<expected;++i) {
            ComPtr<IWICBitmapFrameDecode> frame;
            ComPtr<IWICMetadataQueryReader> metadata;
            PROPVARIANT delay{};
            Check(decoder->GetFrame(i,&frame));
            Check(frame->GetMetadataQueryReader(&metadata));
            Check(metadata->GetMetadataByName(L"/grctlext/Delay",&delay));
            const unsigned ticks=delay.vt==VT_UI2 ? delay.uiVal : 0;
            PropVariantClear(&delay);
            if (!ticks) Check(E_FAIL);
            duration+=ticks;
        }
        if (duration!=100) Check(HRESULT_FROM_WIN32(ERROR_INVALID_TIME));
    }
}
void TestRecordingPreference(ID3D11Device* device,PCWSTR base,unsigned control) {
    const auto config=std::wstring(base)+L".recording-preference.ini";
    const auto video=std::wstring(base)+L".recording-preference.mp4";
    struct Delete {
        const std::wstring &config,&video;
        ~Delete() { DeleteFileW(config.c_str()); DeleteFileW(video.c_str()); }
    } remove{config,video};
    auto settings=DefaultSettings();
    if (control==83) {
        Graphics graphics;
        graphics.Open(device);
        graphics.Text();
        Hud hud;
        hud.recording=true;
        const auto baseline=HudPixels(graphics,device,hud);
        for (unsigned enabled : {0u,1u}) {
            settings.recordingTimer=enabled;
            WriteSettingsFile(config,settings);
            hud.showTimer=ReadSettingsFile(config).recordingTimer!=0;
            if (hud.showTimer!=bool(enabled)) Check(E_FAIL);
            hud.seconds=0;
            const auto start=HudPixels(graphics,device,hud);
            hud.seconds=63;
            hud.paused=true;
            const auto paused=HudPixels(graphics,device,hud);
            hud.paused=false;
            const auto resumed=HudPixels(graphics,device,hud);
            bool textChanged{};
            for (unsigned y=0;y<40;++y) {
                const auto offset=(y*start.width+25)*4;
                constexpr unsigned width=(81-25)*4;
                if (memcmp(paused.pixels.data()+offset,resumed.pixels.data()+offset,width)) Check(E_FAIL);
                textChanged|=memcmp(start.pixels.data()+offset,resumed.pixels.data()+offset,width)!=0;
                const auto stop=(y*start.width+160)*4;
                if (memcmp(start.pixels.data()+stop,baseline.pixels.data()+stop,32*4)) Check(E_FAIL);
            }
            if (textChanged!=bool(enabled)) Check(E_FAIL);
        }
        return;
    }
    const auto texture=Texture(device,128,96,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_RENDER_TARGET);
    ComPtr<ID3D11RenderTargetView> target;
    Check(device->CreateRenderTargetView(texture.Get(),nullptr,&target));
    ComPtr<ID3D11DeviceContext> immediate;
    ComPtr<ID3D11DeviceContext1> context;
    device->GetImmediateContext(&immediate);
    Check(immediate.As(&context));
    constexpr RECT area{-20,-10,108,86};
    constexpr POINT point{44,38};
    constexpr float black[]{0,0,0,1};
    for (unsigned enabled : {0u,1u}) {
        settings.recordingCursor=enabled;
        WriteSettingsFile(config,settings);
        const auto stored=ReadSettingsFile(config);
        if (stored.recordingCursor!=enabled) Check(E_FAIL);
        DeleteFileW(video.c_str());
        context->ClearRenderTargetView(target.Get(),black);
        DrawRecordingCursor(context.Get(),target.Get(),area,point,stored.recordingCursor!=0);
        {
            Encoder encoder(device,video.c_str(),128,96,false,30);
            const auto input=encoder.InputView(texture.Get());
            for (UINT i=0;i<12;++i) encoder.Frame(input.Get(),i);
            encoder.Finish();
        }
        const auto pixels=VideoFrame(video.c_str(),0);
        const auto center=pixels.pixels.data()+(48*pixels.width+64)*4;
        const auto outside=pixels.pixels.data()+(30*pixels.width+36)*4;
        if ((center[0]>120)!=bool(enabled) || outside[0]>30 || outside[1]>30) Check(E_FAIL);
    }
}
void TestRecordingQuality(ID3D11Device* device,PCWSTR base) {
    const auto ini=std::wstring(base)+L".recording-quality.ini";
    const auto video=std::wstring(base)+L".recording-quality.mp4";
    struct Cleanup {
        PCWSTR ini,video;
        ~Cleanup() { DeleteFileW(ini); DeleteFileW(video); }
    } cleanup{ini.c_str(),video.c_str()};
    auto options=DefaultSettings();
    constexpr UINT width=128,height=96,rate=30;
    const auto texture=Texture(device,width,height,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_RENDER_TARGET);
    ComPtr<ID3D11DeviceContext> context;
    device->GetImmediateContext(&context);
    ComPtr<ID3D11RenderTargetView> target;
    Check(device->CreateRenderTargetView(texture.Get(),nullptr,&target));
    UINT previous{};
    for (unsigned quality : {1u,2u}) {
        options.recordingQuality=quality;
        WriteSettingsFile(ini,options);
        const auto persisted=ReadSettingsFile(ini);
        if (persisted.recordingQuality!=quality) Check(HRESULT_FROM_WIN32(ERROR_INVALID_DATA));
        DeleteFileW(video.c_str());
        UINT bitrate{};
        {
            Encoder encoder(device,video.c_str(),width,height,false,rate,persisted.recordingQuality,&bitrate);
            const auto input=encoder.InputView(texture.Get());
            for (UINT i=0;i<rate;++i) {
                const float color[]{.25f,.5f,float(i)/rate,1.f};
                context->ClearRenderTargetView(target.Get(),color);
                encoder.Frame(input.Get(),i);
            }
            encoder.Finish();
        }
        const auto info=InspectVideo(video.c_str());
        if (bitrate!=width*height*(quality==1 ? 2u : 5u) || bitrate<=previous) Check(E_INVALIDARG);
        if (info.width!=width || info.height!=height || info.duration<MediaSecond-10000) Check(E_BOUNDS);
        const auto frame=VideoFrame(video.c_str(),0);
        if (frame.width!=width || frame.height!=height || frame.pixels.size()!=size_t(width)*height*4 ||
            frame.pixels[1]<80 || frame.pixels[1]>180) Check(E_UNEXPECTED);
        previous=bitrate;
    }
}
void TestRecordingAspects() {
    static_assert(std::size(AspectNames) == 14 && std::size(Ratios) == std::size(AspectNames));
    const RECT bounds{-1920, -200, 0, 880}, selected{-1400, -150, -435, 610};
    for (unsigned i = 0; i < std::size(Ratios); ++i) {
        const auto fitted = Fit(selected, bounds, i);
        const auto w = Width(fitted), h = Height(fitted);
        if (w < 2 || h < 2 || (w & 1) || (h & 1) || fitted.left < bounds.left || fitted.right > bounds.right ||
            fitted.top < bounds.top || fitted.bottom > bounds.bottom) Check(E_FAIL);
        if (i && std::abs(double(w) / h - Ratios[i]) > 0.015) Check(E_FAIL);
        if (!i && (w != 964 || h != 760)) Check(E_FAIL);
    }
}

void Record(Desktop& desktop, HWND owner, RECT area,RecordingSession& session) {
    Hud hud;
    const auto foreground=GetForegroundWindow();
    const auto& options=Settings();
    hud.showTimer=options.recordingTimer!=0;
    for (size_t i=0;i<std::size(HudOptions);++i) hud.options[i]=options.recordingInputs[i]!=0;
    hud.area=area; hud.desktop=desktop.bounds;
    OpenHud(hud, owner);
    while (!hud.begin && !hud.closed) Pump(hud, true);
    if (hud.closed) return;
    const auto ratio = hud.ratio;
    area = Fit(area, desktop.bounds, ratio);
    if (Width(area)<2 || Height(area)<2 || Width(area)>16384 || Height(area)>16384) Check(E_INVALIDARG);
    auto base = std::find_if(desktop.displays.begin(), desktop.displays.end(), [&](const Display& display) {
        RECT slice{};
        return IntersectRect(&slice, &area, &display.bounds);
    });
    if (base == desktop.displays.end()) Check(E_INVALIDARG);
    std::vector<RecordingDisplay> inputs;
    UINT dpi=base->dpi;
    int largest{};
    for (auto& display : desktop.displays) {
        RECT slice{};
        if (!IntersectRect(&slice, &area, &display.bounds)) continue;
        if (display.device.Get() != base->device.Get()) Check(DXGI_ERROR_UNSUPPORTED);
        const int pixels=Width(slice)*Height(slice);
        if (pixels>largest) { largest=pixels; dpi=display.dpi; }
        inputs.push_back({&display, slice, {}});
    }
    wchar_t path[32768]{};
    SYSTEMTIME time{};
    GetLocalTime(&time);
    const auto stem=CaptureFilenameForSave(Settings().name,L"recording",L"",time,foreground);
    const auto name=SuggestCaptureName(options.folder,stem,hud.gif ? L".gif" : L".mp4");
    wcscpy_s(path,name.c_str());
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = hud.window;
    dialog.lpstrFilter = hud.gif ? L"GIF image\0*.gif\0\0" : L"MP4 video\0*.mp4\0\0";
    dialog.lpstrFile = path;
    dialog.lpstrInitialDir = Settings().folder.empty() ? nullptr : Settings().folder.c_str();
    dialog.nMaxFile = static_cast<DWORD>(std::size(path));
    dialog.lpstrDefExt = hud.gif ? L"gif" : L"mp4";
    dialog.Flags = OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
    const auto rate=hud.gif ? Rate : RecordingFps(options,false);
    const auto gifRate=RecordingFps(options,true);
    const auto gifFrameLimit=std::min(833ULL*rate,10000ULL*rate/gifRate);
    const SIZE source{Width(area),Height(area)};
    const auto encoded=hud.gif ? source : VideoDimensions(source.cx,source.cy,dpi,options);
    struct SessionGuard {
        RecordingSession& session;
        ~SessionGuard() { session={}; }
    } guard{session};
    do {
    hud.restart = hud.paused = false;
    std::unique_ptr<Loopback> audio;
    if (!hud.gif && (hud.options[0] || hud.options[1])) audio = std::make_unique<Loopback>(hud.options[0], hud.options[1]);
    RecordingFile output(path);
    Encoder encoder(base->device.Get(),output.temporary.c_str(),encoded.cx,encoded.cy,
        bool(audio),rate,options.recordingQuality,nullptr,source);
    auto frame = Texture(base->device.Get(), Width(area), Height(area), DXGI_FORMAT_B8G8R8A8_UNORM,
        D3D11_BIND_RENDER_TARGET);
    auto frameInput = encoder.InputView(frame.Get());
    std::shared_ptr<RecorderCamera> camera;
    if (hud.options[2]) {
        try {
            camera = OpenCamera(base->device.Get(), encoder.manager.Get(),
                std::max(1, Width(area) / 4), std::max(1, Height(area) / 4));
            const auto start = Now();
            while (!PollCamera(*camera) && Milliseconds(start) < 2500) Sleep(10);
            if (!PollCamera(*camera)) Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
        } catch (...) {
            MessageBoxW(hud.window, L"WinShot X could not start GPU webcam capture.", L"WinShot X", MB_ICONERROR);
            return;
        }
    }
    ComPtr<ID3D11RenderTargetView> target;
    Check(base->device->CreateRenderTargetView(frame.Get(), nullptr, &target));
    ComPtr<ID3D11DeviceContext1> context;
    Check(base->context.As(&context));
    Graphics labels;
    ComPtr<ID2D1Bitmap1> labelTarget;
    if (hud.options[4]) {
        labels.Open(base->device.Get());
        labels.Text();
        labelTarget = labels.Bitmap(frame.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
    }
    InputOverlay overlay;
    Handle timer(CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS));
    if (!timer) Check(HRESULT_FROM_WIN32(GetLastError()));
    hud.recording = true;
    const bool excluded=SetWindowDisplayAffinity(hud.window,WDA_EXCLUDEFROMCAPTURE)!=FALSE;
    hud.area=area; hud.seconds=0;
    hud.focus=-1;
    hud.countdown=options.countdown;
    PositionHud(hud);
    if (hud.countdown) {
        ShowWindow(hud.window,SW_SHOW);
        const auto start=Now();
        while (!hud.closed) {
            const auto elapsed=unsigned(Milliseconds(start));
            if (elapsed>=options.countdown*1000) break;
            const auto left=options.countdown-elapsed/1000;
            if (hud.countdown!=left) { hud.countdown=left; RefreshHud(hud); }
            MsgWaitForMultipleObjectsEx(0,nullptr,1000-elapsed%1000,QS_ALLINPUT,MWMO_INPUTAVAILABLE);
            Pump(hud,false);
        }
        if (hud.closed) return;
        hud.countdown=0;
        RefreshHud(hud);
    }
    RECT bounds{}, overlap{};
    GetWindowRect(hud.window,&bounds);
    const bool visible=options.recordingControls || !options.showIcon;
    if (visible && !excluded && IntersectRect(&overlap,&area,&bounds)) Check(E_ACCESSDENIED);
    ShowWindow(hud.window,visible ? SW_SHOW : SW_HIDE);
    Check(DwmFlush());
    desktop.Freeze(150,true);
    session={hud.window,false};
    overlay.Open(hud.options[3],hud.options[4],options);
    if (audio) audio->Start();
    bool paused{};
    UINT64 index{};
    Clock epoch = Now();
    auto queue = [&] {
        const double due = 1000.0 * double(index) / rate;
        LARGE_INTEGER delay{};
        delay.QuadPart = -std::max(1LL, static_cast<LONGLONG>((due - Milliseconds(epoch)) * 10000));
        if (!SetWaitableTimer(timer.value, &delay, 0, nullptr, nullptr, FALSE))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        return MsgWaitForMultipleObjectsEx(1, &timer.value, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    };
    double pauseAt{};
    while (!hud.closed && !hud.restart) {
        Pump(hud, false);
        if (hud.closed || hud.restart) break;
        if (hud.paused != paused) {
            session.paused=paused=hud.paused;
            overlay.paused = paused;
            overlay.clicked=overlay.typed=overlay.typing={};
            if (paused) {
                if (audio) {
                    audio->Drain(encoder,index*AudioRate/rate,true);
                    audio->Stop();
                }
                pauseAt = Milliseconds(epoch);
            } else {
                LARGE_INTEGER frequency{};
                QueryPerformanceFrequency(&frequency);
                const auto gap = Milliseconds(epoch) - pauseAt;
                epoch.QuadPart += static_cast<LONGLONG>(gap * frequency.QuadPart / 1000);
                if (audio) audio->Start();
            }
        }
        if (paused) { Pump(hud, true); continue; }
        const auto ready = queue();
        if (ready == WAIT_OBJECT_0 + 1) continue;
        if (ready != WAIT_OBJECT_0) Check(E_FAIL);
        const float black[]{0, 0, 0, 1}, cyan[]{0.08f, 0.78f, 1, 1};
        if (inputs.size() != 1 || !EqualRect(&area, &inputs.front().slice))
            context->ClearRenderTargetView(target.Get(), black);
        for (auto& input : inputs) input.Copy(desktop, area, frame.Get());
        if (camera) {
            // The camera processor already fits and converts the source into this GPU slot.
            auto webcam = PollCamera(*camera);
            D3D11_TEXTURE2D_DESC size{};
            webcam->GetDesc(&size);
            const auto x=options.cameraCorner&1 ? Width(area)-size.Width : 0;
            const auto y=options.cameraCorner&2 ? Height(area)-size.Height : 0;
            context->CopySubresourceRegion(frame.Get(),0,x,y,0,webcam,0,nullptr);
        }
        POINT pointer{};
        const bool typing=options.hideCursorTyping && overlay.typing.QuadPart && Milliseconds(overlay.typing)<900;
        if (options.recordingCursor && !typing && GetCursorPos(&pointer))
            DrawRecordingCursor(context.Get(),target.Get(),area,pointer,true);
        if (overlay.clicked.QuadPart && Milliseconds(overlay.clicked) < 340 && PtInRect(&area, overlay.click)) {
            const auto x = overlay.click.x - area.left, y = overlay.click.y - area.top;
            const RECT mark[]{{x-12,y-12,x+13,y-9}, {x-12,y+10,x+13,y+13},
                {x-12,y-9,x-9,y+10}, {x+10,y-9,x+13,y+10}};
            context->ClearView(target.Get(), cyan, mark, static_cast<UINT>(std::size(mark)));
        }
        if (labelTarget && overlay.typed.QuadPart && Milliseconds(overlay.typed) < 900) {
            const auto label=KeyBox(Width(area),Height(area),options.keyPosition);
            labels.draw->SetTarget(labelTarget.Get());
            labels.draw->BeginDraw();
            labels.Fill(label, D2D1::ColorF(0.07f, 0.10f, 0.14f));
            labels.Label(overlay.chord,D2D1::RectF(label.left+6,label.top,label.right,label.bottom));
            const auto drawn = labels.draw->EndDraw();
            labels.draw->SetTarget(nullptr);
            Check(drawn);
        }
        const auto dueIndex = static_cast<UINT64>(Milliseconds(epoch) * rate / 1000);
        if (dueIndex > index + 2) index = dueIndex;
        encoder.Frame(frameInput.Get(), index++);
        const auto seconds=unsigned(index/rate);
        if (seconds!=hud.seconds) {
            hud.seconds=seconds;
            if (hud.showTimer) RefreshHud(hud);
        }
        if (hud.gif && index>=gifFrameLimit) hud.closed=true;
        if (audio) audio->Drain(encoder, index * AudioRate / rate);
    }
    session={};
    overlay.paused=true;
    if (audio && !paused) {
        if (!hud.restart) audio->Drain(encoder, index * AudioRate / rate, true);
        audio->Stop();
    }
    encoder.Finish();
    if (index && !hud.restart && !hud.discard) {
        ShowWindow(hud.window,SW_HIDE);
        std::wstring completed;
        if (hud.gif) {
            const auto count=UINT(std::min(10000ULL,(index*gifRate+rate-1)/rate));
            RecordingFile gif(path,true);
            ConvertVideoToGif(output.temporary.c_str(),gif.temporary.c_str(),count,gifRate,options);
            completed=gif.Commit(path);
        }
        else completed=output.Commit(path);
        if (options.rememberRecording) {
            Settings().lastRecording=area;
            try { StoreSettings(Settings()); } catch (...) { /* The recording is already complete. */ }
        }
        RememberLocalFile(completed.c_str());
        FinishRecording(owner,completed.c_str(),hud.gif ? output.temporary.c_str() : completed.c_str());
    }
    } while (hud.restart && !hud.closed);
}

void TestRecordingHud(ID3D11Device* device) {
    Hud hud;
    hud.graphics.Open(device);
    hud.graphics.Text();
    hud.dpi=120;
    hud.recording=true;
    const auto plain=HudPixels(hud.graphics,device,hud);
    for (int i=0;i<4;++i) {
        hud.focus=i;
        const auto focused=HudPixels(hud.graphics,device,hud);
        unsigned changed{};
        for (unsigned y=0;y<plain.height;++y) for (unsigned x=0;x<plain.width;++x) {
            const size_t offset=(size_t(y)*plain.width+x)*4;
            if (!memcmp(plain.pixels.data()+offset,focused.pixels.data()+offset,4)) continue;
            if (int(x)<hud.Scale(81+38*i)-1 || int(x)>hud.Scale(119+38*i)+1) Check(E_FAIL);
            ++changed;
        }
        if (changed<100) Check(E_FAIL);
    }
    hud.focus=-1;
    hud.countdown=2;
    const auto two=HudPixels(hud.graphics,device,hud);
    hud.countdown=1;
    const auto one=HudPixels(hud.graphics,device,hud);
    if (two.pixels==one.pixels || one.pixels==plain.pixels) Check(E_FAIL);
}
void TestRecordingSession(PCWSTR base) {
    const auto path=std::wstring(base)+L".session.ini";
    auto settings=DefaultSettings();
    settings.lastRecording={-1600,-40,-320,680};
    settings.rememberRecording=1;
    settings.countdown=3;
    settings.recordingControls=0;
    settings.scaleVideo=1;
    settings.maxResolution=3;
    settings.hideCursorTyping=1;
    settings.commandsOnly=0;
    settings.keyPosition=5;
    WriteSettingsFile(path,settings);
    const auto saved=ReadSettingsFile(path);
    DeleteFileW(path.c_str());
    if (!saved.rememberRecording || !EqualRect(&saved.lastRecording,&settings.lastRecording) ||
        saved.countdown!=3 || saved.recordingControls || saved.maxResolution!=3 || !saved.scaleVideo ||
        !saved.hideCursorTyping || saved.commandsOnly || saved.keyPosition!=5) Check(E_FAIL);
    const auto high=VideoDimensions(1536,864,144,saved), tall=VideoDimensions(2160,3840,96,saved);
    if (high.cx!=1024 || high.cy!=576 || tall.cx!=720 || tall.cy!=1280) Check(E_FAIL);
    for (unsigned i=0;i<6;++i) {
        const auto box=KeyBox(640,360,i), tiny=KeyBox(64,18,i);
        if (box.left!=6+214*(i%3) || box.top!=(i<3 ? 6 : 324) ||
            tiny.left!=0 || tiny.top!=0 || tiny.right!=64 || tiny.bottom!=18) Check(E_FAIL);
    }
}
void TestRecordingCollision(PCWSTR base) {
    RecordingFile existing(base), unrelated(base);
    std::wstring failed;
    {
        RecordingFile take(base);
        failed=take.temporary;
        try { take.Commit(existing.temporary+L"\\missing.mp4"); }
        catch (HRESULT) {}
        if (take.temporary.empty()) Check(E_FAIL);
    }
    RecordingFile retry(base);
    const auto result=retry.Commit(existing.temporary);
    if (result==existing.temporary || !DeleteFileW(result.c_str()) ||
        GetFileAttributesW(failed.c_str())!=INVALID_FILE_ATTRIBUTES ||
        GetFileAttributesW(existing.temporary.c_str())==INVALID_FILE_ATTRIBUTES ||
        GetFileAttributesW(unrelated.temporary.c_str())==INVALID_FILE_ATTRIBUTES) Check(E_FAIL);
}
void TestRecordingAudioMix() {
    if (MixSample(30000,10000) != SHRT_MAX || MixSample(-30000,-10000) != SHRT_MIN ||
        MixSample(3000,-1000) != 2000) Check(E_FAIL);
    LONG lastRight=AspectRow.right;
    for (size_t i=0; i<std::size(HudOptions); ++i) {
        const auto button=HudOption(i);
        if (button.left<lastRight || Width(button)!=40 || Height(button)!=40 ||
            button.top!=8 || button.right>HudWidth || button.bottom>GifRow.top) Check(E_FAIL);
        lastRight=button.right;
    }
    const POINT gif{12,90}, video{12,126};
    if (!PtInRect(&GifRow,gif) || PtInRect(&VideoRow,gif) ||
        !PtInRect(&VideoRow,video) || PtInRect(&GifRow,video) || VideoRow.bottom>=HudHeight) Check(E_FAIL);
}
Image RecorderVisual(ID3D11Device* device) {
    Graphics g;
    g.Open(device);
    g.Text();
    Hud hud;
    hud.area={132,20,468,175};
    hud.desktop={0,0,600,294};
    hud.options={true,false,false,false,false};
    const auto frame=ui::CompositeFrame(HudFrame(hud,HudPixels(g,device,hud)),0x8C8C8C);
    Image result{600,294,std::vector<BYTE>(600*294*4,0x8C)};
    for (size_t i=3; i<result.pixels.size(); i+=4) result.pixels[i]=255;
    for (UINT y=0; y<frame.height; ++y)
        std::memcpy(result.pixels.data()+(size_t(73-hud.Margin()+y)*result.width+72-hud.Margin())*4,
            frame.pixels.data()+size_t(y)*frame.width*4,size_t(frame.width)*4);
    return result;
}
void ui::TestHudCorners(ID3D11Device* device, PCWSTR report) {
    Hud hud;
    hud.device=device;
    hud.graphics.Open(device);
    hud.graphics.Text();
    hud.area={132,20,468,175};
    hud.desktop={0,0,600,294};
    hud.options={true,false,false,false,false};
    hud.window=CreateWindowExW(WS_EX_LAYERED|WS_EX_TOOLWINDOW,HudClass,L"",WS_POPUP,
        0,0,HudWidth,HudHeight,nullptr,nullptr,HudWindowClass(),&hud);
    if (!hud.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    for (const bool live : {false,true}) {
        hud.recording=live;
        hud.dpi=live ? 96 : 120;
        const auto margin=hud.Margin();
        RefreshHud(hud);
        std::array<RoundedPanel,3> storage{};
        const auto panels=hud.Panels(storage);
        constexpr DWORD colors[]{0x1C1C1E,0x1C1C1E,0x262628};
        CheckCornerFrame(hud.frame,panels,std::span(colors,panels.size()),margin,report,
            live ? L"recorder-live" : L"recorder-setup");
        const auto hit=[&](int x,int y) {
            POINT p{margin+hud.Scale(x),margin+hud.Scale(y)};
            ClientToScreen(hud.window,&p);
            return SendMessageW(hud.window,WM_NCHITTEST,0,MAKELPARAM(p.x,p.y));
        };
        if (hit(-2,20)!=HTTRANSPARENT || hit(0,0)!=HTTRANSPARENT ||
            hit(live ? 100 : 160,20)!=HTCLIENT) Check(E_FAIL);
        if (!live) {
            for (const int y : {61,153}) {
                if (hit(228,y)!=HTTRANSPARENT) Check(E_FAIL);
                const auto pixel=(size_t(margin+hud.Scale(y))*hud.frame.face.width+margin+hud.Scale(228))*4;
                if (hud.frame.face.pixels[pixel+3]!=0) Check(E_FAIL);
            }
            const auto video=HudClient(hud,MAKELPARAM(margin+hud.Scale(40),margin+hud.Scale(125)));
            if (hit(40,125)!=HTCLIENT || !PtInRect(&VideoRow,video)) Check(E_FAIL);
        }
    }
}
}
