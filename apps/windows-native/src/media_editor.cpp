#include "media_files.hpp"
#include <commdlg.h>
#include <algorithm>
#include <climits>
#include <cwchar>

namespace ws {
namespace {
enum : UINT { Start = 1, End, Save, FramePng, Audio, PingPong, WidthInput, HeightInput, FpsInput, LoopsInput };
constexpr auto MediaClass = L"WinShotX.Native.MediaEditor";
struct MediaWindow {
    std::wstring path;
    std::unique_ptr<GifFile> gif;
    VideoInfo video;
    HWND window{}, slider{}, status{};
    Image preview;
    int cursor{}, first{}, last{}, max{};
    LONGLONG Time(int position) const {
        if (position == max) return video.duration;
        return LONGLONG(position) * MediaSecond / 1000;
    }
    void Read() {
        preview = gif ? gif->Frame(cursor) : VideoFrame(path.c_str(), Time(cursor));
        wchar_t text[180]{};
        if (gif) swprintf_s(text, L"Frame %d of %d    Trim %d–%d", cursor + 1, max + 1, first + 1, last + 1);
        else swprintf_s(text, L"%.3f s    Trim %.3f–%.3f s    Source %u × %u at %.2f fps%s",
            Time(cursor) / double(MediaSecond), Time(first) / double(MediaSecond), Time(last) / double(MediaSecond),
            video.width, video.height, double(video.fps) / video.denominator, video.audio ? L" + audio" : L"");
        SetWindowTextW(status, text);
        InvalidateRect(window, nullptr, FALSE);
    }
};

HWND Control(HWND owner, const wchar_t* kind, const wchar_t* text, DWORD style,
    int x, int y, int w, int h, UINT id = 0) {
    const auto child = CreateWindowExW(0, kind, text, WS_CHILD | WS_VISIBLE | style, x, y, w, h, owner,
        reinterpret_cast<HMENU>(UINT_PTR(id)), GetModuleHandleW(nullptr), nullptr);
    if (!child) Check(HRESULT_FROM_WIN32(GetLastError()));
    SendMessageW(child, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
    return child;
}

void Paint(MediaWindow& editor, HDC dc) {
    RECT client{};
    GetClientRect(editor.window, &client);
    RECT area{12, 112, client.right - 12, client.bottom - 12};
    if (Width(area) <= 0 || Height(area) <= 0) return;
    FillRect(dc, &area, GetSysColorBrush(COLOR_3DSHADOW));
    const auto& image = editor.preview;
    if (!image.width || !image.height) return;
    const auto scale = std::min(double(Width(area)) / image.width, double(Height(area)) / image.height);
    const auto w = int(scale * image.width), h = int(scale * image.height);
    BITMAPINFO info{};
    info.bmiHeader = {sizeof(BITMAPINFOHEADER), LONG(image.width), -LONG(image.height), 1, 32, BI_RGB};
    SetStretchBltMode(dc, HALFTONE);
    StretchDIBits(dc, area.left + (Width(area) - w) / 2, area.top + (Height(area) - h) / 2,
        w, h, 0, 0, image.width, image.height, image.pixels.data(), &info, DIB_RGB_COLORS, SRCCOPY);
}

void Export(MediaWindow& editor) {
    const auto window = editor.window;
    BOOL valid{};
    const auto fps = GetDlgItemInt(window, FpsInput, &valid, FALSE);
    if (!valid || !fps || fps > (editor.gif ? 100u : 60u)) {
        MessageBoxW(window, L"Enter a valid output frame rate.", L"WinShot X", MB_ICONINFORMATION);
        return;
    }
    UINT w{}, h{}, repeats{};
    if (editor.gif) {
        repeats = GetDlgItemInt(window, LoopsInput, &valid, FALSE);
        if (!valid || repeats > USHRT_MAX || editor.first > editor.last) Check(E_INVALIDARG);
    } else {
        w = GetDlgItemInt(window, WidthInput, &valid, FALSE);
        if (!valid) Check(E_INVALIDARG);
        h = GetDlgItemInt(window, HeightInput, &valid, FALSE);
        if (!valid || w < 16 || h < 16 || w > 3840 || h > 2160 || (w & 1) || (h & 1) ||
            editor.first >= editor.last) {
            MessageBoxW(window, L"Choose a trim range and even dimensions from 16 × 16 through 3840 × 2160.",
                L"WinShot X", MB_ICONINFORMATION);
            return;
        }
    }
    std::wstring file(32768, L'\0');
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = window;
    dialog.lpstrFilter = editor.gif ? L"Animated GIF\0*.gif\0\0" : L"MP4 video\0*.mp4\0\0";
    dialog.lpstrDefExt = editor.gif ? L"gif" : L"mp4";
    dialog.lpstrFile = file.data();
    dialog.nMaxFile = static_cast<DWORD>(file.size());
    dialog.Flags = OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
    file.resize(wcslen(file.c_str()));
    SetWindowTextW(editor.status, L"Exporting…");
    UpdateWindow(editor.status);
    const auto old = SetCursor(LoadCursorW(nullptr, IDC_WAIT));
    struct Cursor { HCURSOR value; ~Cursor() { SetCursor(value); } } cursor{old};
    if (editor.gif) editor.gif->Save(file.c_str(), editor.first, editor.last, fps,
        IsDlgButtonChecked(window, PingPong) == BST_CHECKED, repeats);
    else SaveVideo(editor.path.c_str(), file.c_str(), editor.Time(editor.first), editor.Time(editor.last), w, h, fps,
        IsDlgButtonChecked(window, Audio) == BST_CHECKED);
    RememberLocalFile(file);
    SetWindowTextW(editor.status, L"Export saved.");
}

LRESULT CALLBACK MediaProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto editor = reinterpret_cast<MediaWindow*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!editor) return DefWindowProcW(window, message, wp, lp);
    try {
        switch (message) {
        case WM_COMMAND:
            switch (LOWORD(wp)) {
            case Start: editor->first = editor->cursor; editor->last = std::max(editor->first, editor->last); editor->Read(); break;
            case End: editor->last = editor->cursor; editor->first = std::min(editor->first, editor->last); editor->Read(); break;
            case Save: Export(*editor); break;
            case FramePng: SaveFlatImage(window, editor->preview); break;
            }
            return 0;
        case WM_HSCROLL:
            if (reinterpret_cast<HWND>(lp) == editor->slider) {
                auto position = editor->cursor;
                const auto increment = editor->gif ? 1 : std::max(1, int(1000.0 * editor->video.denominator / editor->video.fps));
                switch (LOWORD(wp)) {
                case SB_LINELEFT: position -= increment; break;
                case SB_LINERIGHT: position += increment; break;
                case SB_PAGELEFT: position -= std::max(1, editor->max / 10); break;
                case SB_PAGERIGHT: position += std::max(1, editor->max / 10); break;
                case SB_LEFT: position = 0; break;
                case SB_RIGHT: position = editor->max; break;
                case SB_THUMBTRACK:
                    // Preview on release so decoding doesn't block the scrollbar drag.
                    return 0;
                case SB_THUMBPOSITION: {
                    SCROLLINFO info{sizeof(info), SIF_TRACKPOS};
                    GetScrollInfo(editor->slider, SB_CTL, &info);
                    position = info.nTrackPos;
                    break;
                }
                }
                position = std::clamp(position, 0, editor->max);
                SetScrollPos(editor->slider, SB_CTL, position, TRUE);
                if (editor->cursor != position) { editor->cursor = position; editor->Read(); }
            }
            return 0;
        case WM_SIZE:
            MoveWindow(editor->slider, 12, 78, std::max(1, int(LOWORD(lp)) - 24), 18, TRUE);
            return 0;
        case WM_GETMINMAXINFO:
            reinterpret_cast<MINMAXINFO*>(lp)->ptMinTrackSize = {650, 370};
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            auto dc = BeginPaint(window, &paint);
            Paint(*editor, dc);
            EndPaint(window, &paint);
            return 0;
        }
        case WM_NCDESTROY:
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            delete editor;
            break;
        }
    } catch (...) {
        SetWindowTextW(editor->status, L"The media action could not finish.");
        MessageBoxW(window, L"WinShot X could not finish the media action.", L"WinShot X", MB_ICONERROR);
    }
    return DefWindowProcW(window, message, wp, lp);
}

void AddControls(MediaWindow& editor) {
    const auto window = editor.window;
    const auto button = [&](const wchar_t* label, int x, int w, UINT id) {
        Control(window, L"BUTTON", label, WS_TABSTOP | BS_PUSHBUTTON, x, 10, w, 25, id);
    };
    const auto number = [&](const wchar_t* label, int x, int labelWidth, UINT value, UINT id) {
        Control(window, L"STATIC", label, 0, x, 45, labelWidth, 20);
        Control(window, L"EDIT", std::to_wstring(value).c_str(), WS_TABSTOP | WS_BORDER | ES_NUMBER,
            x + labelWidth, 41, 50, 24, id);
    };
    button(L"Set start", 12, 86, Start);
    button(L"Set end", 106, 86, End);
    button(L"Export frame PNG…", 200, 141, FramePng);
    button(editor.gif ? L"Save GIF…" : L"Save MP4…", 350, 105, Save);
    if (editor.gif) {
        number(L"FPS", 12, 34, 12, FpsInput);
        number(L"Plays (0 = forever)", 120, 115, 0, LoopsInput);
        Control(window, L"BUTTON", L"Ping-pong", WS_TABSTOP | BS_AUTOCHECKBOX, 320, 40, 105, 25, PingPong);
    } else {
        number(L"Width", 12, 40, std::min(editor.video.width, 3840u) & ~1u, WidthInput);
        number(L"Height", 120, 44, std::min(editor.video.height, 2160u) & ~1u, HeightInput);
        number(L"FPS", 235, 34, std::clamp(UINT(double(editor.video.fps) / editor.video.denominator + 0.5), 1u, 60u), FpsInput);
        const auto audio = Control(window, L"BUTTON", L"Keep audio", WS_TABSTOP | BS_AUTOCHECKBOX,
            344, 40, 106, 25, Audio);
        CheckDlgButton(window, Audio, editor.video.audio ? BST_CHECKED : BST_UNCHECKED);
        EnableWindow(audio, editor.video.audio);
    }
    editor.status = Control(window, L"STATIC", L"", SS_NOPREFIX, 12, 96, 620, 17);
    RECT area{};
    GetClientRect(window, &area);
    editor.slider = Control(window, L"SCROLLBAR", L"", WS_TABSTOP | SBS_HORZ,
        12, 74, Width(area) - 24, 18);
    SCROLLINFO info{sizeof(info), SIF_RANGE | SIF_POS, 0, editor.max, 0, 0, 0};
    SetScrollInfo(editor.slider, SB_CTL, &info, TRUE);
}
}

bool EditMediaFile(const wchar_t* path, bool standalone) {
    const auto extension = wcsrchr(path, L'.');
    if (!extension) return false;
    const auto gif = _wcsicmp(extension, L".gif") == 0;
    if (!gif && _wcsicmp(extension, L".mp4") && _wcsicmp(extension, L".mov") && _wcsicmp(extension, L".m4v"))
        return false;
    auto editor = std::make_unique<MediaWindow>();
    editor->path = path;
    if (gif) {
        editor->gif = std::make_unique<GifFile>(path);
        editor->max = int(editor->gif->Count()) - 1;
    } else {
        editor->video = InspectVideo(path);
        editor->max = int(std::clamp(editor->video.duration / 10000, 1LL, LONGLONG(INT_MAX)));
    }
    editor->last = editor->max;
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{0, MediaProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        GetSysColorBrush(COLOR_BTNFACE), nullptr, MediaClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto window = CreateWindowExW(WS_EX_CONTROLPARENT, MediaClass, gif ? L"WinShot X GIF Editor" : L"WinShot X Video Trimmer",
        WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT, 800, 615, nullptr, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    editor->window = window;
    try { AddControls(*editor); editor->Read(); }
    catch (...) { DestroyWindow(window); throw; }
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(editor.release()));
    RememberLocalFile(path);
    ShowWindow(window, SW_SHOW);
    if (standalone) {
        MSG message{};
        while (IsWindow(window) && GetMessageW(&message, nullptr, 0, 0) > 0) {
            if (!IsDialogMessageW(window, &message)) {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
    }
    return true;
}
}
