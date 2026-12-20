#include "native.hpp"
#include <commdlg.h>
#include <dwmapi.h>
#include <wincodec.h>
#include <algorithm>
#include <cwchar>

namespace ws {
namespace {
constexpr size_t HistoryLimit = 20;
constexpr UINT HistoryList = 101, HistoryOpenFile = 102;
struct HistoryPanel {
    std::vector<std::wstring> paths;
    HWND list{};
    INT_PTR choice{-1};
};
LRESULT CALLBACK HistoryProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto panel = reinterpret_cast<HistoryPanel*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (panel && message == WM_COMMAND) {
        const auto id = LOWORD(wp);
        if (id == HistoryOpenFile) {
            panel->choice = static_cast<INT_PTR>(panel->paths.size());
            DestroyWindow(window);
        } else if (id == IDOK || (id == HistoryList && HIWORD(wp) == LBN_DBLCLK)) {
            const auto selected = SendMessageW(panel->list, LB_GETCURSEL, 0, 0);
            if (selected != LB_ERR) { panel->choice = selected; DestroyWindow(window); }
        } else if (id == IDCANCEL) DestroyWindow(window);
        return 0;
    }
    return DefWindowProcW(window, message, wp, lp);
}
void AddRecent(std::vector<std::wstring>& paths, std::wstring path) {
    std::erase_if(paths, [&](const auto& old) { return _wcsicmp(old.c_str(), path.c_str()) == 0; });
    paths.insert(paths.begin(), std::move(path));
    if (paths.size() > HistoryLimit) paths.pop_back();
}
std::wstring HistoryDirectory() {
    wchar_t local[32768]{};
    const auto length = GetEnvironmentVariableW(L"LOCALAPPDATA",local,DWORD(std::size(local)));
    return length && length < std::size(local) ? std::wstring(local)+L"\\WinShot" : std::wstring{};
}
std::vector<std::wstring> ReadHistory(const std::wstring& directory) {
    if (directory.empty()) return {};
    const auto path = directory+L"\\NativeHistory.txt";
    Handle file(CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_DELETE,nullptr,
        OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr));
    if (!file) return {};
    LARGE_INTEGER size{};
    if (!GetFileSizeEx(file.value,&size) || size.QuadPart < 2 || size.QuadPart > 2*1024*1024 ||
        size.QuadPart % sizeof(wchar_t)) return {};
    std::wstring text(size_t(size.QuadPart)/sizeof(wchar_t),L'\0');
    DWORD read{};
    if (!ReadFile(file.value,text.data(),DWORD(size.QuadPart),&read,nullptr) || read != size.QuadPart ||
        text.front() != L'\uFEFF') return {};
    std::vector<std::wstring> paths;
    for (size_t offset = 1; offset < text.size() && paths.size() < HistoryLimit;) {
        const auto end = text.find(L'\n',offset);
        auto row = text.substr(offset,end == std::wstring::npos ? end : end-offset);
        if (!row.empty() && row.find(L'\0') == std::wstring::npos) paths.push_back(std::move(row));
        if (end == std::wstring::npos) break;
        offset = end+1;
    }
    return paths;
}
int Hex(wchar_t c) {
    if (c >= L'0' && c <= L'9') return c - L'0';
    if (c >= L'a' && c <= L'f') return c - L'a' + 10;
    if (c >= L'A' && c <= L'F') return c - L'A' + 10;
    return -1;
}
}

Image DecodeLocalImage(const wchar_t* path) {
    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICFormatConverter> converter;
    Check(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)));
    Check(factory->CreateDecoderFromFilename(path, nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder));
    Check(decoder->GetFrame(0, &frame));
    Image result;
    Check(frame->GetSize(&result.width, &result.height));
    if (!result.width || !result.height || result.width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        result.height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || uint64_t(result.width) * result.height > 67108864)
        Check(E_INVALIDARG);
    Check(factory->CreateFormatConverter(&converter));
    Check(converter->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone,
        nullptr, 0, WICBitmapPaletteTypeCustom));
    result.pixels.resize(size_t(result.width) * result.height * 4);
    Check(converter->CopyPixels(nullptr, result.width * 4, static_cast<UINT>(result.pixels.size()), result.pixels.data()));
    return result;
}

std::wstring PickLocalFile(HWND owner, const wchar_t* filter) {
    std::wstring path(32768, L'\0');
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = owner;
    dialog.lpstrFilter = filter;
    dialog.lpstrFile = path.data();
    dialog.nMaxFile = static_cast<DWORD>(path.size());
    dialog.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR;
    if (!GetOpenFileNameW(&dialog)) return {};
    path.resize(wcslen(path.c_str()));
    return path;
}

std::wstring ParseEditUri(std::wstring_view uri) {
    constexpr std::wstring_view prefix = L"winshot://edit?file=";
    if (uri.size() < prefix.size() || _wcsnicmp(uri.data(), prefix.data(), prefix.size()) != 0) return {};
    uri.remove_prefix(prefix.size());
    std::string utf8;
    for (size_t i = 0; i < uri.size(); ++i) {
        const auto c = uri[i];
        if (c == L'%') {
            if (i + 2 >= uri.size()) Check(E_INVALIDARG);
            const auto high = Hex(uri[i + 1]), low = Hex(uri[i + 2]);
            if (high < 0 || low < 0) Check(E_INVALIDARG);
            utf8.push_back(static_cast<char>(high * 16 + low));
            i += 2;
        } else {
            if (c < 32 || c >= 127 || c == L'&' || c == L'#' || c == L'?') Check(E_INVALIDARG);
            utf8.push_back(static_cast<char>(c));
        }
    }
    if (utf8.empty() || utf8.size() > 32767) Check(E_INVALIDARG);
    const auto length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), int(utf8.size()), nullptr, 0);
    if (length < 4) Check(E_INVALIDARG);
    std::wstring path(length, L'\0');
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), int(utf8.size()), path.data(), length))
        Check(E_INVALIDARG);
    std::replace(path.begin(), path.end(), L'/', L'\\');
    const auto drive = path[0];
    if (!((drive >= L'A' && drive <= L'Z') || (drive >= L'a' && drive <= L'z')) || path[1] != L':' || path[2] != L'\\')
        Check(E_INVALIDARG);
    for (const auto c : std::wstring_view(path).substr(3))
        if (c < 32 || std::wstring_view(L"<>:\"|?*").find(c) != std::wstring_view::npos) Check(E_INVALIDARG);
    return path;
}

void RememberLocalFile(std::wstring path) {
    const auto directory = HistoryDirectory();
    if (directory.empty() || path.find_first_of(L"\r\n") != std::wstring::npos) return;
    // Tray and file-editor launches can update history at the same time.
    Handle lock(CreateMutexW(nullptr,FALSE,L"Local\\WinShotX.Native.History"));
    if (!lock) return;
    const auto waited = WaitForSingleObject(lock.value,2000);
    if (waited != WAIT_OBJECT_0 && waited != WAIT_ABANDONED) return;
    struct Unlock { HANDLE value; ~Unlock(){ ReleaseMutex(value); } } unlock{lock.value};
    try {
        auto current = ReadHistory(directory);
        AddRecent(current,std::move(path));
        std::wstring text = L"\uFEFF";
        for (const auto& entry : current) { text += entry; text += L'\n'; }
        if (CreateDirectoryW(directory.c_str(),nullptr) || GetLastError() == ERROR_ALREADY_EXISTS)
            WriteLocalFile((directory+L"\\NativeHistory.txt").c_str(),
                reinterpret_cast<const BYTE*>(text.data()),text.size()*sizeof(wchar_t));
    } catch (...) {
        // History is optional when the capture or file action itself succeeds.
    }
}

void ShowHistory(HWND owner) {
    HistoryPanel panel{ReadHistory(HistoryDirectory())};
    const auto instance = GetModuleHandleW(nullptr);
    constexpr auto className = L"WinShotX.Native.History";
    const WNDCLASSW cls{0, HistoryProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        GetSysColorBrush(COLOR_BTNFACE), nullptr, className};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto window = CreateWindowExW(WS_EX_CONTROLPARENT, className, L"WinShot X History",
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU, CW_USEDEFAULT, CW_USEDEFAULT, 596, 316, owner, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    const BOOL dark = TRUE;
    DwmSetWindowAttribute(window,DWMWA_USE_IMMERSIVE_DARK_MODE,&dark,sizeof(dark));
    struct Dialog {
        HWND window, owner;
        bool restore{};
        ~Dialog() {
            if (IsWindow(window)) DestroyWindow(window);
            if (restore) EnableWindow(owner, TRUE);
        }
    } dialog{window, owner, IsWindowEnabled(owner) != FALSE};
    const auto control = [&](const wchar_t* kind, const wchar_t* label, DWORD style,
        int x, int y, int w, int h, UINT id) {
        const auto child = CreateWindowExW(0, kind, label, WS_CHILD | WS_VISIBLE | style, x, y, w, h,
            window, reinterpret_cast<HMENU>(UINT_PTR(id)), instance, nullptr);
        if (!child) Check(HRESULT_FROM_WIN32(GetLastError()));
        SendMessageW(child, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
        return child;
    };
    control(L"STATIC", panel.paths.empty() ? L"No recent files." : L"Recent files",
        SS_NOPREFIX, 12, 12, 544, 20, 0);
    panel.list = control(L"LISTBOX", L"", WS_BORDER | WS_TABSTOP | WS_VSCROLL | WS_HSCROLL | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT,
        12, 34, 552, 183, HistoryList);
    size_t maxLength{};
    for (const auto& path : panel.paths) {
        SendMessageW(panel.list, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(path.c_str()));
        maxLength = std::max(maxLength, path.size());
    }
    SendMessageW(panel.list, LB_SETHORIZONTALEXTENT, maxLength * 10, 0);
    if (!panel.paths.empty()) SendMessageW(panel.list, LB_SETCURSEL, 0, 0);
    const auto reopen = control(L"BUTTON", L"Reopen", WS_TABSTOP | BS_DEFPUSHBUTTON, 12, 227, 86, 28, IDOK);
    const auto openFile = control(L"BUTTON", L"Open file…", WS_TABSTOP | BS_PUSHBUTTON, 108, 227, 96, 28, HistoryOpenFile);
    control(L"BUTTON", L"Close", WS_TABSTOP | BS_PUSHBUTTON, 478, 227, 86, 28, IDCANCEL);
    EnableWindow(reopen, !panel.paths.empty());
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&panel));
    if (dialog.restore) EnableWindow(owner, FALSE);
    ShowWindow(window, SW_SHOW);
    SetFocus(panel.paths.empty() ? openFile : panel.list);
    MSG message{};
    while (IsWindow(window)) {
        const auto result = GetMessageW(&message, nullptr, 0, 0);
        if (result <= 0) { if (!result) PostQuitMessage(static_cast<int>(message.wParam)); break; }
        if (!IsDialogMessageW(window, &message)) {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    if (dialog.restore) { EnableWindow(owner, TRUE); dialog.restore = false; }
    if (panel.choice < 0) return;
    auto path = size_t(panel.choice) == panel.paths.size() ?
        PickLocalFile(owner, L"Images, projects and video\0*.winshot;*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.tif;*.tiff;*.webp;*.mp4;*.mov;*.m4v\0\0") :
        panel.paths.at(panel.choice);
    if (!path.empty()) {
        if (!EditMediaFile(path.c_str(), false)) OpenImageFile(path.c_str());
        RememberLocalFile(std::move(path));
    }
}

void TestImageFiles(const wchar_t* base) {
    const auto path = std::wstring(base) + L".wic-fixture.png";
    struct Cleanup { const wchar_t* path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    Image pixels{2, 1, {0, 0, 255, 255, 27, 40, 80, 255}};
    const auto png = EncodePng(pixels);
    {
        Handle file(CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr));
        DWORD written{};
        if (!file || !WriteFile(file.value, png.data(), static_cast<DWORD>(png.size()), &written, nullptr) ||
            written != png.size()) Check(E_FAIL);
    }
    const auto decoded = DecodeLocalImage(path.c_str());
    if (decoded.width != 2 || decoded.height != 1 || decoded.pixels != pixels.pixels) Check(E_FAIL);
}

void TestEditRoute() {
    if (ParseAction(L"WINSHOT://history/") != Action::History ||
        ParseEditUri(L"winshot://edit?file=C%3A%5Cmy%20images%5Ccaf%C3%A9.png") != L"C:\\my images\\caf\u00e9.png" ||
        !ParseEditUri(L"winshot://region").empty()) Check(E_FAIL);
    for (const auto invalid : {L"C:/a%00.png", L"//server/a.png", L"C:/bad%ZZ", L"C:/a.png&x=1"}) {
        try { ParseEditUri(std::wstring(L"winshot://edit?file=") + invalid); }
        catch (HRESULT hr) { if (hr == E_INVALIDARG) continue; throw; }
        Check(E_FAIL);
    }
}

void TestHistoryModel() {
    std::vector<std::wstring> paths;
    for (size_t i = 0; i <= HistoryLimit; ++i) AddRecent(paths, L"Capture " + std::to_wstring(i));
    AddRecent(paths, L"CAPTURE 2");
    if (paths.size() != HistoryLimit || paths.front() != L"CAPTURE 2" || paths.back() != L"Capture 1" ||
        std::count(paths.begin(), paths.end(), L"Capture 2")) Check(E_FAIL);
}
}
