#include <unknwn.h>
#include <string_view>
#include "native.hpp"
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Graphics.Capture.h>
#include <winrt/Windows.Graphics.DirectX.Direct3D11.h>

namespace ws {
using namespace winrt::Windows::Graphics::Capture;
using namespace winrt::Windows::Graphics::DirectX;
struct WgcStream {
    Direct3D11CaptureFramePool pool{nullptr};
    GraphicsCaptureSession session{nullptr};
    ~WgcStream() {
        if (session) try { session.Close(); } catch (...) {}
        if (pool) try { pool.Close(); } catch (...) {}
    }
};
std::shared_ptr<WgcStream> OpenWgc(const Display& display) {
    if (!GraphicsCaptureSession::IsSupported()) Check(E_NOTIMPL);
    auto factory = winrt::get_activation_factory<GraphicsCaptureItem, IGraphicsCaptureItemInterop>();
    GraphicsCaptureItem item{nullptr};
    Check(factory->CreateForMonitor(display.monitor, winrt::guid_of<GraphicsCaptureItem>(), winrt::put_abi(item)));
    ComPtr<IDXGIDevice> dxgi;
    Check(display.device.As(&dxgi));
    winrt::com_ptr<IInspectable> inspectable;
    Check(CreateDirect3D11DeviceFromDXGIDevice(dxgi.Get(), inspectable.put()));
    auto device = inspectable.as<Direct3D11::IDirect3DDevice>();
    auto stream = std::make_shared<WgcStream>();
    stream->pool = Direct3D11CaptureFramePool::CreateFreeThreaded(device,
        DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, item.Size());
    stream->session = stream->pool.CreateCaptureSession(item);
    stream->session.IsCursorCaptureEnabled(false);
    stream->session.StartCapture();
    return stream;
}

bool PollWgc(WgcStream& stream, Display& display) {
    auto frame = stream.pool.TryGetNextFrame();
    if (!frame) return false;
    const auto size = frame.ContentSize();
    if (size.Width != Width(display.bounds) || size.Height != Height(display.bounds))
        Check(DXGI_ERROR_ACCESS_LOST);
    auto access = frame.Surface().as<::Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess>();
    ComPtr<ID3D11Texture2D> source;
    Check(access->GetInterface(IID_PPV_ARGS(&source)));
    if (!display.snapshot || !display.backend || std::string_view(display.backend) != "wgc")
        display.snapshot = Texture(display.device.Get(), size.Width, size.Height, DXGI_FORMAT_B8G8R8A8_UNORM,
            D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE);
    display.context->CopyResource(display.snapshot.Get(), source.Get());
    display.backend = "wgc";
    return true;
}

ComPtr<ID3D11Texture2D> CaptureWgc(Display& display, UINT timeout) {
    auto stream = OpenWgc(display);
    const auto start = Now();
    do {
        if (PollWgc(*stream, display)) return display.snapshot;
        Sleep(5);
    } while (Milliseconds(start) < timeout);
    Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
    return {};
}
}
