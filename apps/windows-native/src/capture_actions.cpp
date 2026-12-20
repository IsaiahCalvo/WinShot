#include "rust_core.hpp"
#include <commdlg.h>
#include <dwmapi.h>
#include <algorithm>
#include <array>
#include <utility>

namespace ws {
namespace {
constexpr wchar_t CardClass[] = L"WinShotX.Native.CaptureCard";
constexpr UINT EditId = 10, CopyId = 11, PinId = 12, SaveId = 13, ColorId = 20;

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

HWND Control(HWND parent, PCWSTR kind, PCWSTR label, DWORD style, int x, int y, int w, int h, UINT id) {
    auto control = CreateWindowExW(0, kind, label, WS_CHILD | WS_VISIBLE | style, x, y, w, h,
        parent, reinterpret_cast<HMENU>(UINT_PTR(id)), GetModuleHandleW(nullptr), nullptr);
    if (!control) Check(HRESULT_FROM_WIN32(GetLastError()));
    SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
    return control;
}

struct Card {
    Image image;
    bool color{};
    std::array<std::wstring, 4> values;
};

void PaintCard(HWND window, const Card& card) {
    PAINTSTRUCT paint{};
    const auto dc = BeginPaint(window, &paint);
    if (card.color) {
        const auto& p = card.image.pixels;
        const RECT swatch{12, 12, 326, 54};
        const auto brush = CreateSolidBrush(RGB(p[2], p[1], p[0]));
        FillRect(dc, &swatch, brush);
        DeleteObject(brush);
        FrameRect(dc, &swatch, static_cast<HBRUSH>(GetStockObject(GRAY_BRUSH)));
    } else {
        const auto& image = card.image;
        const auto scale = std::min(314.0 / image.width, 172.0 / image.height);
        const int width = std::max(1, int(image.width * scale)), height = std::max(1, int(image.height * scale));
        BITMAPINFO bitmap{};
        bitmap.bmiHeader = {sizeof(BITMAPINFOHEADER), LONG(image.width), -LONG(image.height), 1, 32, BI_RGB};
        SetStretchBltMode(dc, HALFTONE);
        StretchDIBits(dc, (338 - width) / 2, (196 - height) / 2, width, height, 0, 0,
            image.width, image.height, image.pixels.data(), &bitmap, DIB_RGB_COLORS, SRCCOPY);
    }
    EndPaint(window, &paint);
}

LRESULT CALLBACK CardProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto card = reinterpret_cast<Card*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!card) return DefWindowProcW(window, message, wp, lp);
    switch (message) {
    case WM_PAINT: PaintCard(window, *card); return 0;
    case WM_COMMAND:
        try {
            const auto id = LOWORD(wp);
            if (id == EditId) { Edit(card->image); DestroyWindow(window); }
            else if (id == CopyId) {
                if (card->color) CopyText(window, ColorAt(card->image));
                else CopyImage(window, card->image);
                DestroyWindow(window);
            } else if (id == PinId) { Pin(card->image); DestroyWindow(window); }
            else if (id == SaveId) SaveFlatImage(window, card->image);
            else if (id >= ColorId && id < ColorId + card->values.size())
                CopyText(window, card->values[id - ColorId]);
        } catch (...) {
            MessageBoxW(window, L"WinShot X could not finish this action.", L"WinShot X", MB_ICONERROR);
        }
        return 0;
    case WM_NCDESTROY:
        SetWindowLongPtrW(window, GWLP_USERDATA, 0);
        delete card;
        break;
    }
    return DefWindowProcW(window, message, wp, lp);
}

void OpenCard(Image image, bool color) {
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{0, CardProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        reinterpret_cast<HBRUSH>(COLOR_BTNFACE + 1), nullptr, CardClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    auto card = std::make_unique<Card>();
    card->image = std::move(image);
    card->color = color;
    POINT point{};
    GetCursorPos(&point);
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST), &monitor))
        Check(HRESULT_FROM_WIN32(GetLastError()));
    constexpr int width = 350, height = 268;
    auto window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, CardClass, color ? L"Screen color" : L"Quick Access",
        WS_POPUP | WS_CAPTION | WS_SYSMENU, monitor.rcWork.right - width - 14, monitor.rcWork.bottom - height - 14,
        width, height, nullptr, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    try {
        if (color) {
            card->values = ColorRows(card->image);
            for (UINT i = 0; i < card->values.size(); ++i) {
                const auto y = 62 + int(i) * 31;
                Control(window, L"EDIT", card->values[i].c_str(), ES_READONLY | ES_AUTOHSCROLL | WS_TABSTOP | WS_BORDER,
                    12, y, 240, 25, 0);
                Control(window, L"BUTTON", L"Copy", BS_PUSHBUTTON, 260, y, 66, 25, ColorId + i);
            }
            Control(window, L"BUTTON", L"Copy all", BS_PUSHBUTTON, 12, 195, 314, 28, CopyId);
        } else {
            Control(window, L"BUTTON", L"Edit", BS_PUSHBUTTON, 12, 197, 72, 29, EditId);
            Control(window, L"BUTTON", L"Copy", BS_PUSHBUTTON, 92, 197, 72, 29, CopyId);
            Control(window, L"BUTTON", L"Pin", BS_PUSHBUTTON, 172, 197, 72, 29, PinId);
            Control(window, L"BUTTON", L"Save PNG", BS_PUSHBUTTON, 252, 197, 74, 29, SaveId);
        }
    } catch (...) { DestroyWindow(window); throw; }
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

void QuickAccess(Image image) { OpenCard(std::move(image), false); }
void PresentColor(const Image& image) { OpenCard(image, true); }
void WriteLocalFile(const wchar_t* path, const std::uint8_t* data, size_t size) {
    WriteFileAtomically(path, data, size);
}

void SaveFlatImage(HWND owner, const Image& image, bool webp) {
    wchar_t path[32768] = L"WinShot X capture";
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = owner;
    dialog.lpstrFilter = webp ? L"Lossless WebP\0*.webp\0\0" : L"PNG image\0*.png\0\0";
    dialog.lpstrFile = path;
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
}
