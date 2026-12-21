#pragma once
#include "native.hpp"
#include <span>

namespace ws::ui {
struct RoundedPanel {
    RECT box;
    float radius;
};
struct RoundedFrame {
    Image face, shadow;
};

int ShadowMargin(UINT dpi);
bool PanelHit(POINT point, std::span<const RoundedPanel> panels);
RoundedFrame RoundFrame(const Image& content, std::span<const RoundedPanel> panels, int margin);
Image CompositeFrame(const RoundedFrame& frame, DWORD rgb);

class LayeredWindow {
public:
    LayeredWindow() = default;
    ~LayeredWindow();
    LayeredWindow(const LayeredWindow&) = delete;
    LayeredWindow& operator=(const LayeredWindow&) = delete;
    void Present(HWND window, const RoundedFrame& frame, const POINT* position = nullptr);
    void Follow(HWND window) const;
private:
    HWND shadow_{};
};

void TestCardCorners(ID3D11Device* device, PCWSTR report);
void TestHudCorners(ID3D11Device* device, PCWSTR report);
void CheckCornerFrame(const RoundedFrame& frame, std::span<const RoundedPanel> panels,
    std::span<const DWORD> colors, int margin, PCWSTR report, PCWSTR name);
}
