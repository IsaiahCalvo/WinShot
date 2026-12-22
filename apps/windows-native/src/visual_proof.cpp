#include "graphics.hpp"

namespace ws {
Image VisualFixture(ID3D11Device* device) {
    Graphics g;
    g.Open(device);
    g.Text();
    return RenderPixels(g, device, 640, 360, [&] {
        g.draw->Clear(D2D1::ColorF(0xE4EAF1));
        g.Fill({0,0,640,44}, D2D1::ColorF(0x22354C));
        g.Label(L"Project board", {20,0,330,44});
        g.Round({28,69,612,332}, 12, D2D1::ColorF(0xF9FBFE));
        g.Round({49,96,592,144}, 6, D2D1::ColorF(0xD1EAE8));
        g.Round({49,162,283,300}, 8, D2D1::ColorF(0x23374E));
        g.Label(L"Weekly activity", {64,166,271,200});
        for (unsigned i = 0; i < 8; ++i) {
            const float x = 66 + 25 * float(i), h = 28 + float(i * 23 % 61);
            g.Round({x,282-h,x+15,282}, 3, D2D1::ColorF(i == 7 ? 0x6CE8DC : 0x688AB1));
        }
        for (unsigned i = 0; i < 4; ++i) {
            const float y = 168 + 32 * float(i);
            g.Round({307,y,572,y+22}, 4, D2D1::ColorF(0x4A6481));
            g.Label(i == 1 ? L"Internal ID  •  074162" : L"Review item", {316,y,555,y+22});
        }
    });
}
void RenderParityProof(PCWSTR directory) {
    ComPtr<ID3D11Device> gpu;
    Check(D3D11CreateDevice(nullptr,D3D_DRIVER_TYPE_HARDWARE,nullptr,D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr,0,D3D11_SDK_VERSION,&gpu,nullptr,nullptr));
    const auto save=[&](PCWSTR name,const Image& image) {
        const auto png=EncodePng(image);
        WriteLocalFile((std::wstring(directory)+L"\\"+name).c_str(),png.data(),png.size());
    };
    save(L"region-loupe.png",SelectorChromeProof(gpu.Get(),0));
    save(L"window-hover.png",SelectorChromeProof(gpu.Get(),1));
    save(L"adjustable-selection.png",SelectorChromeProof(gpu.Get(),2));
    save(L"combined-regions.png",SelectorChromeProof(gpu.Get(),3));
    save(L"editor-frame-0-4k.png",EditorFrameZeroProof(gpu.Get()));
}
void RenderVisualProof(const wchar_t* directory, bool settingsOnly) {
    ComPtr<ID3D11Device> gpu;
    Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr, 0, D3D11_SDK_VERSION, &gpu, nullptr, nullptr));
    RenderSettingsProof(gpu.Get(),directory);
    if (settingsOnly) return;
    const auto save = [&](PCWSTR name, const Image& image) {
        const auto bytes = EncodePng(image);
        const auto path = std::wstring(directory) + L"\\" + name;
        WriteLocalFile(path.c_str(), bytes.data(), bytes.size());
    };
    save(L"editor.png", EditorVisual(gpu.Get()));
    for (unsigned id : {4u,15u,19u,20u,21u,22u,23u,24u,25u,42u,43u,48u,50u,51u,57u,58u,64u}) {
        const auto file=L"editor-"+std::to_wstring(id)+L".png";
        save(file.c_str(),Round12EditorProof(gpu.Get(),id));
    }
    save(L"quick-access.png", CardVisual(gpu.Get(), false));
    save(L"quick-access-placement.png", QuickAccessPlacementProof(gpu.Get()));
    save(L"color-picker.png", CardVisual(gpu.Get(), true));
    save(L"recording-hud.png", RecorderVisual(gpu.Get()));
    save(L"settings.png", SettingsVisual(gpu.Get()));
    save(L"history.png", HistoryVisual(gpu.Get()));
}
}
