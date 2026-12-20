#include "native.hpp"
#include "rust_core.hpp"
#include "graphics.hpp"
#include "recorder_camera.hpp"
#include <d3d11_4.h>
#include <mferror.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mftransform.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <commdlg.h>
#include <wrl/implements.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>

namespace ws {
namespace {
constexpr UINT Rate = 60, AudioRate = 48000;
constexpr UINT VideoSlots = 6;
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

void VideoType(IMFMediaType* type, const GUID& format, UINT width, UINT height) {
    Check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
    Check(type->SetGUID(MF_MT_SUBTYPE, format));
    Check(MFSetAttributeSize(type, MF_MT_FRAME_SIZE, width, height));
    Check(MFSetAttributeRatio(type, MF_MT_FRAME_RATE, Rate, 1));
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
    UINT width{}, height{};
    UINT64 audioFrames{};
    bool hardware{};
    EncodeResult* profile{};

    Encoder(ID3D11Device* device, const wchar_t* path, UINT w, UINT h, bool audio)
        : gpu(device), width(w), height(h) {
        ComPtr<ID3D11DeviceContext> immediate;
        gpu->GetImmediateContext(&immediate);
        Check(gpu.As(&video));
        Check(immediate.As(&context));
        ComPtr<ID3D11Multithread> threads;
        Check(immediate.As(&threads));
        threads->SetMultithreadProtected(TRUE);
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC desc{D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
            {Rate, 1}, w, h, {Rate, 1}, w, h, D3D11_VIDEO_USAGE_OPTIMAL_SPEED};
        Check(video->CreateVideoProcessorEnumerator(&desc, &enumerator));
        Check(video->CreateVideoProcessor(enumerator.Get(), 0, &processor));
        context->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);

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
        VideoType(output.Get(), MFVideoFormat_H264, w, h);
        Check(output->SetUINT32(MF_MT_AVG_BITRATE, w * h * 3));
        VideoType(input.Get(), MFVideoFormat_NV12, w, h);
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
        Check(sample->SetSampleTime(TimeAt(index, Rate)));
        Check(sample->SetSampleDuration(TimeAt(index + 1, Rate) - TimeAt(index, Rate)));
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
    explicit RecordingFile(const wchar_t* destination) {
        GUID guid{};
        Check(CoCreateGuid(&guid));
        wchar_t value[39]{};
        if (!StringFromGUID2(guid, value, static_cast<int>(std::size(value)))) Check(E_FAIL);
        temporary = std::wstring(destination) + L"." + value + L".partial.mp4";
        Handle file(CreateFileW(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL, nullptr));
        if (!file) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    ~RecordingFile() { if (!temporary.empty()) DeleteFileW(temporary.c_str()); }
    void Commit(const wchar_t* destination) {
        if (!MoveFileExW(temporary.c_str(), destination, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        temporary.clear();
    }
};

struct Loopback {
    ComPtr<IAudioClient> client;
    ComPtr<IAudioCaptureClient> capture;
    Loopback() {
        ComPtr<IMMDeviceEnumerator> devices;
        ComPtr<IMMDevice> output;
        Check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&devices)));
        Check(devices->GetDefaultAudioEndpoint(eRender, eConsole, &output));
        Check(output->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER, nullptr,
            reinterpret_cast<void**>(client.GetAddressOf())));
        WAVEFORMATEX wave{WAVE_FORMAT_PCM, Channels, AudioRate, AudioRate * Block, Block, 16, 0};
        Check(client->Initialize(AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
            1000000, 0, &wave, nullptr));
        Check(client->GetService(IID_PPV_ARGS(&capture)));
    }
    void Drain(Encoder& encoder, UINT64 dueFrames) {
        UINT available{};
        Check(capture->GetNextPacketSize(&available));
        while (available) {
            BYTE* data{};
            DWORD flags{};
            UINT frames{};
            Check(capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr));
            try { encoder.Audio(flags & AUDCLNT_BUFFERFLAGS_SILENT ? nullptr : data, frames); }
            catch (...) { capture->ReleaseBuffer(frames); throw; }
            Check(capture->ReleaseBuffer(frames));
            Check(capture->GetNextPacketSize(&available));
        }
        if (encoder.audioFrames + AudioRate / 10 < dueFrames)
            encoder.Audio(nullptr, static_cast<UINT>(dueFrames - encoder.audioFrames));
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

struct Hud {
    HWND window{}, ratio{}, audio{}, camera{}, clicks{}, keys{}, start{}, pause{}, stop{};
    bool begin{}, paused{}, closed{};
    ~Hud() { if (window) DestroyWindow(window); }
};
LRESULT CALLBACK HudProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_NCCREATE) {
        const auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto hud = reinterpret_cast<Hud*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (hud && message == WM_COMMAND) {
        switch (LOWORD(wp)) {
        case 1: hud->begin = true; return 0;
        case 2:
            hud->paused = !hud->paused;
            SetWindowTextW(hud->pause, hud->paused ? L"Resume" : L"Pause");
            return 0;
        case 3: hud->closed = true; return 0;
        }
    }
    if (hud && message == WM_CLOSE) { hud->closed = true; return 0; }
    return DefWindowProcW(window, message, wp, lp);
}

void OpenHud(Hud& hud, HWND owner) {
    const auto instance = GetModuleHandleW(nullptr);
    WNDCLASSW window{0, HudProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        reinterpret_cast<HBRUSH>(COLOR_BTNFACE + 1), nullptr, HudClass};
    if (!RegisterClassW(&window) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    hud.window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, HudClass, L"WinShot X Recorder",
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU, CW_USEDEFAULT, CW_USEDEFAULT, 328, 206,
        owner, nullptr, instance, &hud);
    if (!hud.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    auto control = [&](const wchar_t* type, const wchar_t* text, DWORD style, int x, int y, int w, int h, INT_PTR id) {
        auto child = CreateWindowExW(0, type, text, WS_CHILD | WS_VISIBLE | style, x, y, w, h, hud.window,
            reinterpret_cast<HMENU>(id), instance, nullptr);
        if (!child) Check(HRESULT_FROM_WIN32(GetLastError()));
        SendMessageW(child, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
        return child;
    };
    hud.ratio = control(L"COMBOBOX", L"", CBS_DROPDOWNLIST | WS_VSCROLL, 12, 12, 115, 280, 10);
    for (auto label : AspectNames) SendMessageW(hud.ratio, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(label));
    SendMessageW(hud.ratio, CB_SETCURSEL, 0, 0);
    hud.audio = control(L"BUTTON", L"System audio", BS_AUTOCHECKBOX, 145, 11, 152, 25, 11);
    hud.camera = control(L"BUTTON", L"Webcam", BS_AUTOCHECKBOX, 12, 44, 115, 25, 12);
    hud.clicks = control(L"BUTTON", L"Show mouse clicks", BS_AUTOCHECKBOX, 145, 44, 160, 25, 13);
    hud.keys = control(L"BUTTON", L"Show shortcut keys", BS_AUTOCHECKBOX, 12, 75, 230, 25, 14);
    hud.start = control(L"BUTTON", L"Start", BS_PUSHBUTTON, 12, 116, 90, 29, 1);
    hud.pause = control(L"BUTTON", L"Pause", BS_PUSHBUTTON | WS_DISABLED, 110, 116, 90, 29, 2);
    hud.stop = control(L"BUTTON", L"Stop", BS_PUSHBUTTON | WS_DISABLED, 208, 116, 90, 29, 3);
    SetWindowDisplayAffinity(hud.window, WDA_EXCLUDEFROMCAPTURE);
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
    Clock clicked{}, typed{};
    wchar_t chord[64]{};
    bool paused{};
    ~InputOverlay() {
        if (mouse) UnhookWindowsHookEx(mouse);
        if (keyboard) UnhookWindowsHookEx(keyboard);
        if (active == this) active = nullptr;
    }
    void Open(bool clicks, bool keys) {
        active = this;
        if (clicks && !(mouse = SetWindowsHookExW(WH_MOUSE_LL, Mouse, GetModuleHandleW(nullptr), 0)))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        if (keys && !(keyboard = SetWindowsHookExW(WH_KEYBOARD_LL, Key, GetModuleHandleW(nullptr), 0)))
            Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    static LRESULT CALLBACK Mouse(int code, WPARAM message, LPARAM data) {
        if (code == HC_ACTION && active && !active->paused &&
            (message == WM_LBUTTONDOWN || message == WM_RBUTTONDOWN || message == WM_MBUTTONDOWN)) {
            const auto input = reinterpret_cast<const MSLLHOOKSTRUCT*>(data);
            if (!(input->flags & LLMHF_INJECTED)) {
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
            // Exclude ordinary typing, modifiers on their own, and injected input.
            if (!(input->flags & LLKHF_INJECTED) &&
                (((ctrl || alt) && key >= 'A' && key <= 'Z') || (key >= VK_F1 && key <= VK_F24) ||
                    (key >= VK_PRIOR && key <= VK_DOWN) || key == VK_ESCAPE)) {
                wchar_t name[28]{};
                const LONG scan = LONG((input->scanCode << 16) | ((input->flags & LLKHF_EXTENDED) << 24));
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

void Record(Desktop& desktop, HWND owner, RECT area) {
    Hud hud;
    OpenHud(hud, owner);
    while (!hud.begin && !hud.closed) Pump(hud, true);
    if (hud.closed) return;
    const auto ratio = static_cast<unsigned>(SendMessageW(hud.ratio, CB_GETCURSEL, 0, 0));
    area = Fit(area, desktop.bounds, ratio);
    if (Width(area) < 2 || Height(area) < 2 || Width(area) > 3840 || Height(area) > 2160) Check(E_INVALIDARG);
    auto base = std::find_if(desktop.displays.begin(), desktop.displays.end(), [&](const Display& display) {
        RECT slice{};
        return IntersectRect(&slice, &area, &display.bounds);
    });
    if (base == desktop.displays.end()) Check(E_INVALIDARG);
    std::vector<RecordingDisplay> inputs;
    for (auto& display : desktop.displays) {
        RECT slice{};
        if (!IntersectRect(&slice, &area, &display.bounds)) continue;
        if (display.device.Get() != base->device.Get()) Check(DXGI_ERROR_UNSUPPORTED);
        inputs.push_back({&display, slice, {}});
    }
    const auto enabled = [](HWND box) { return SendMessageW(box, BM_GETCHECK, 0, 0) == BST_CHECKED; };
    std::unique_ptr<Loopback> audio;
    if (SendMessageW(hud.audio, BM_GETCHECK, 0, 0) == BST_CHECKED) audio = std::make_unique<Loopback>();
    wchar_t path[32768] = L"WinShot X recording.mp4";
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = hud.window;
    dialog.lpstrFilter = L"MP4 video\0*.mp4\0\0";
    dialog.lpstrFile = path;
    dialog.nMaxFile = static_cast<DWORD>(std::size(path));
    dialog.lpstrDefExt = L"mp4";
    dialog.Flags = OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
    RecordingFile output(path);
    Encoder encoder(base->device.Get(), output.temporary.c_str(), Width(area), Height(area), bool(audio));
    auto frame = Texture(base->device.Get(), Width(area), Height(area), DXGI_FORMAT_B8G8R8A8_UNORM,
        D3D11_BIND_RENDER_TARGET);
    auto frameInput = encoder.InputView(frame.Get());
    std::shared_ptr<RecorderCamera> camera;
    if (enabled(hud.camera)) {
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
    if (enabled(hud.keys)) {
        labels.Open(base->device.Get());
        labels.Text();
        labelTarget = labels.Bitmap(frame.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
    }
    InputOverlay overlay;
    overlay.Open(enabled(hud.clicks), enabled(hud.keys));
    Handle timer(CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS));
    if (!timer) Check(HRESULT_FROM_WIN32(GetLastError()));
    EnableWindow(hud.start, FALSE);
    EnableWindow(hud.ratio, FALSE);
    EnableWindow(hud.audio, FALSE);
    EnableWindow(hud.camera, FALSE);
    EnableWindow(hud.clicks, FALSE);
    EnableWindow(hud.keys, FALSE);
    EnableWindow(hud.pause, TRUE);
    EnableWindow(hud.stop, TRUE);
    if (audio) Check(audio->client->Start());
    bool paused{};
    UINT64 index{};
    Clock epoch = Now();
    auto queue = [&] {
        const double due = 1000.0 * double(index) / Rate;
        LARGE_INTEGER delay{};
        delay.QuadPart = -std::max(1LL, static_cast<LONGLONG>((due - Milliseconds(epoch)) * 10000));
        if (!SetWaitableTimer(timer.value, &delay, 0, nullptr, nullptr, FALSE))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        return MsgWaitForMultipleObjectsEx(1, &timer.value, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    };
    double pauseAt{};
    while (!hud.closed) {
        Pump(hud, false);
        if (hud.closed) break;
        if (hud.paused != paused) {
            paused = hud.paused;
            overlay.paused = paused;
            overlay.clicked = overlay.typed = {};
            if (paused) {
                if (audio) { Check(audio->client->Stop()); Check(audio->client->Reset()); }
                pauseAt = Milliseconds(epoch);
            } else {
                LARGE_INTEGER frequency{};
                QueryPerformanceFrequency(&frequency);
                const auto gap = Milliseconds(epoch) - pauseAt;
                epoch.QuadPart += static_cast<LONGLONG>(gap * frequency.QuadPart / 1000);
                if (audio) Check(audio->client->Start());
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
            context->CopySubresourceRegion(frame.Get(), 0, Width(area) - size.Width, Height(area) - size.Height,
                0, webcam, 0, nullptr);
        }
        POINT pointer{};
        if (GetCursorPos(&pointer) && PtInRect(&area, pointer)) {
            const auto x = pointer.x - area.left, y = pointer.y - area.top;
            const RECT cross[]{{x-5,y,x+6,y+1},{x,y-5,x+1,y+6}};
            context->ClearView(target.Get(), cyan, cross, static_cast<UINT>(std::size(cross)));
        }
        if (overlay.clicked.QuadPart && Milliseconds(overlay.clicked) < 340 && PtInRect(&area, overlay.click)) {
            const auto x = overlay.click.x - area.left, y = overlay.click.y - area.top;
            const RECT mark[]{{x-12,y-12,x+13,y-9}, {x-12,y+10,x+13,y+13},
                {x-12,y-9,x-9,y+10}, {x+10,y-9,x+13,y+10}};
            context->ClearView(target.Get(), cyan, mark, static_cast<UINT>(std::size(mark)));
        }
        if (labelTarget && overlay.typed.QuadPart && Milliseconds(overlay.typed) < 900) {
            const auto label = D2D1::RectF(6, 6, float(std::min(Width(area), 206)), 36);
            labels.draw->SetTarget(labelTarget.Get());
            labels.draw->BeginDraw();
            labels.Fill(label, D2D1::ColorF(0.07f, 0.10f, 0.14f));
            labels.Label(overlay.chord, D2D1::RectF(12, 6, label.right, label.bottom));
            const auto drawn = labels.draw->EndDraw();
            labels.draw->SetTarget(nullptr);
            Check(drawn);
        }
        const auto dueIndex = static_cast<UINT64>(Milliseconds(epoch) * Rate / 1000);
        if (dueIndex > index + 2) index = dueIndex;
        encoder.Frame(frameInput.Get(), index++);
        if (audio) audio->Drain(encoder, index * AudioRate / Rate);
    }
    if (audio && !paused) Check(audio->client->Stop());
    encoder.Finish();
    if (index) output.Commit(path);
}
}
