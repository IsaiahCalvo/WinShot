#include "recorder_camera.hpp"
#include <d3d11_4.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfreadwrite.h>
#include <wrl/implements.h>
#include <algorithm>
#include <mutex>

namespace ws {
namespace {
constexpr auto CameraStream = static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM);

struct CameraCallback final : Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>, IMFSourceReaderCallback> {
    std::mutex mutex;
    ComPtr<IMFSample> sample;
    HRESULT error{S_OK};
    bool pending{};
    HRESULT STDMETHODCALLTYPE OnReadSample(HRESULT result, DWORD, DWORD flags, LONGLONG, IMFSample* frame) override {
        std::lock_guard lock(mutex);
        error = result;
        if (flags & (MF_SOURCE_READERF_ERROR | MF_SOURCE_READERF_ENDOFSTREAM)) error = MF_E_SHUTDOWN;
        if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) error = MF_E_INVALIDMEDIATYPE;
        sample = frame;
        pending = false;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE OnFlush(DWORD) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE OnEvent(DWORD, IMFMediaEvent*) override { return S_OK; }
};
}

class RecorderCamera {
public:
    ComPtr<IMFMediaSource> source;
    ComPtr<IMFSourceReader> reader;
    ComPtr<CameraCallback> callback;
    ComPtr<ID3D11VideoDevice> device;
    ComPtr<ID3D11VideoContext> context;
    ComPtr<ID3D11VideoProcessorEnumerator> engine;
    ComPtr<ID3D11VideoProcessor> processor;
    ComPtr<ID3D11VideoProcessorOutputView> view;
    ComPtr<ID3D11Texture2D> output;
    bool hasImage{};

    ~RecorderCamera() {
        if (reader) reader->Flush(CameraStream);
        reader.Reset();
        if (source) source->Shutdown();
    }
    ID3D11Texture2D* Poll() {
        ComPtr<IMFSample> sample;
        bool request{};
        {
            std::lock_guard lock(callback->mutex);
            Check(callback->error);
            sample.Swap(callback->sample);
            request = !callback->pending;
            if (request) callback->pending = true;
        }
        if (request) Check(reader->ReadSample(CameraStream, 0, nullptr, nullptr, nullptr, nullptr));
        if (sample) {
            ComPtr<IMFMediaBuffer> buffer;
            ComPtr<IMFDXGIBuffer> surface;
            ComPtr<ID3D11Texture2D> input;
            UINT subresource{};
            Check(sample->GetBufferByIndex(0, &buffer));
            if (FAILED(buffer.As(&surface))) Check(MF_E_UNSUPPORTED_D3D_TYPE);
            Check(surface->GetResource(IID_PPV_ARGS(&input)));
            Check(surface->GetSubresourceIndex(&subresource));
            D3D11_TEXTURE2D_DESC texture{};
            input->GetDesc(&texture);
            D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC desc{};
            desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
            desc.Texture2D.ArraySlice = subresource / texture.MipLevels;
            desc.Texture2D.MipSlice = subresource % texture.MipLevels;
            ComPtr<ID3D11VideoProcessorInputView> from;
            Check(device->CreateVideoProcessorInputView(input.Get(), engine.Get(), &desc, &from));
            D3D11_VIDEO_PROCESSOR_STREAM stream{};
            stream.Enable = TRUE;
            stream.pInputSurface = from.Get();
            Check(context->VideoProcessorBlt(processor.Get(), view.Get(), 0, 1, &stream));
            hasImage = true;
        }
        return hasImage ? output.Get() : nullptr;
    }
};

std::shared_ptr<RecorderCamera> OpenCamera(ID3D11Device* gpu, IMFDXGIDeviceManager* manager,
    UINT maxWidth, UINT maxHeight) {
    auto camera = std::make_shared<RecorderCamera>();
    ComPtr<IMFAttributes> options;
    Check(MFCreateAttributes(&options, 1));
    Check(options->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID));
    struct Devices {
        IMFActivate** list{};
        UINT count{};
        ~Devices() {
            for (UINT i = 0; i < count; ++i) list[i]->Release();
            CoTaskMemFree(list);
        }
    } devices;
    Check(MFEnumDeviceSources(options.Get(), &devices.list, &devices.count));
    if (!devices.count) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
    Check(devices.list[0]->ActivateObject(IID_PPV_ARGS(&camera->source)));
    camera->callback = Microsoft::WRL::Make<CameraCallback>();
    if (!camera->callback) Check(E_OUTOFMEMORY);
    Check(MFCreateAttributes(options.ReleaseAndGetAddressOf(), 4));
    Check(options->SetUnknown(MF_SOURCE_READER_ASYNC_CALLBACK, camera->callback.Get()));
    Check(options->SetUnknown(MF_SOURCE_READER_D3D_MANAGER, manager));
    Check(options->SetUINT32(MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, TRUE));
    Check(options->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE));
    Check(MFCreateSourceReaderFromMediaSource(camera->source.Get(), options.Get(), &camera->reader));
    ComPtr<IMFMediaType> type;
    Check(MFCreateMediaType(&type));
    Check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
    Check(type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12));
    Check(camera->reader->SetCurrentMediaType(CameraStream, nullptr, type.Get()));
    Check(camera->reader->GetCurrentMediaType(CameraStream, type.ReleaseAndGetAddressOf()));
    UINT w{}, h{};
    Check(MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &w, &h));
    if (!w || !h) Check(E_INVALIDARG);
    const auto scale = std::min(double(maxWidth) / w, double(maxHeight) / h);
    const auto width = std::max(1u, UINT(w * scale)), height = std::max(1u, UINT(h * scale));
    ComPtr<ID3D11DeviceContext> immediate;
    gpu->GetImmediateContext(&immediate);
    Check(gpu->QueryInterface(IID_PPV_ARGS(&camera->device)));
    Check(immediate.As(&camera->context));
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC desc{D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
        {30,1}, w, h, {60,1}, width, height, D3D11_VIDEO_USAGE_PLAYBACK_NORMAL};
    Check(camera->device->CreateVideoProcessorEnumerator(&desc, &camera->engine));
    Check(camera->device->CreateVideoProcessor(camera->engine.Get(), 0, &camera->processor));
    camera->context->VideoProcessorSetStreamAutoProcessingMode(camera->processor.Get(), 0, FALSE);
    camera->output = Texture(gpu, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET);
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC output{};
    output.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    Check(camera->device->CreateVideoProcessorOutputView(camera->output.Get(), camera->engine.Get(), &output, &camera->view));
    return camera;
}

ID3D11Texture2D* PollCamera(RecorderCamera& camera) { return camera.Poll(); }

HRESULT ProbeCamera() {
    try {
        Check(MFStartup(MF_VERSION, MFSTARTUP_LITE));
        struct Foundation { ~Foundation() { MFShutdown(); } } mf;
        ComPtr<ID3D11Device> device;
        ComPtr<ID3D11DeviceContext> context;
        Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &context));
        ComPtr<ID3D11Multithread> threads;
        Check(context.As(&threads));
        threads->SetMultithreadProtected(TRUE);
        UINT token{};
        ComPtr<IMFDXGIDeviceManager> manager;
        Check(MFCreateDXGIDeviceManager(&token, &manager));
        Check(manager->ResetDevice(device.Get(), token));
        const auto camera = OpenCamera(device.Get(), manager.Get(), 320, 240);
        const auto start = Now();
        while (!PollCamera(*camera)) {
            if (Milliseconds(start) > 3000) Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
            Sleep(10);
        }
        return S_OK;
    } catch (HRESULT error) { return error; }
    catch (...) { return E_FAIL; }
}
}
