#include "graphics.hpp"
#include <dcomp.h>
#include <dwmapi.h>
#include <windowsx.h>
#include <algorithm>

namespace ws {
namespace {
constexpr wchar_t ClassName[] = L"WinShotX.Native.Selector";
struct Pane {
    HWND window{};
    RECT bounds{};
    Graphics graphics;
    ComPtr<IDXGISwapChain1> swap;
    ComPtr<IDCompositionDevice> compositor;
    ComPtr<IDCompositionTarget> target;
    ComPtr<IDCompositionVisual> visual;
    ComPtr<ID2D1Bitmap1> frozen;
    ComPtr<ID3D11Texture2D> frozenTexture;
    ComPtr<ID2D1Bitmap1> backing;
    ~Pane() { if (window) DestroyWindow(window); }
};
}
struct CompositionCache {
    std::vector<std::unique_ptr<Pane>> panes;
};
namespace {

RECT PixelRect(POINT a, POINT b) {
    return {std::min(a.x, b.x), std::min(a.y, b.y), std::max(a.x, b.x) + 1, std::max(a.y, b.y) + 1};
}
bool HasArea(RECT rect) { return Width(rect) > 0 && Height(rect) > 0; }

struct Selector {
    explicit Selector(Action action) : mode(action) {}
    Action mode;
    Selection result;
    POINT point{}, start{};
    RECT selected{}, bounds{};
    bool dragging{}, done{};
    HRESULT failure{S_OK};
    std::vector<RECT> windows;
    std::vector<Pane*> panes;

    ~Selector() {
        for (auto pane : panes) {
            SetWindowLongPtrW(pane->window, GWLP_USERDATA, 0);
            if (IsWindowVisible(pane->window)) ShowWindow(pane->window, SW_HIDE);
        }
    }

    void Paint(Pane& pane) {
        auto& g = pane.graphics;
        const auto w = static_cast<float>(Width(pane.bounds)), h = static_cast<float>(Height(pane.bounds));
        const auto x = static_cast<float>(point.x - pane.bounds.left), y = static_cast<float>(point.y - pane.bounds.top);
        g.draw->SetTarget(pane.backing.Get());
        g.draw->BeginDraw();
        g.draw->Clear(D2D1::ColorF(0, 0, 0, 1));
        const auto full = D2D1::RectF(0, 0, w, h);
        g.draw->DrawBitmap(pane.frozen.Get(), full, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
        const D2D1::ColorF shade(0.025f, 0.04f, 0.06f, 0.55f);
        RECT cut{};
        if (IntersectRect(&cut, &selected, &pane.bounds)) {
            const auto rect = D2D1::RectF(float(cut.left - pane.bounds.left), float(cut.top - pane.bounds.top),
                float(cut.right - pane.bounds.left), float(cut.bottom - pane.bounds.top));
            g.Fill(D2D1::RectF(0, 0, w, rect.top), shade);
            g.Fill(D2D1::RectF(0, rect.bottom, w, h), shade);
            g.Fill(D2D1::RectF(0, rect.top, rect.left, rect.bottom), shade);
            g.Fill(D2D1::RectF(rect.right, rect.top, w, rect.bottom), shade);
            g.brush->SetColor(D2D1::ColorF(0.24f, 0.84f, 1));
            g.draw->DrawRectangle(D2D1::RectF(float(selected.left - pane.bounds.left) + 0.5f,
                float(selected.top - pane.bounds.top) + 0.5f, float(selected.right - pane.bounds.left) - 0.5f,
                float(selected.bottom - pane.bounds.top) - 0.5f), g.brush.Get());
        } else {
            g.Fill(full, shade);
        }
        if (GetKeyState(VK_CONTROL) < 0) {
            g.brush->SetColor(D2D1::ColorF(1, 1, 1, 0.8f));
            g.draw->DrawLine({x + 0.5f, 0}, {x + 0.5f, h}, g.brush.Get());
            g.draw->DrawLine({0, y + 0.5f}, {w, y + 0.5f}, g.brush.Get());
        }
        if (PtInRect(&pane.bounds, point) && w >= 125 && h >= 105) {
            const float left = x + 115 < w ? x + 18 : std::max(0.0f, x - 114);
            const float top = y + 115 < h ? y + 18 : std::max(0.0f, y - 114);
            const float sx = std::clamp(x - 8, 0.0f, w - 17);
            const float sy = std::clamp(y - 8, 0.0f, h - 17);
            const auto loupe = D2D1::RectF(left, top, left + 85, top + 85);
            g.Fill(D2D1::RectF(left - 2, top - 2, left + 87, top + 87), D2D1::ColorF(0.08f, 0.12f, 0.17f));
            const auto source = D2D1::RectF(sx, sy, sx + 17, sy + 17);
            g.draw->DrawBitmap(pane.frozen.Get(), loupe, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR, &source);
            g.brush->SetColor(D2D1::ColorF(0.24f, 0.84f, 1));
            const float markerX = left + (x - sx) * 5, markerY = top + (y - sy) * 5;
            g.draw->DrawRectangle({markerX, markerY, markerX + 5, markerY + 5}, g.brush.Get());
        }
        if (PtInRect(&pane.bounds, point) && h > 50) {
            const auto label = D2D1::RectF(12, 12, std::min(w - 12, 490.0f), 44);
            g.Fill(label, D2D1::ColorF(0.04f, 0.07f, 0.11f, 0.96f));
            g.Label(mode == Action::All ? L"  Enter Quick Access    C Copy    T Text    R Record    Esc Cancel" :
                mode == Action::Color ? L"  Click to pick color    Esc Cancel" :
                mode == Action::Window ? L"  Click a window    Esc Cancel" :
                L"  Drag to select    Arrows Move    Enter Confirm    Esc Cancel", label);
        }
        Check(g.draw->EndDraw());
        g.draw->SetTarget(nullptr);
        Check(pane.swap->Present(0, 0));
        Check(pane.compositor->Commit());
    }

    void Move(POINT position) {
        point = {std::clamp(position.x, bounds.left, bounds.right - 1),
            std::clamp(position.y, bounds.top, bounds.bottom - 1)};
        if (dragging) selected = PixelRect(start, point);
        else if (mode == Action::Window) {
            selected = {};
            for (auto rect : windows) {
                if (PtInRect(&rect, point)) { selected = rect; break; }
            }
        } else if (mode == Action::Color) selected = PixelRect(point, point);
        for (auto& pane : panes) Paint(*pane);
    }

    void Confirm(Action action) {
        if (!HasArea(selected)) return;
        result = {selected, action};
        done = true;
    }

    void Key(WPARAM key) {
        if (key == VK_ESCAPE) { done = true; return; }
        if (key == VK_RETURN) { Confirm(mode == Action::All ? Action::Region : mode); return; }
        if (mode == Action::All) {
            if (key == 'C') Confirm(Action::Fullscreen);
            if (key == 'T') Confirm(Action::Ocr);
            if (key == 'R') Confirm(Action::Record);
        }
        POINT moved = point;
        if (key == VK_LEFT) --moved.x;
        if (key == VK_RIGHT) ++moved.x;
        if (key == VK_UP) --moved.y;
        if (key == VK_DOWN) ++moved.y;
        if (moved.x != point.x || moved.y != point.y) {
            if (HasArea(selected) && !dragging && mode != Action::Window && mode != Action::Color) {
                const LONG dx = std::clamp(moved.x - point.x, bounds.left - selected.left, bounds.right - selected.right);
                const LONG dy = std::clamp(moved.y - point.y, bounds.top - selected.top, bounds.bottom - selected.bottom);
                OffsetRect(&selected, dx, dy);
            }
            Move(moved);
        } else if (key == VK_CONTROL) Move(point);
    }
};

LRESULT CALLBACK WindowProc(HWND hwnd, UINT message, WPARAM wp, LPARAM lp) {
    auto state = reinterpret_cast<Selector*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    if (!state || state->done) return DefWindowProcW(hwnd, message, wp, lp);
    try {
        switch (message) {
        case WM_LBUTTONDOWN:
        case WM_LBUTTONUP:
        case WM_MOUSEMOVE: {
            POINT position{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
            ClientToScreen(hwnd, &position);
            if (message == WM_LBUTTONDOWN && state->mode != Action::Window && state->mode != Action::Color) {
                state->start = position;
                state->dragging = true;
                SetCapture(hwnd);
            }
            state->Move(position);
            if (message == WM_LBUTTONUP) {
                state->dragging = false;
                if (GetCapture() == hwnd) ReleaseCapture();
                if (state->mode == Action::Window || state->mode == Action::Color) state->Confirm(state->mode);
            }
            return 0;
        }
        case WM_KEYDOWN: state->Key(wp); return 0;
        case WM_KEYUP: if (wp == VK_CONTROL) state->Move(state->point); return 0;
        case WM_CLOSE: state->done = true; return 0;
        case WM_ERASEBKGND: return 1;
        }
    } catch (HRESULT hr) { state->failure = hr; state->done = true; }
    catch (...) { state->failure = E_FAIL; state->done = true; }
    return DefWindowProcW(hwnd, message, wp, lp);
}

std::unique_ptr<Pane> CreatePane(Selector& state, Display& display) {
    auto result = std::make_unique<Pane>();
    auto& pane = *result;
    pane.bounds = display.bounds;
    const auto w = Width(pane.bounds), h = Height(pane.bounds);
    pane.window = CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP | WS_EX_TOOLWINDOW | WS_EX_TOPMOST, ClassName, L"",
        WS_POPUP, pane.bounds.left, pane.bounds.top, w, h, nullptr, nullptr, GetModuleHandleW(nullptr), &state);
    if (!pane.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    ComPtr<IDXGIDevice> dxgi;
    ComPtr<IDXGIAdapter> adapter;
    ComPtr<IDXGIFactory2> factory;
    Check(display.device.As(&dxgi));
    Check(dxgi->GetAdapter(&adapter));
    Check(adapter->GetParent(IID_PPV_ARGS(&factory)));
    DXGI_SWAP_CHAIN_DESC1 desc{};
    desc.Width = w;
    desc.Height = h;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_STRETCH;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
    Check(factory->CreateSwapChainForComposition(display.device.Get(), &desc, nullptr, &pane.swap));
    Check(DCompositionCreateDevice(dxgi.Get(), IID_PPV_ARGS(&pane.compositor)));
    Check(pane.compositor->CreateTargetForHwnd(pane.window, TRUE, &pane.target));
    Check(pane.compositor->CreateVisual(&pane.visual));
    Check(pane.visual->SetContent(pane.swap.Get()));
    Check(pane.target->SetRoot(pane.visual.Get()));
    pane.graphics.Open(display.device.Get());
    pane.graphics.Text();
    ComPtr<IDXGISurface> surface;
    Check(pane.swap->GetBuffer(0, IID_PPV_ARGS(&surface)));
    pane.backing = pane.graphics.Bitmap(surface.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW,
        D2D1_ALPHA_MODE_PREMULTIPLIED);
    return result;
}

void Open(Selector& state, Desktop& desktop) {
    const WNDCLASSW cls{0, WindowProc, 0, 0, GetModuleHandleW(nullptr), nullptr,
        LoadCursorW(nullptr, IDC_CROSS), nullptr, nullptr, ClassName};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    state.bounds = desktop.bounds;
    GetCursorPos(&state.point);
    if (state.mode == Action::Window) {
        for (auto hwnd = GetTopWindow(nullptr); hwnd; hwnd = GetWindow(hwnd, GW_HWNDNEXT)) {
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd) || hwnd == GetShellWindow()) continue;
            DWORD cloaked{};
            if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked) continue;
            RECT rect{};
            if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &rect, sizeof(rect))) && HasArea(rect))
                state.windows.push_back(rect);
        }
    }
    if (!desktop.composition) {
        auto cache = std::make_shared<CompositionCache>();
        for (auto& display : desktop.displays) cache->panes.push_back(CreatePane(state, display));
        desktop.composition = std::move(cache);
    }
    state.panes.reserve(desktop.displays.size());
    for (size_t i = 0; i < desktop.displays.size(); ++i) {
        const auto& display = desktop.displays[i];
        auto& pane = *desktop.composition->panes[i];
        if (pane.frozenTexture.Get() != display.snapshot.Get()) {
            pane.frozen = pane.graphics.Bitmap(display.snapshot.Get(), D2D1_BITMAP_OPTIONS_NONE);
            pane.frozenTexture = display.snapshot;
        }
        SetWindowLongPtrW(pane.window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&state));
        state.panes.push_back(&pane);
    }
    state.Move(state.point);
}
}

double TestOverlay(Desktop& desktop) {
    const auto start = Now();
    Selector selector(Action::Region);
    Open(selector, desktop);
    for (auto& pane : selector.panes) Check(pane->compositor->WaitForCommitCompletion());
    return Milliseconds(start);
}

Selection Select(Desktop& desktop, Action mode) {
    Selector selector(mode);
    Open(selector, desktop);
    HWND active{};
    for (auto& pane : selector.panes) {
        ShowWindow(pane->window, SW_SHOWNA);
        if (PtInRect(&pane->bounds, selector.point)) active = pane->window;
    }
    if (!active && !selector.panes.empty()) active = selector.panes.front()->window;
    if (active) SetForegroundWindow(active);
    MSG message{};
    while (!selector.done) {
        const int received = GetMessageW(&message, nullptr, 0, 0);
        if (received <= 0) {
            if (!received) PostQuitMessage(static_cast<int>(message.wParam));
            break;
        }
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    Check(selector.failure);
    return selector.result;
}
}
