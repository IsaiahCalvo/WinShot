#include "rust_core.hpp"
#include "graphics.hpp"
#include "settings.hpp"
#include <windowsx.h>
#include <commdlg.h>
#include <dwmapi.h>
#include <algorithm>
#include <array>
#include <utility>

namespace ws {
std::array<std::wstring, 4> ColorRows(const Image& image) {
    const auto text = ColorAt(image);
    std::array<std::wstring, 4> rows;
    size_t start{};
    for (auto& row : rows) {
        const auto end = text.find(L'\n', start);
        row = text.substr(start, end - start);
        if (end == std::wstring::npos) break;
        start = end + 1;
    }
    return rows;
}
namespace {
constexpr wchar_t CardClass[] = L"WinShotX.Native.CaptureCard";
constexpr UINT EditId = 10, CopyId = 11, PinId = 12, SaveId = 13, ColorId = 20;

HWND Control(HWND parent, PCWSTR kind, PCWSTR label, DWORD style, int x, int y, int w, int h, UINT id) {
    auto control = CreateWindowExW(0, kind, label, WS_CHILD | WS_VISIBLE | style, x, y, w, h,
        parent, reinterpret_cast<HMENU>(UINT_PTR(id)), GetModuleHandleW(nullptr), nullptr);
    if (!control) Check(HRESULT_FROM_WIN32(GetLastError()));
    SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
    return control;
}

constexpr UINT OcrId = 14, RecentId = 30;
constexpr int CardWidth = 374, CaptureHeight = 246, ColorHeight = 300;
struct CardButton { UINT id; PCWSTR text; RECT box; };
constexpr CardButton CaptureButtons[]{
    {CopyId,L"Copy",{12,200,78,234}}, {SaveId,L"Save",{83,200,149,234}},
    {EditId,L"Edit",{154,200,220,234}}, {PinId,L"Pin",{225,200,291,234}},
    {OcrId,L"OCR",{296,200,362,234}}};
std::vector<DWORD>& RecentColors() {
    static std::vector<DWORD> colors;
    return colors;
}
void AddColor(std::vector<DWORD>& colors, DWORD value) {
    std::erase(colors, value);
    colors.insert(colors.begin(), value);
    if (colors.size() > 8) colors.pop_back();
}
int CardHit(POINT p, bool color, size_t recent) {
    if (!color) {
        for (const auto& button : CaptureButtons) if (PtInRect(&button.box, p)) return button.id;
    } else {
        for (int i = 0; i < 4; ++i) {
            const RECT r{12, 106 + i*34, 362, 137 + i*34};
            if (PtInRect(&r, p)) return ColorId + i;
        }
        for (int i = 0; i < int(recent); ++i) {
            const RECT r{12+i*44,263,47+i*44,288};
            if (PtInRect(&r, p)) return RecentId + i;
        }
    }
    return 0;
}
Image PaintCardPixels(ID3D11Device* device, const Image& image, bool color, const Image& loupe,
    const std::vector<DWORD>& recent, int active) {
    Graphics g;
    g.Open(device);
    g.Text();
    auto bitmap = ImageBitmap(g, color ? loupe : image);
    return RenderPixels(g, device, CardWidth, color ? ColorHeight : CaptureHeight, [&] {
        const auto rgb = [&] {
            const auto& p = image.pixels;
            return DWORD(p[2])<<16 | DWORD(p[1])<<8 | p[0];
        };
        g.draw->Clear(D2D1::ColorF(0x121923));
        if (color) {
            g.draw->DrawBitmap(bitmap.Get(), {12,12,96,96}, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
            g.brush->SetColor(D2D1::ColorF(0xF6F9FF));
            const float step = 84.0f / loupe.width;
            const float x = 12 + (loupe.width / 2) * step, y = 12 + (loupe.height / 2) * 84.0f / loupe.height;
            g.draw->DrawRectangle({x,y,x+step,y+84.0f/loupe.height}, g.brush.Get());
            g.Round({106,12,362,96}, 8, D2D1::ColorF(rgb()));
            const auto rows = ColorRows(image);
            for (int i = 0; i < 4; ++i) {
                const float y0 = 106 + 34 * float(i);
                g.Round({12,y0,362,y0+31}, 5, D2D1::ColorF(active == int(ColorId)+i ? 0x386570 : 0x263549));
                g.Label(rows[i], {22,y0,302,y0+31});
                g.Label(L"Copy", {314,y0,358,y0+31});
            }
            g.Label(L"Recent colors", {12,240,362,262});
            for (size_t i = 0; i < recent.size(); ++i) {
                const float x0 = 12 + 44 * float(i);
                if (active == int(RecentId+i)) g.Round({x0-2,261,x0+37,290}, 5, D2D1::ColorF(0xF5FAFF));
                g.Round({x0,263,x0+35,288}, 4, D2D1::ColorF(recent[i]));
            }
        } else {
            g.Round({12,12,362,174}, 8, D2D1::ColorF(0x1D2A3A));
            const auto scale = std::min(350.0f / image.width, 162.0f / image.height);
            const auto w = image.width * scale, h = image.height * scale;
            g.draw->DrawBitmap(bitmap.Get(), {187-w/2,93-h/2,187+w/2,93+h/2});
            const auto label = std::to_wstring(image.width) + L" × " + std::to_wstring(image.height) + L" px   ·   Drag preview to share";
            g.Label(label, {12,175,362,196});
            for (const auto& button : CaptureButtons) {
                const auto r = button.box;
                g.Round({float(r.left),float(r.top),float(r.right),float(r.bottom)}, 5,
                    D2D1::ColorF(active == int(button.id) ? 0x386570 : 0x263549));
                g.Label(button.text, {float(r.left+15),float(r.top),float(r.right),float(r.bottom)});
            }
        }
    });
}

struct Card {
    Image image, loupe, surface;
    ComPtr<ID3D11Device> device;
    bool color{};
    bool dragReady{};
    POINT dragStart{};
    int active{};
    void Refresh(HWND window) {
        surface = PaintCardPixels(device.Get(), image, color, loupe, RecentColors(), active);
        InvalidateRect(window, nullptr, FALSE);
    }
    void Invoke(HWND window, int id) {
        if (id == EditId) { Edit(image); DestroyWindow(window); }
        else if (id == CopyId) { CopyImage(window, image); DestroyWindow(window); }
        else if (id == PinId) { Pin(image); DestroyWindow(window); }
        else if (id == SaveId) SaveFlatImage(window, image);
        else if (id == OcrId) {
            const auto text = Recognize(image);
            if (text.empty()) MessageBoxW(window, L"No text found in this capture.", L"WinShot X", MB_OK);
            else CopyText(window, text);
        } else if (id >= ColorId && id < ColorId+4) CopyText(window, ColorRows(image)[id-ColorId]);
        else if (id >= RecentId && size_t(id-RecentId) < RecentColors().size()) {
            const DWORD rgb = RecentColors()[id-RecentId];
            CopyText(window, ColorRows({1,1,{BYTE(rgb),BYTE(rgb>>8),BYTE(rgb>>16),255}})[0]);
        }
    }
};
LRESULT CALLBACK CardProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto card = reinterpret_cast<Card*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!card) return DefWindowProcW(window, message, wp, lp);
    try {
        switch (message) {
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            const auto dc = BeginPaint(window, &paint);
            const auto& image = card->surface;
            BITMAPINFO bitmap{};
            bitmap.bmiHeader = {sizeof(BITMAPINFOHEADER), LONG(image.width), -LONG(image.height), 1, 32, BI_RGB};
            SetDIBitsToDevice(dc, 0, 0, image.width, image.height, 0, 0, 0, image.height,
                image.pixels.data(), &bitmap, DIB_RGB_COLORS);
            EndPaint(window, &paint);
            return 0;
        }
        case WM_LBUTTONUP:
            if (card->dragReady) { card->dragReady = false; ReleaseCapture(); return 0; }
            card->Invoke(window, CardHit({GET_X_LPARAM(lp), GET_Y_LPARAM(lp)}, card->color, RecentColors().size()));
            return 0;
        case WM_LBUTTONDOWN:
            if (!card->color && GET_Y_LPARAM(lp) >= 12 && GET_Y_LPARAM(lp) < 174) {
                card->dragStart = {GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
                card->dragReady = true;
                SetCapture(window);
            }
            return 0;
        case WM_MOUSEMOVE:
            if (card->dragReady && (wp & MK_LBUTTON) &&
                (abs(GET_X_LPARAM(lp)-card->dragStart.x) >= GetSystemMetrics(SM_CXDRAG) ||
                    abs(GET_Y_LPARAM(lp)-card->dragStart.y) >= GetSystemMetrics(SM_CYDRAG))) {
                card->dragReady = false;
                ReleaseCapture();
                SYSTEMTIME time{};
                GetLocalTime(&time);
                BeginPngDrag(card->image,CaptureFilename(Settings().name,L"capture",L".png",time));
            }
            return 0;
        case WM_CAPTURECHANGED:
            card->dragReady = false;
            return 0;
        case WM_KEYDOWN:
            if (wp == VK_ESCAPE) DestroyWindow(window);
            else if (wp == VK_RETURN && card->active) card->Invoke(window, card->active);
            else if (wp == VK_TAB || wp == VK_LEFT || wp == VK_RIGHT) {
                std::vector<int> ids;
                if (card->color) {
                    for (int i = 0; i < 4; ++i) ids.push_back(ColorId+i);
                    for (int i = 0; i < int(RecentColors().size()); ++i) ids.push_back(RecentId+i);
                } else for (const auto& button : CaptureButtons) ids.push_back(button.id);
                auto it = std::find(ids.begin(), ids.end(), card->active);
                const bool reverse = wp == VK_LEFT || (wp == VK_TAB && GetKeyState(VK_SHIFT) < 0);
                const int index = it == ids.end() ? (reverse ? int(ids.size())-1 : 0) :
                    (int(it-ids.begin()) + int(ids.size()) + (reverse ? -1 : 1)) % int(ids.size());
                card->active = ids[index];
                card->Refresh(window);
            }
            return 0;
        case WM_NCDESTROY:
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            delete card;
            break;
        }
    } catch (...) {
        MessageBoxW(window, L"WinShot X could not finish this action.", L"WinShot X", MB_ICONERROR);
    }
    return DefWindowProcW(window, message, wp, lp);
}

void OpenCard(Image image, Image loupe = {}) {
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{0, CardProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW), nullptr, nullptr, CardClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    auto card = std::make_unique<Card>();
    card->image = std::move(image);
    card->loupe = std::move(loupe);
    card->color = card->loupe.width != 0;
    if (card->color) {
        const auto& p = card->image.pixels;
        AddColor(RecentColors(), DWORD(p[2])<<16 | DWORD(p[1])<<8 | p[0]);
    }
    Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr, 0, D3D11_SDK_VERSION, &card->device, nullptr, nullptr));
    POINT point{};
    GetCursorPos(&point);
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST), &monitor))
        Check(HRESULT_FROM_WIN32(GetLastError()));
    const DWORD style = WS_POPUP | WS_CAPTION | WS_SYSMENU;
    const DWORD extended = WS_EX_TOOLWINDOW | WS_EX_TOPMOST;
    RECT size{0,0,CardWidth,card->color ? ColorHeight : CaptureHeight};
    AdjustWindowRectExForDpi(&size, style, FALSE, extended, GetDpiForSystem());
    auto window = CreateWindowExW(extended, CardClass, card->color ? L"Screen color" : L"Quick Access", style,
        monitor.rcWork.right - Width(size) - 16, monitor.rcWork.bottom - Height(size) - 16,
        Width(size), Height(size), nullptr, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    const BOOL dark = TRUE;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));
    try { card->Refresh(window); }
    catch (...) { DestroyWindow(window); throw; }
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(card.release()));
    ShowWindow(window, SW_SHOWNOACTIVATE);
}
void WriteFileAtomically(const wchar_t* path, const std::uint8_t* data, size_t size) {
    GUID id{};
    Check(CoCreateGuid(&id));
    wchar_t nonce[39]{};
    if (!StringFromGUID2(id, nonce, static_cast<int>(std::size(nonce)))) Check(E_FAIL);
    struct TemporaryFile {
        std::wstring path;
        bool owned{};
        ~TemporaryFile() { if (owned) DeleteFileW(path.c_str()); }
    } temporary{std::wstring(path) + nonce + L".tmp"};
    {
        Handle handle(CreateFileW(temporary.path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
        if (!handle) Check(HRESULT_FROM_WIN32(GetLastError()));
        temporary.owned = true;
        while (size) {
            const DWORD batch = static_cast<DWORD>(std::min(size, size_t(MAXDWORD)));
            DWORD written{};
            if (!WriteFile(handle.value, data, batch, &written, nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
            if (!written) Check(E_FAIL);
            size -= written;
            data += written;
        }
        if (!FlushFileBuffers(handle.value)) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    if (!MoveFileExW(temporary.path.c_str(), path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
        Check(HRESULT_FROM_WIN32(GetLastError()));
    temporary.owned = false;
}

#ifdef WINSHOT_USE_RUST_CORE
struct ScrollWindow {
    HWND window{};
    unsigned command{};
    ~ScrollWindow() { if (window) DestroyWindow(window); }
};
LRESULT CALLBACK ScrollProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_NCCREATE) {
        const auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto state = reinterpret_cast<ScrollWindow*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (state && (message == WM_COMMAND || message == WM_CLOSE)) {
        state->command = message == WM_CLOSE ? 3 : LOWORD(wp);
        return 0;
    }
    return DefWindowProcW(window, message, wp, lp);
}
#endif
}

void QuickAccess(Image image) { OpenCard(std::move(image)); }
void PresentColor(Image image, Image loupe) { OpenCard(std::move(image), std::move(loupe)); }
void WriteLocalFile(const wchar_t* path, const std::uint8_t* data, size_t size) {
    WriteFileAtomically(path, data, size);
}

void SaveFlatImage(HWND owner, const Image& image, bool webp) {
    wchar_t path[32768]{};
    SYSTEMTIME time{};
    GetLocalTime(&time);
    const auto name = CaptureFilename(Settings().name,L"capture",webp ? L".webp" : L".png",time);
    wcscpy_s(path,name.c_str());
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = owner;
    dialog.lpstrFilter = webp ? L"Lossless WebP\0*.webp\0\0" : L"PNG image\0*.png\0\0";
    dialog.lpstrFile = path;
    dialog.lpstrInitialDir = Settings().folder.empty() ? nullptr : Settings().folder.c_str();
    dialog.nMaxFile = static_cast<DWORD>(std::size(path));
    dialog.lpstrDefExt = webp ? L"webp" : L"png";
    dialog.Flags = OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
#ifdef WINSHOT_USE_RUST_CORE
    if (webp) {
        CoreBuffer encoded;
        if (winshot_pixels_encode(CoreImage(image), WINSHOT_LOSSLESS_WEBP, &encoded.value) != WINSHOT_OK) Check(E_FAIL);
        WriteFileAtomically(path, encoded.value.data, encoded.value.len);
        RememberLocalFile(path);
        return;
    }
#endif
    if (webp) Check(E_NOTIMPL);
    const auto png = EncodePng(image);
    WriteFileAtomically(path, png.data(), png.size());
    RememberLocalFile(path);
}

void CaptureScroll(Desktop& desktop, HWND owner, RECT area) {
#ifdef WINSHOT_USE_RUST_CORE
    struct Stitcher {
        winshot_scroll_handle* value{};
        ~Stitcher() { winshot_scroll_free(value); }
    } stitcher;
    if (winshot_scroll_begin(CoreImage(desktop.Crop(area)), WINSHOT_VERTICAL, 128u * 1024 * 1024, &stitcher.value) != WINSHOT_OK)
        Check(E_FAIL);
    const auto instance = GetModuleHandleW(nullptr);
    constexpr auto name = L"WinShotX.Native.Scroll";
    const WNDCLASSW cls{0, ScrollProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        reinterpret_cast<HBRUSH>(COLOR_BTNFACE + 1), nullptr, name};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    ScrollWindow state;
    state.window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, name, L"Scrolling capture", WS_POPUP | WS_CAPTION | WS_SYSMENU,
        area.left, area.top, 416, 130, owner, nullptr, instance, &state);
    if (!state.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto status = Control(state.window, L"STATIC", L"Scroll down, leaving some of the last frame visible.", SS_LEFT,
        12, 10, 386, 32, 0);
    Control(state.window, L"BUTTON", L"Add frame", BS_PUSHBUTTON, 12, 50, 117, 29, 1);
    Control(state.window, L"BUTTON", L"Finish", BS_PUSHBUTTON, 137, 50, 117, 29, 2);
    Control(state.window, L"BUTTON", L"Cancel", BS_PUSHBUTTON, 262, 50, 117, 29, 3);
    ShowWindow(state.window, SW_SHOWNOACTIVATE);
    unsigned added = 1;
    MSG message{};
    int received{};
    while ((received = GetMessageW(&message, nullptr, 0, 0)) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
        switch (std::exchange(state.command, 0)) {
        case 1: {
            ShowWindow(state.window, SW_HIDE);
            int32_t offset{};
            int result{};
            try {
                Check(DwmFlush());
                for (auto& display : desktop.displays) {
                    RECT part{};
                    if (IntersectRect(&part, &display.bounds, &area)) desktop.Refresh(display, 180, true);
                }
                result = winshot_scroll_feed(stitcher.value, CoreImage(desktop.Crop(area)), &offset);
            } catch (...) { ShowWindow(state.window, SW_SHOWNOACTIVATE); throw; }
            ShowWindow(state.window, SW_SHOWNOACTIVATE);
            if (result == WINSHOT_OK && offset > 0) {
                ++added;
                SetWindowTextW(status, (std::to_wstring(added) + L" frames added.").c_str());
            } else {
                SetWindowTextW(status, result == WINSHOT_LIMIT ? L"Capture limit reached. Click Finish." :
                    L"No new overlap found. Scroll a smaller amount and try again.");
            }
            break;
        }
        case 2: {
            struct Raster { winshot_raster value{}; ~Raster() { winshot_buffer_free(value.buffer); } } raster;
            if (winshot_scroll_finish(std::exchange(stitcher.value, nullptr), &raster.value) != WINSHOT_OK) Check(E_FAIL);
            const auto& out = raster.value;
            if (out.stride != out.width * 4ull) Check(E_FAIL);
            QuickAccess({out.width, out.height, {out.buffer.data, out.buffer.data + out.buffer.len}});
            return;
        }
        case 3: return;
        }
    }
    if (received == 0) PostQuitMessage(static_cast<int>(message.wParam));
#else
    (void)desktop;
    (void)area;
    MessageBoxW(owner, L"Scrolling capture requires the WinShot core build.", L"WinShot X", MB_ICONINFORMATION);
#endif
}

void TestCaptureActions() {
    const auto rows = ColorRows({1, 1, {0, 0, 255, 255}});
    if (rows[0] != L"#FF0000" || rows[1] != L"RGB(255, 0, 0)" ||
        rows[2] != L"HSL(0.0, 100.0%, 50.0%)" || rows[3] != L"CMYK(0.0%, 100.0%, 100.0%, 0.0%)") Check(E_FAIL);
}
void TestCardLayout() {
    if (CardHit({22,212}, false, 0) != CopyId || CardHit({330,215}, false, 0) != OcrId ||
        CardHit({24,147}, true, 0) != ColorId+1 || CardHit({71,271}, true, 1) ||
        CardHit({71,271}, true, 2) != RecentId+1) Check(E_FAIL);
    std::vector<DWORD> colors;
    for (DWORD i = 0; i < 10; ++i) AddColor(colors, i);
    AddColor(colors, 5);
    if (colors.size() != 8 || colors.front() != 5 || std::count(colors.begin(), colors.end(), DWORD(5)) != 1) Check(E_FAIL);
}
Image CardVisual(ID3D11Device* device, bool color) {
    auto image = VisualFixture(device);
    if (!color) return PaintCardPixels(device, image, false, {}, {}, EditId);
    Image sample{1,1,{220,232,108,255}};
    Image loupe{16,16,std::vector<BYTE>(16*16*4)};
    for (unsigned i = 0; i < 256; ++i) {
        const auto offset = size_t(i) * 4;
        const auto* source = i % 16 < 8 ? image.pixels.data() + (size_t((i/16)*8+85)*640+270)*4
            : sample.pixels.data();
        std::copy_n(source, 4, loupe.pixels.data()+offset);
    }
    return PaintCardPixels(device, sample, true, loupe, {0x6CE8DC,0x4A6481,0xD1EAE8,0x22354C}, ColorId);
}
}
