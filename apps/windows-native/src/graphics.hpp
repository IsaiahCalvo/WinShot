#pragma once
#include "native.hpp"
#include <d2d1_1.h>
#include <dwrite.h>
#include <cstring>
#include <map>

namespace ws {
struct Graphics {
    ComPtr<ID2D1DeviceContext> draw;
    ComPtr<ID2D1SolidColorBrush> brush;
    ComPtr<IDWriteFactory> text;
    ComPtr<IDWriteTextFormat> label;
    ComPtr<ID2D1StrokeStyle> iconStroke;
    using IconGeometry=std::map<size_t,std::vector<ComPtr<ID2D1PathGeometry>>>;
    std::unique_ptr<IconGeometry> iconGeometry;
    void Open(ID3D11Device* gpu) {
        ComPtr<IDXGIDevice> dxgi;
        ComPtr<ID2D1Factory1> factory;
        ComPtr<ID2D1Device> device;
        iconGeometry.reset();
        iconStroke.Reset();
        Check(gpu->QueryInterface(IID_PPV_ARGS(&dxgi)));
        Check(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, IID_PPV_ARGS(&factory)));
        Check(factory->CreateDevice(dxgi.Get(), &device));
        Check(device->CreateDeviceContext(D2D1_DEVICE_CONTEXT_OPTIONS_NONE, &draw));
        Check(draw->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1), &brush));
    }
    void Text() {
        Check(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
            reinterpret_cast<IUnknown**>(text.ReleaseAndGetAddressOf())));
        Check(text->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_NORMAL,
            DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 14, L"", &label));
        Check(label->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER));
    }
    ComPtr<ID2D1Bitmap1> Bitmap(IUnknown* resource, D2D1_BITMAP_OPTIONS options,
        D2D1_ALPHA_MODE alpha = D2D1_ALPHA_MODE_IGNORE) const {
        ComPtr<IDXGISurface> surface;
        Check(resource->QueryInterface(IID_PPV_ARGS(&surface)));
        ComPtr<ID2D1Bitmap1> bitmap;
        const D2D1_BITMAP_PROPERTIES1 props = D2D1::BitmapProperties1(options,
            D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, alpha), 96, 96);
        Check(draw->CreateBitmapFromDxgiSurface(surface.Get(), &props, &bitmap));
        return bitmap;
    }
    void Fill(D2D1_RECT_F rect, D2D1_COLOR_F color) const {
        brush->SetColor(color);
        draw->FillRectangle(rect, brush.Get());
    }
    void Round(D2D1_RECT_F rect, float radius, D2D1_COLOR_F color) const {
        brush->SetColor(color);
        draw->FillRoundedRectangle({rect, radius, radius}, brush.Get());
    }
    void Label(std::wstring_view value, D2D1_RECT_F rect, IDWriteTextFormat* format = nullptr) const {
        brush->SetColor(D2D1::ColorF(1, 1, 1));
        draw->DrawTextW(value.data(), static_cast<UINT32>(value.size()), format ? format : label.Get(),
            rect, brush.Get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }
};
// All card drawing runs serially on the owning UI thread. The target is
// detached after each RenderPixels. Editors keep independent targets and DPI.
struct UiGraphicsCache {
    ComPtr<ID3D11Device> device;
    Graphics card;
    ComPtr<ID3D11Texture2D> surface, readback;
    UINT width{},height{};
};
inline thread_local UiGraphicsCache uiGraphicsCache;
inline UiGraphicsCache& UiGraphics(ID3D11Device* preferred=nullptr) {
    auto& cache=uiGraphicsCache;
    if (!cache.device || FAILED(cache.device->GetDeviceRemovedReason())) {
        UiGraphicsCache next;
        if (preferred) next.device=preferred;
        else Check(D3D11CreateDevice(nullptr,D3D_DRIVER_TYPE_HARDWARE,nullptr,D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            nullptr,0,D3D11_SDK_VERSION,&next.device,nullptr,nullptr));
        next.card.Open(next.device.Get());
        next.card.Text();
        cache=std::move(next);
    }
    return cache;
}
inline void ReleaseUiGraphics() { uiGraphicsCache={}; }

inline ComPtr<ID2D1Bitmap1> ImageBitmap(Graphics& g, const Image& image) {
    const auto props = D2D1::BitmapProperties1(D2D1_BITMAP_OPTIONS_NONE,
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED), 96, 96);
    ComPtr<ID2D1Bitmap1> bitmap;
    Check(g.draw->CreateBitmap({image.width, image.height}, image.pixels.data(), image.width * 4, &props, &bitmap));
    return bitmap;
}
template <typename Paint>
Image RenderPixels(Graphics& g, ID3D11Device* device, UINT width, UINT height, Paint paint) {
    constexpr auto format = DXGI_FORMAT_B8G8R8A8_UNORM;
    auto& cache=uiGraphicsCache;
    const bool card=cache.device.Get()==device && cache.card.draw.Get()==g.draw.Get();
    ComPtr<ID3D11Texture2D> texture,stage;
    if (card && cache.width==width && cache.height==height && cache.surface && cache.readback) {
        texture=cache.surface;
        stage=cache.readback;
    } else {
        texture=Texture(device,width,height,format,D3D11_BIND_RENDER_TARGET);
        stage=Texture(device,width,height,format,0,D3D11_USAGE_STAGING,D3D11_CPU_ACCESS_READ);
        if (card) {
            cache.surface=texture;
            cache.readback=stage;
            cache.width=width;
            cache.height=height;
        }
    }
    auto bitmap = g.Bitmap(texture.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
    g.draw->SetTarget(bitmap.Get());
    g.draw->BeginDraw();
    try { paint(); }
    catch (...) { g.draw->EndDraw(); g.draw->SetTarget(nullptr); throw; }
    const auto result = g.draw->EndDraw();
    g.draw->SetTarget(nullptr);
    Check(result);
    Image out{width, height, std::vector<std::uint8_t>(size_t(width) * height * 4)};
    ComPtr<ID3D11DeviceContext> gpu;
    device->GetImmediateContext(&gpu);
    gpu->CopyResource(stage.Get(), texture.Get());
    D3D11_MAPPED_SUBRESOURCE mapped{};
    Check(gpu->Map(stage.Get(), 0, D3D11_MAP_READ, 0, &mapped));
    for (UINT row = 0; row < height; ++row)
        memcpy(out.pixels.data() + size_t(row) * width * 4,
            static_cast<const std::uint8_t*>(mapped.pData) + size_t(row) * mapped.RowPitch, width * 4);
    gpu->Unmap(stage.Get(), 0);
    for (size_t i = 3; i < out.pixels.size(); i += 4) out.pixels[i] = 255;
    return out;
}
Image VisualFixture(ID3D11Device* device);
Image EditorFrameZeroProof(ID3D11Device* device);
Image SelectorChromeProof(ID3D11Device* device,unsigned state);
Image EditorVisual(ID3D11Device* device);
Image Round12EditorProof(ID3D11Device* device,unsigned check);
Image CardVisual(ID3D11Device* device, bool color);
Image QuickAccessPlacementProof(ID3D11Device* device);
Image RecorderVisual(ID3D11Device* device);
Image SettingsVisual(ID3D11Device* device,unsigned page=0);
void RenderSettingsProof(ID3D11Device* device, PCWSTR directory);
Image HistoryVisual(ID3D11Device* device);
}
