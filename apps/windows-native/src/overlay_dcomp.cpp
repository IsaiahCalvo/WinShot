#include "chrome.hpp"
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
const auto Panel=ui::Canvas, Accent=ui::Accent, Border=ui::Ink;
constexpr const wchar_t* Labels[]{L"Copy", L"Edit", L"Save", L"Pin", L"OCR", L"Scroll", L"Record"};
constexpr Action Actions[]{Action::Copy, Action::Edit, Action::Save, Action::Pin, Action::Ocr,
    Action::Scroll, Action::Record};
constexpr LONG ButtonWidth = 61, ToolbarWidth = ButtonWidth * std::size(Actions);
enum Edge { Left = 1, Top = 2, Right = 4, Bottom = 8, Inside = 16 };

std::array<std::pair<POINT, int>, 8> Handles(RECT r) {
    const auto x = r.left + Width(r) / 2, y = r.top + Height(r) / 2;
    return {{{{r.left,r.top},Left|Top},{{x,r.top},Top},{{r.right,r.top},Right|Top},
        {{r.right,y},Right},{{r.right,r.bottom},Right|Bottom},{{x,r.bottom},Bottom},
        {{r.left,r.bottom},Left|Bottom},{{r.left,y},Left}}};
}
int DragTarget(RECT r, POINT point) {
    for (const auto& [p, edge] : Handles(r))
        if (abs(p.x - point.x) <= 9 && abs(p.y - point.y) <= 9) return edge;
    return PtInRect(&r, point) ? Inside : 0;
}
RECT DragRect(RECT r, RECT bounds, POINT delta, int edge) {
    if (edge == Inside) {
        OffsetRect(&r, std::clamp(delta.x, bounds.left-r.left, bounds.right-r.right),
            std::clamp(delta.y, bounds.top-r.top, bounds.bottom-r.bottom));
        return r;
    }
    if (edge & Left) r.left = std::clamp(r.left + delta.x, bounds.left, r.right - 1);
    if (edge & Right) r.right = std::clamp(r.right + delta.x, r.left + 1, bounds.right);
    if (edge & Top) r.top = std::clamp(r.top + delta.y, bounds.top, r.bottom - 1);
    if (edge & Bottom) r.bottom = std::clamp(r.bottom + delta.y, r.top + 1, bounds.bottom);
    return r;
}
RECT Toolbar(RECT selected, RECT monitor) {
    const LONG right = std::clamp(selected.right, monitor.left + ToolbarWidth + 8, monitor.right - 8);
    LONG top = selected.bottom + 10;
    if (top + 36 > monitor.bottom - 8) top = selected.top - 46;
    top = std::clamp(top, monitor.top + 8, monitor.bottom - 44);
    return {right - ToolbarWidth, top, right, top + 36};
}
int ToolbarHit(RECT bar, POINT p) {
    return PtInRect(&bar, p) ? int((p.x - bar.left) / ButtonWidth) : -1;
}

struct Selector {
    explicit Selector(Action action) : mode(action) {}
    Action mode;
    Selection result;
    POINT point{}, start{};
    POINT samplePoint{LONG_MIN, LONG_MIN};
    RECT selected{}, bounds{}, original{}, bar{};
    bool dragging{}, done{}, placed{}, crosshair{}, showLoupe{}, altHeld{};
    int dragEdge{}, pressed{-1};
    Desktop* desktop{};
    std::array<std::wstring, 4> color;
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
        const D2D1::ColorF shade(0,0,0,mode==Action::Color ? 0.0f : 115.f/255);
        RECT cut{};
        if (IntersectRect(&cut, &selected, &pane.bounds)) {
            const auto rect = D2D1::RectF(float(cut.left - pane.bounds.left), float(cut.top - pane.bounds.top),
                float(cut.right - pane.bounds.left), float(cut.bottom - pane.bounds.top));
            g.Fill(D2D1::RectF(0, 0, w, rect.top), shade);
            g.Fill(D2D1::RectF(0, rect.bottom, w, h), shade);
            g.Fill(D2D1::RectF(0, rect.top, rect.left, rect.bottom), shade);
            g.Fill(D2D1::RectF(rect.right, rect.top, w, rect.bottom), shade);
            g.brush->SetColor(Accent);
            g.draw->DrawRectangle(D2D1::RectF(float(selected.left - pane.bounds.left) + 0.5f,
                float(selected.top - pane.bounds.top) + 0.5f, float(selected.right - pane.bounds.left) - 0.5f,
                float(selected.bottom - pane.bounds.top) - 0.5f), g.brush.Get());
        } else {
            g.Fill(full, shade);
        }
        if (placed && mode != Action::Color) {
            for (const auto& [p, edge] : Handles(selected)) {
                const float hx = float(p.x - pane.bounds.left), hy = float(p.y - pane.bounds.top);
                g.Round({hx-5,hy-5,hx+5,hy+5},5,Accent);
                g.Round({hx-4,hy-4,hx+4,hy+4},4,Border);
            }
        }
        if (crosshair) {
            const auto rails=[&](D2D1_COLOR_F color,float thickness) {
                g.brush->SetColor(color);
                if (x>=5) g.draw->DrawLine({0,y+.5f},{x-5,y+.5f},g.brush.Get(),thickness);
                if (x+5<w) g.draw->DrawLine({x+5,y+.5f},{w,y+.5f},g.brush.Get(),thickness);
                if (y>=5) g.draw->DrawLine({x+.5f,0},{x+.5f,y-5},g.brush.Get(),thickness);
                if (y+5<h) g.draw->DrawLine({x+.5f,y+5},{x+.5f,h},g.brush.Get(),thickness);
            };
            rails(D2D1::ColorF(0,.75f),3);
            rails(D2D1::ColorF(0xFFFFFF,.8f),1);
        }
        if ((crosshair || showLoupe) && PtInRect(&pane.bounds,point) && w>=156 && h>=220) {
            const float left=std::clamp(x+144<w ? x+24 : x-144,6.0f,w-126);
            const float top=std::clamp(y+230<h ? y+52 : y-178,6.0f,h-153);
            const float sx=std::clamp(x-7,0.0f,w-15), sy=std::clamp(y-7,0.0f,h-15);
            const D2D1_RECT_F loupe{left,top,left+120,top+120}, source{sx,sy,sx+15,sy+15};
            g.Round({left-2,top-2,left+122,top+148},9,Panel);
            g.draw->DrawBitmap(pane.frozen.Get(),loupe,1,D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR,&source);
            g.brush->SetColor(D2D1::ColorF(0,.25f));
            for (int i=1;i<15;++i) {
                const float step=8*float(i);
                g.draw->DrawLine({left+step,top},{left+step,top+120},g.brush.Get());
                g.draw->DrawLine({left,top+step},{left+120,top+step},g.brush.Get());
            }
            const float mx=left+(x-sx)*8, my=top+(y-sy)*8;
            ui::Outline(g,{mx,my,mx+8,my+8},0,Accent);
            ui::Outline(g,loupe,8,Border);
            g.Label(color[0],{left+10,top+120,left+117,top+146});
        }
        if (PtInRect(&pane.bounds, point) && h > 50) {
            const auto label = D2D1::RectF(12, 12, std::min(w - 12, 490.0f), 44);
            g.Round(label, 7, Panel);
            wchar_t dimensions[96]{};
            swprintf_s(dimensions, L"   %ld × %ld px    X %ld   Y %ld", Width(selected), Height(selected),
                selected.left, selected.top);
            g.Label(mode == Action::Color ? L"   Click to sample   ·   Esc to cancel" :
                HasArea(selected) ? dimensions : L"   Drag a region   ·   Click a window   ·   Esc to cancel", label);
        }
        RECT visibleBar{};
        if (IntersectRect(&visibleBar, &bar, &pane.bounds)) {
            const float bx = float(bar.left - pane.bounds.left), by = float(bar.top - pane.bounds.top);
            g.Round({bx, by, bx + ToolbarWidth, by + 36}, 9, Panel);
            const int hovered = ToolbarHit(bar, point);
            for (int i = 0; i < int(std::size(Actions)); ++i) {
                const float x0 = bx + i * ButtonWidth;
                const D2D1_RECT_F r{x0+4, by+4, x0+ButtonWidth-4, by+32};
                g.Round(r,6,hovered == i ? ui::Accent : ui::Field);
                g.Label(Labels[i], {r.left+8, r.top, r.right+3, r.bottom});
            }
        }
        Check(g.draw->EndDraw());
        g.draw->SetTarget(nullptr);
        Check(pane.swap->Present(0, 0));
        Check(pane.compositor->Commit());
    }

    void Move(POINT position) {
        point = {std::clamp(position.x, bounds.left, bounds.right - 1),
            std::clamp(position.y, bounds.top, bounds.bottom - 1)};
        if (dragging) selected = dragEdge ? DragRect(original, bounds, {point.x-start.x, point.y-start.y}, dragEdge)
            : PixelRect(start, point);
        else if (mode == Action::Color) selected = PixelRect(point, point);
        else if (!placed) {
            selected = {};
            for (auto rect : windows) {
                if (PtInRect(&rect, point)) { selected = rect; break; }
            }
        }
        bar = {};
        if (placed && !dragging && (mode == Action::Region || mode == Action::All || mode == Action::Window)) {
            const POINT corner{selected.right-1, selected.bottom-1};
            for (const auto pane : panes) if (PtInRect(&pane->bounds, corner) &&
                Width(pane->bounds) >= ToolbarWidth + 16 && Height(pane->bounds) >= 52) {
                bar = Toolbar(selected, pane->bounds);
                break;
            }
        }
        if (desktop && (!placed || dragging) && (point.x != samplePoint.x || point.y != samplePoint.y)) {
            color = {};
            for (const auto pane : panes) if (PtInRect(&pane->bounds, point)) {
                color = ColorRows(desktop->Crop(PixelRect(point, point)));
                break;
            }
            samplePoint = point;
        }
        for (auto& pane : panes) Paint(*pane);
    }

    void Press(HWND hwnd, POINT p) {
        pressed = ToolbarHit(bar, p);
        start = p;
        original = selected;
        if (pressed < 0 && mode != Action::Color && mode != Action::Window) {
            dragEdge = placed ? DragTarget(selected, p) : 0;
            dragging = true;
            SetCapture(hwnd);
        }
        Move(p);
    }

    void Release(HWND hwnd, POINT p) {
        Move(p);
        const int hit = ToolbarHit(bar, p);
        if (pressed >= 0) {
            if (pressed == hit) Confirm(Actions[hit]);
            pressed = -1;
            return;
        }
        if (mode == Action::Color) { if (HasArea(selected)) Confirm(mode); return; }
        if (!dragging && mode != Action::Window) return;
        if (!placed && dragging && !dragEdge && abs(start.x-p.x) < 3 && abs(start.y-p.y) < 3 &&
            (mode == Action::Region || mode == Action::All) && HasArea(original)) selected = original;
        dragging = false;
        placed = HasArea(selected);
        if (GetCapture() == hwnd) ReleaseCapture();
        Move(p);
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
            if (key == 'C') Confirm(Action::Copy);
            if (key == 'T') Confirm(Action::Ocr);
            if (key == 'R') Confirm(Action::Record);
        }
        POINT moved = point;
        if (key == VK_LEFT) --moved.x;
        if (key == VK_RIGHT) ++moved.x;
        if (key == VK_UP) --moved.y;
        if (key == VK_DOWN) ++moved.y;
        if (moved.x != point.x || moved.y != point.y) {
            if (placed && !dragging) selected = DragRect(selected, bounds, {moved.x-point.x, moved.y-point.y}, Inside);
            Move(moved);
        } else if (key == VK_CONTROL) { crosshair = true; Move(point); }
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
            if (message == WM_LBUTTONDOWN) state->Press(hwnd, position);
            else if (message == WM_LBUTTONUP) state->Release(hwnd, position);
            else state->Move(position);
            return 0;
        }
        case WM_SYSKEYDOWN:
            if (wp==VK_MENU && !state->altHeld) {
                state->altHeld=true;
                state->showLoupe=!state->showLoupe;
                state->Move(state->point);
                return 0;
            }
            break;
        case WM_SYSKEYUP:
            if (wp==VK_MENU) { state->altHeld=false; return 0; }
            break;
        case WM_KEYDOWN: state->Key(wp); return 0;
        case WM_KEYUP:
            if (wp == VK_CONTROL) { state->crosshair = false; state->Move(state->point); }
            return 0;
        case WM_CAPTURECHANGED:
            if (state->dragging) {
                state->dragging = false;
                state->selected = state->original;
                state->Move(state->point);
            }
            return 0;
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
    if (state.desktop && (state.mode == Action::Window || state.mode == Action::Region || state.mode == Action::All)) {
        EnumWindows([](HWND hwnd, LPARAM data) -> BOOL {
            auto& selector = *reinterpret_cast<Selector*>(data);
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd) || hwnd == GetShellWindow() ||
                (GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_NOACTIVATE)) return TRUE;
            DWORD cloaked{};
            if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked) return TRUE;
            RECT rect{}, clipped{};
            if ((SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &rect, sizeof(rect))) ||
                GetWindowRect(hwnd, &rect)) && IntersectRect(&clipped, &rect, &selector.bounds))
                selector.windows.push_back(clipped);
            return TRUE;
        }, reinterpret_cast<LPARAM>(&state));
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
    selector.desktop = &desktop;
    selector.crosshair = GetKeyState(VK_CONTROL) < 0;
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
void TestSelectorGeometry() {
    const RECT bounds{-500,-80,1000,800}, box{-80,40,100,140};
    const auto resized = DragRect(box, bounds, {500,-300}, Left | Top);
    if (resized.left != 99 || resized.top != -80 || Width(resized) != 1) Check(E_FAIL);
    const auto moved = DragRect(box, bounds, {-500,900}, Inside);
    if (moved.left != -500 || moved.bottom != 800 || Width(moved) != Width(box) ||
        DragTarget(box, {10,40}) != Top || DragTarget(box, {0,80}) != Inside) Check(E_FAIL);
}
void TestSelectorActions() {
    const RECT monitor{-800,0,0,680}, selected{-300,526,-10,663};
    const auto bar = Toolbar(selected, monitor);
    if (bar.bottom > selected.top || bar.left < monitor.left || ToolbarHit(bar, {bar.left-1,bar.top}) != -1) Check(E_FAIL);
    for (int i = 0; i < int(std::size(Actions)); ++i)
        if (ToolbarHit(bar, {bar.left + i*ButtonWidth + 5, bar.top+8}) != i) Check(E_FAIL);
    Selector state(Action::All);
    state.selected = selected;
    state.Key('C');
    if (!state.done || state.result.action != Action::Copy || !EqualRect(&state.result.area, &selected)) Check(E_FAIL);
}
}
