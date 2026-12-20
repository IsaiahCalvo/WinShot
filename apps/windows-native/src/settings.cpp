#include "settings.hpp"
#include <dwmapi.h>
#include <algorithm>
#include <cwctype>
#include <optional>

namespace ws {
namespace {
constexpr const wchar_t* Fields[]{L"Capture region",L"Copy full desktop",L"Record region",L"Copy text",
    L"Pick color",L"Scrolling capture",L"All-in-one",L"Capture window"};
std::optional<Shortcut> ParseShortcut(std::wstring text) {
    std::erase_if(text, [](wchar_t c) { return std::iswspace(c); });
    std::transform(text.begin(),text.end(),text.begin(),[](wchar_t c){ return wchar_t(std::towupper(c)); });
    Shortcut out;
    size_t offset{};
    for (size_t next = text.find(L'+'); next != std::wstring::npos; next = text.find(L'+',offset)) {
        const auto part = std::wstring_view(text).substr(offset,next-offset);
        const auto flag = part == L"CTRL" ? MOD_CONTROL : part == L"ALT" ? MOD_ALT :
            part == L"SHIFT" ? MOD_SHIFT : part == L"WIN" ? MOD_WIN : 0;
        if (!flag || (out.modifiers & flag)) return {};
        out.modifiers |= flag;
        offset = next+1;
    }
    const auto tail = text.substr(offset);
    if (tail.size() == 1 && ((tail[0] >= L'A' && tail[0] <= L'Z') || (tail[0] >= L'0' && tail[0] <= L'9')))
        out.key = tail[0];
    else if (tail.size() >= 2 && tail.size() <= 3 && tail[0] == L'F' &&
        std::all_of(tail.begin()+1,tail.end(),[](wchar_t c){return c >= L'0' && c <= L'9';})) {
        const auto n = _wtoi(tail.c_str()+1);
        if (n >= 1 && n <= 24) out.key = VK_F1+n-1;
    }
    if (!out.key || !out.modifiers) return {};
    return out;
}
NativeSettings ReadSettings() {
    auto result = DefaultSettings();
    const auto folder = SettingsFolder();
    if (folder.empty()) return result;
    const auto path = folder + L"\\Native.ini";
    if (GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return result;
    wchar_t text[32768]{};
    for (size_t i = 0; i < result.shortcuts.size(); ++i) {
        const auto key = L"Hotkey" + std::to_wstring(i);
        if (GetPrivateProfileStringW(L"Native",key.c_str(),L"",text,DWORD(std::size(text)),path.c_str()))
            if (const auto shortcut = ParseShortcut(text)) result.shortcuts[i] = *shortcut;
    }
    GetPrivateProfileStringW(L"Native",L"Folder",L"",text,DWORD(std::size(text)),path.c_str());
    result.folder = text;
    GetPrivateProfileStringW(L"Native",L"Name",result.name.c_str(),text,DWORD(std::size(text)),path.c_str());
    result.name = text;
    return result;
}
struct Dialog {
    NativeSettings values;
    std::array<HWND,8> keys{};
    HWND folder{}, name{};
    bool accept{};
};
std::wstring ControlText(HWND hwnd) {
    std::wstring text(size_t(GetWindowTextLengthW(hwnd))+1,L'\0');
    text.resize(GetWindowTextW(hwnd,text.data(),int(text.size())));
    return text;
}
LRESULT CALLBACK SettingsProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    const auto dialog = reinterpret_cast<Dialog*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    if (dialog && message == WM_COMMAND) {
        switch (LOWORD(wp)) {
        case IDCANCEL: DestroyWindow(window); return 0;
        case IDOK: {
            auto& values = dialog->values;
            for (size_t i = 0; i < values.shortcuts.size(); ++i) {
                const auto shortcut = ParseShortcut(ControlText(dialog->keys[i]));
                if (!shortcut || std::find(values.shortcuts.begin(),values.shortcuts.begin()+i,*shortcut) !=
                    values.shortcuts.begin()+i) {
                    MessageBoxW(window,L"Enter a unique shortcut such as Ctrl+Alt+Shift+1 or Ctrl+F8.",
                        Fields[i],MB_ICONWARNING);
                    SetFocus(dialog->keys[i]);
                    return 0;
                }
                values.shortcuts[i] = *shortcut;
            }
            values.folder = ControlText(dialog->folder);
            values.name = ControlText(dialog->name);
            if (!values.folder.empty()) {
                const auto attributes = GetFileAttributesW(values.folder.c_str());
                if (attributes == INVALID_FILE_ATTRIBUTES || !(attributes & FILE_ATTRIBUTE_DIRECTORY)) {
                    MessageBoxW(window,L"Enter an existing save folder or leave the field empty.",L"Save folder",MB_ICONWARNING);
                    return 0;
                }
            }
            if (values.name.empty() || values.name.size() > 180 ||
                values.name.find_first_of(L"<>:\"/\\|?*\r\n") != std::wstring::npos) {
                MessageBoxW(window,L"Enter a filename template with up to 180 characters.",
                    L"Filename template",MB_ICONWARNING);
                return 0;
            }
            dialog->accept = true;
            DestroyWindow(window);
            return 0;
        }
        }
    }
    return DefWindowProcW(window,message,wp,lp);
}
}
NativeSettings DefaultSettings() {
    NativeSettings out;
    for (size_t i = 0; i < out.shortcuts.size(); ++i)
        out.shortcuts[i] = {MOD_CONTROL|MOD_ALT|MOD_SHIFT,UINT('1'+i)};
    return out;
}
NativeSettings& Settings() {
    static auto settings = ReadSettings();
    return settings;
}
std::wstring SettingsFolder() {
    wchar_t folder[32768]{};
    const auto size = GetEnvironmentVariableW(L"APPDATA",folder,DWORD(std::size(folder)));
    return size && size < std::size(folder) ? std::wstring(folder) + L"\\WinShot" : std::wstring{};
}
std::wstring ShortcutText(Shortcut shortcut) {
    std::wstring text;
    if (shortcut.modifiers & MOD_CONTROL) text += L"Ctrl+";
    if (shortcut.modifiers & MOD_ALT) text += L"Alt+";
    if (shortcut.modifiers & MOD_SHIFT) text += L"Shift+";
    if (shortcut.modifiers & MOD_WIN) text += L"Win+";
    if (shortcut.key >= VK_F1 && shortcut.key <= VK_F24) text += L"F" + std::to_wstring(shortcut.key - VK_F1 + 1);
    else text += wchar_t(shortcut.key);
    return text;
}
std::wstring CaptureFilename(std::wstring_view pattern, std::wstring_view kind, std::wstring_view extension,
    SYSTEMTIME time) {
    wchar_t date[16]{}, clock[16]{};
    swprintf_s(date,L"%04u-%02u-%02u",unsigned(time.wYear),unsigned(time.wMonth),unsigned(time.wDay));
    swprintf_s(clock,L"%02u.%02u.%02u",unsigned(time.wHour),unsigned(time.wMinute),unsigned(time.wSecond));
    std::wstring result(pattern);
    for (const auto& [token,value] : std::array<std::pair<std::wstring_view,std::wstring_view>,3>{
        {{L"{kind}",kind},{L"{date}",date},{L"{time}",clock}}}) {
        size_t offset{};
        while ((offset = result.find(token,offset)) != std::wstring::npos) {
            result.replace(offset,token.size(),value);
            offset += value.size();
        }
    }
    if (result.empty() || result.size() > 220 || result.find_first_of(L"<>:\"/\\|?*\r\n") != std::wstring::npos)
        result = L"WinShot X";
    result.append(extension);
    return result;
}
void StoreSettings(const NativeSettings& settings) {
    const auto folder = SettingsFolder();
    if (folder.empty()) Check(E_FAIL);
    if (!CreateDirectoryW(folder.c_str(),nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    auto text = std::wstring(L"\uFEFF[Native]\r\nFolder=")+settings.folder+L"\r\nName="+settings.name+L"\r\n";
    for (size_t i = 0; i < settings.shortcuts.size(); ++i)
        text += L"Hotkey"+std::to_wstring(i)+L"="+ShortcutText(settings.shortcuts[i])+L"\r\n";
    const auto path = folder+L"\\Native.ini";
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(text.data()),text.size()*sizeof(wchar_t));
}
bool EditSettings(HWND owner, NativeSettings& candidate) {
    Dialog dialog{candidate};
    const auto instance = GetModuleHandleW(nullptr);
    const auto clsName = L"WinShotX.Native.Settings";
    const WNDCLASSW cls{0,SettingsProc,0,0,instance,nullptr,LoadCursorW(nullptr,IDC_ARROW),
        GetSysColorBrush(COLOR_BTNFACE),nullptr,clsName};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto window = CreateWindowExW(WS_EX_CONTROLPARENT,clsName,L"WinShot X Settings",
        WS_CAPTION|WS_SYSMENU,CW_USEDEFAULT,CW_USEDEFAULT,542,453,owner,nullptr,instance,nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    const BOOL dark = TRUE;
    DwmSetWindowAttribute(window,DWMWA_USE_IMMERSIVE_DARK_MODE,&dark,sizeof(dark));
    struct Scope {
        HWND hwnd, owner;
        ~Scope() { if (IsWindow(hwnd)) DestroyWindow(hwnd); EnableWindow(owner,TRUE); }
    } scope{window,owner};
    const auto child = [&](PCWSTR kind, PCWSTR text, DWORD flags, int x, int y, int w, int h, UINT id = 0) {
        const auto control = CreateWindowExW(0,kind,text,WS_CHILD|WS_VISIBLE|flags,x,y,w,h,window,
            reinterpret_cast<HMENU>(UINT_PTR(id)),instance,nullptr);
        if (!control) Check(HRESULT_FROM_WIN32(GetLastError()));
        SendMessageW(control,WM_SETFONT,reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)),TRUE);
        return control;
    };
    for (size_t i = 0; i < dialog.keys.size(); ++i) {
        const int y = 12 + 30*int(i);
        child(L"STATIC",Fields[i],0,14,y+4,182,22);
        const auto text = ShortcutText(candidate.shortcuts[i]);
        dialog.keys[i] = child(L"EDIT",text.c_str(),WS_TABSTOP|WS_BORDER|ES_AUTOHSCROLL,188,y,321,24);
    }
    child(L"STATIC",L"Save folder",0,14,264,160,22);
    dialog.folder = child(L"EDIT",candidate.folder.c_str(),WS_TABSTOP|WS_BORDER|ES_AUTOHSCROLL,188,260,321,24);
    child(L"STATIC",L"Filename template",0,14,296,160,22);
    dialog.name = child(L"EDIT",candidate.name.c_str(),WS_TABSTOP|WS_BORDER|ES_AUTOHSCROLL,188,292,321,24);
    child(L"STATIC",L"Available fields  {kind}  {date}  {time}",0,188,322,321,23);
    child(L"BUTTON",L"Save",WS_TABSTOP|BS_DEFPUSHBUTTON,319,360,90,29,IDOK);
    child(L"BUTTON",L"Cancel",WS_TABSTOP,419,360,90,29,IDCANCEL);
    SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(&dialog));
    EnableWindow(owner,FALSE);
    ShowWindow(window,SW_SHOW);
    SetFocus(dialog.keys[0]);
    MSG msg{};
    while (IsWindow(window)) {
        const auto status = GetMessageW(&msg,nullptr,0,0);
        if (status <= 0) { if (!status) PostQuitMessage(int(msg.wParam)); break; }
        if (!IsDialogMessageW(window,&msg)) { TranslateMessage(&msg); DispatchMessageW(&msg); }
    }
    if (dialog.accept) candidate = std::move(dialog.values);
    return dialog.accept;
}
void TestSettings() {
    if (ParseShortcut(L"ctrl+alt+F8") != Shortcut{MOD_CONTROL|MOD_ALT,VK_F8} ||
        ParseShortcut(L"Ctrl+Ctrl+A") || ParseShortcut(L"Q") ||
        CaptureFilename(L"{kind} {date} {time}",L"capture",L".png",{2026,12,0,19,23,1,2,0}) !=
            L"capture 2026-12-19 23.01.02.png") Check(E_FAIL);
}
}
