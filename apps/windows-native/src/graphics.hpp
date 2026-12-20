#pragma once
#include "native.hpp"
#include <d2d1_1.h>
#include <dwrite.h>

namespace ws {
struct Graphics {
    ComPtr<ID2D1DeviceContext> draw;
    ComPtr<ID2D1SolidColorBrush> brush;
    ComPtr<IDWriteFactory> text;
    ComPtr<IDWriteTextFormat> label;
    void Open(ID3D11Device* gpu) {
        ComPtr<IDXGIDevice> dxgi;
        ComPtr<ID2D1Factory1> factory;
        ComPtr<ID2D1Device> device;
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
    void Label(std::wstring_view value, D2D1_RECT_F rect, IDWriteTextFormat* format = nullptr) const {
        brush->SetColor(D2D1::ColorF(1, 1, 1));
        draw->DrawTextW(value.data(), static_cast<UINT32>(value.size()), format ? format : label.Get(),
            rect, brush.Get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }
};
}
