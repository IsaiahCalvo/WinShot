#include "chrome.hpp"
#include "settings.hpp"
#include <shellapi.h>
#include <sddl.h>
#include <roapi.h>
#include <cwchar>
#include <string_view>
#include <cstring>

namespace ws {
namespace {
constexpr UINT TrayEvent = WM_APP + 1;
constexpr UINT TrayId = 1;
struct StartupTrace {
    // Keep the wire layout in sync with bench-native.ps1.
    struct Phase { double milliseconds; uint64_t modules; };
    enum Stage { Entry, Pipe, Window, Hotkeys, ShellLoaded, Icon, Ready, EntrySinceProcessCreation, InputsReady, Count };
    Clock entry{};
    Phase phases[Count]{};
    void Mark(Stage stage) {
        if (!entry.QuadPart) return;
        auto elapsed = stage == Entry ? 0 : Milliseconds(entry);
        if (stage == EntrySinceProcessCreation) {
            FILETIME current{}, created{}, exited{}, user{}, kernel{};
            GetSystemTimePreciseAsFileTime(&current);
            if (GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) {
                const auto ticks = [](FILETIME value) {
                    return (uint64_t(value.dwHighDateTime) << 32) | value.dwLowDateTime;
                };
                elapsed = (ticks(current) - ticks(created)) / 10000.0 - elapsed;
            }
        }
        constexpr const wchar_t* names[]{L"shell32.dll", L"combase.dll", L"ole32.dll",
            L"windows.storage.dll", L"shlwapi.dll", L"MSCTF.dll", L"ucrtbase.dll", L"vcruntime140.dll"};
        uint64_t modules{};
        for (size_t i = 0; i < std::size(names); ++i)
            if (GetModuleHandleW(names[i])) modules |= uint64_t{1} << i;
        phases[stage] = {elapsed, modules};
    }
    void Publish(const std::wstring& name) const {
        Handle map(OpenFileMappingW(FILE_MAP_WRITE, FALSE, (name + L".Trace").c_str()));
        if (!map) return;
        if (auto view = MapViewOfFile(map.value, FILE_MAP_WRITE, 0, 0, sizeof(phases))) {
            memcpy(view, phases, sizeof(phases));
            UnmapViewOfFile(view);
        }
    }
};
struct Command { Action action; const wchar_t* label; UINT key; };
constexpr Command Commands[]{{Action::Region,L"Capture region", '1'},
    {Action::Fullscreen,L"Capture fullscreen", '2'}, {Action::Record,L"Record screen", '3'},
    {Action::Ocr,L"Capture text (OCR)", '4'}, {Action::Color,L"Pick screen color", '5'},
    {Action::Scroll,L"Scrolling capture", '6'},
    {Action::All,L"All-in-one\u2026", '7'}, {Action::Window,L"Capture window", '8'},
    {Action::History,L"History\u2026", 0}, {Action::Previous,L"Capture previous region",0},
    {Action::Settings,L"Settings\u2026", 0}, {Action::Exit,L"Exit", 0}};

constexpr UINT MenuTitle=40;
constexpr UINT MenuOrder[]{1,8,2,7,5,10,0,3,4,6,0,9,11,0,12};
struct UserAcl {
    std::wstring sid;
    SECURITY_ATTRIBUTES attributes{sizeof(attributes)};
    UserAcl() {
        HANDLE raw{};
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw)) Check(HRESULT_FROM_WIN32(GetLastError()));
        Handle token(raw);
        alignas(TOKEN_USER) BYTE storage[sizeof(TOKEN_USER)+SECURITY_MAX_SID_SIZE]{};
        DWORD bytes{};
        if (!GetTokenInformation(token.value,TokenUser,storage,sizeof(storage),&bytes))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        PWSTR str{};
        if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(storage)->User.Sid, &str))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        struct Local { HLOCAL value; ~Local() { LocalFree(value); } } cleanup{str};
        sid = str;
        const auto sddl = L"D:P(A;;GA;;;" + sid + L")";
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.c_str(), SDDL_REVISION_1,
            &attributes.lpSecurityDescriptor, nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    ~UserAcl() { LocalFree(attributes.lpSecurityDescriptor); }
};

void SetStartAtLogin(bool enabled) {
    constexpr PCWSTR key=L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
    constexpr PCWSTR name=L"WinShotX.Native";
    if (!enabled) {
        const auto result=RegDeleteKeyValueW(HKEY_CURRENT_USER,key,name);
        if (result!=ERROR_SUCCESS && result!=ERROR_FILE_NOT_FOUND) Check(HRESULT_FROM_WIN32(result));
        return;
    }
    wchar_t path[32768]{};
    const auto size=GetModuleFileNameW(nullptr,path,DWORD(std::size(path)));
    if (!size || size>=std::size(path)) Check(E_FAIL);
    const auto command=L"\""+std::wstring(path,size)+L"\"";
    Check(HRESULT_FROM_WIN32(RegSetKeyValueW(HKEY_CURRENT_USER,key,name,REG_SZ,
        command.c_str(),DWORD((command.size()+1)*sizeof(wchar_t)))));
}
struct DesktopIcons {
    HWND view{};
    explicit DesktopIcons(bool hide) {
        if (!hide) return;
        EnumWindows([](HWND window,LPARAM data)->BOOL {
            auto view=FindWindowExW(window,nullptr,L"SHELLDLL_DefView",nullptr);
            if (view) {
                wchar_t type[16]{};
                GetClassNameW(window,type,int(std::size(type)));
                if (wcscmp(type,L"Progman") && wcscmp(type,L"WorkerW")) return TRUE;
                auto icons=FindWindowExW(view,nullptr,L"SysListView32",nullptr);
                if (icons && IsWindowVisible(icons)) {
                    *reinterpret_cast<HWND*>(data)=icons;
                    return FALSE;
                }
            }
            return TRUE;
        },reinterpret_cast<LPARAM>(&view));
        if (view) { ShowWindow(view,SW_HIDE); GdiFlush(); }
    }
    ~DesktopIcons() { if (view) ShowWindow(view,SW_SHOWNA); }
};

struct Tray {
    HWND window{};
    NOTIFYICONDATAW icon{sizeof(NOTIFYICONDATAW)};
    UINT restartMessage{};
    bool busy{}, probe{}, quit{}, apartment{}, iconAdded{}, restartPending{};
    const wchar_t* pendingError{};
    std::unique_ptr<Desktop> desktop;
    bool hotkeys[std::size(Commands)]{};
    NativeSettings options;
    RECT previous{};
    HMENU menu{};
    ~Tray() {
        for (UINT i = 0; i < std::size(Commands); ++i)
            if (hotkeys[i]) UnregisterHotKey(nullptr, i + 1);
        if (window) {
            if (iconAdded) Shell_NotifyIconW(NIM_DELETE, &icon);
            DestroyWindow(window);
        }
        if (menu) DestroyMenu(menu);
        desktop.reset();
        if (apartment) RoUninitialize();
    }
    void PrepareIcon() {
        icon.hWnd = window;
        icon.uID = TrayId;
        icon.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
        if (probe || !options.showIcon) {
            icon.uFlags |= NIF_STATE;
            icon.dwState = icon.dwStateMask = NIS_HIDDEN;
        }
        icon.uCallbackMessage = TrayEvent;
        const auto dpi=GetDpiForWindow(window);
        icon.hIcon=AppIcon(GetSystemMetricsForDpi(SM_CXSMICON,dpi),GetSystemMetricsForDpi(SM_CYSMICON,dpi));
        wcscpy_s(icon.szTip, L"WinShot X");
    }
    void RestoreIcon() {
        if (iconAdded) {
            if (!Shell_NotifyIconW(NIM_MODIFY,&icon)) Shell_NotifyIconW(NIM_ADD,&icon);
        }
        else restartPending = true;
    }
    void SetIconVisibility(bool visible) {
        icon.uFlags|=NIF_STATE;
        icon.dwStateMask=NIS_HIDDEN;
        icon.dwState=visible ? 0 : NIS_HIDDEN;
        if (iconAdded) Shell_NotifyIconW(NIM_MODIFY,&icon);
        else restartPending=true;
    }
    HMENU Menu() {
        if (menu) return menu;
        menu = CreatePopupMenu();
        if (!menu) return nullptr;
        AppendMenuW(menu,MF_OWNERDRAW|MF_DISABLED,MenuTitle, nullptr);
        AppendMenuW(menu,MF_SEPARATOR,0,nullptr);
        for (const auto id : MenuOrder) {
            if (!id) AppendMenuW(menu,MF_SEPARATOR,0,nullptr);
            else AppendMenuW(menu,MF_OWNERDRAW,id,nullptr);
        }
        return menu;
    }
    unsigned RegisterShortcuts(const NativeSettings& proposed) {
        unsigned failed{};
        for (UINT i = 0; i < proposed.shortcuts.size(); ++i) {
            if (hotkeys[i]) UnregisterHotKey(nullptr,i+1);
            hotkeys[i] = false;
        }
        for (UINT i = 0; i < proposed.shortcuts.size(); ++i) {
            const auto key = proposed.shortcuts[i];
            if (!key.key) continue;
            hotkeys[i] = RegisterHotKey(nullptr,i+1,key.modifiers|MOD_NOREPEAT,key.key) != FALSE;
            if (!hotkeys[i]) ++failed;
        }
        return failed;
    }
    Action HotkeyAction(WPARAM id) const {
        return id>0 && id<=options.shortcuts.size() && hotkeys[id-1] ? Commands[id-1].action : Action::None;
    }
    void Error(const wchar_t* message) {
        if (!iconAdded) { pendingError = message; return; }
        auto notice = icon;
        notice.uFlags = NIF_INFO;
        notice.dwInfoFlags = NIIF_WARNING;
        wcscpy_s(notice.szInfoTitle, L"WinShot X");
        wcscpy_s(notice.szInfo, message);
        Shell_NotifyIconW(NIM_MODIFY, &notice);
    }
    void Dispatch(Action action) {
        if (action == Action::Exit) { quit = true; PostQuitMessage(0); return; }
        if (action == Action::None || busy || probe) return;
        busy = true;
        try {
            if (!apartment) {
                Check(RoInitialize(RO_INIT_MULTITHREADED));
                apartment = true;
            }
            if (action == Action::History) {
                ShowHistory(window);
                busy = false;
                return;
            }
            if (action == Action::Settings) {
                const auto& current=Settings();
                auto next=current;
                if (EditSettings(window,next)) {
                    if (RegisterShortcuts(next)) {
                        RegisterShortcuts(options);
                        MessageBoxW(window,L"One or more shortcuts are already in use. Choose a different shortcut.",
                            L"WinShot X Settings",MB_ICONWARNING);
                    } else {
                        bool loginChanged{};
                        try {
                            if (next.startAtLogin!=current.startAtLogin) {
                                SetStartAtLogin(next.startAtLogin);
                                loginChanged=true;
                            }
                            StoreSettings(next);
                        } catch (...) {
                            if (loginChanged) try { SetStartAtLogin(current.startAtLogin); } catch (...) {}
                            RegisterShortcuts(options);
                            throw;
                        }
                        if (next.showIcon!=options.showIcon) SetIconVisibility(next.showIcon);
                        options = next;
                        Settings() = std::move(next);
                        if (menu) { DestroyMenu(menu); menu = nullptr; }
                    }
                }
                busy = false;
                return;
            }
            const DesktopIcons icons(Settings().hideDesktopIcons);
            UINT wait{};
            if (!desktop) {
                auto next = std::make_unique<Desktop>();
                next->Initialize();
                desktop = std::move(next);
                wait = 80;
            }
            try { desktop->Freeze(wait, true); }
            catch (...) {
                desktop->Initialize();
                desktop->Freeze(200, true);
            }
            Selection selection;
            if (action==Action::Fullscreen) selection={desktop->bounds,action};
            else if (action==Action::Previous) {
                const auto region=PreviousRegion(previous,desktop->bounds);
                if (!IsRectEmpty(&region)) selection={region,Action::Region};
                else Error(L"No previous capture region is available on this desktop.");
            } else {
                selection=Select(*desktop,action,PreviousRegion(previous,desktop->bounds));
                if (selection.action!=Action::None && action!=Action::Color) previous=selection.area;
            }
            switch (selection.action) {
            case Action::None: break;
            case Action::Record: Record(*desktop, window, selection.area); break;
            case Action::Color: {
                auto sample=desktop->Crop(selection.area);
                CopyText(window,ColorRows(sample)[0]);
                PresentColor(std::move(sample),window);
                break;
            }
            case Action::Scroll: CaptureScroll(*desktop, window, selection.area); break;
            case Action::Ocr: {
                const auto text = RecognizeCapture(desktop->Crop(selection.area));
                if (text.empty()) Error(L"No text found in the selection.");
                else CopyText(window, text);
                break;
            }
            case Action::Copy:
            case Action::Fullscreen: CopyImage(window, desktop->Crop(selection.area)); break;
            case Action::Edit: Edit(desktop->Crop(selection.area)); break;
            case Action::Save: SaveFlatImage(window, desktop->Crop(selection.area)); break;
            case Action::Pin: Pin(desktop->Crop(selection.area)); break;
            default: FinishScreenshot(window,desktop->Crop(selection.area)); break;
            }
        } catch (...) {
            desktop.reset();
            Error(L"Capture could not finish. Check display access, clipboard availability, and installed OCR languages.");
        }
        busy = false;
    }
};

struct IconStartup {
    StartupTrace& trace;
    NOTIFYICONDATAW icon;
    Handle thread;
    static DWORD WINAPI Add(void* data) {
        auto& startup = *static_cast<IconStartup*>(data);
        // Keep shell loading separate from Explorer IPC in the probe.
        if (startup.trace.entry.QuadPart) {
            if (!LoadLibraryExW(L"shell32.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32)) return 5;
            startup.trace.Mark(StartupTrace::ShellLoaded);
        }
        if (!Shell_NotifyIconW(NIM_ADD, &startup.icon)) return 5;
        startup.trace.Mark(StartupTrace::Icon);
        return 0;
    }
    ~IconStartup() {
        if (!thread) return;
        // Keep the notification HWND alive until any pending add finishes.
        // Let sent messages run while Explorer completes the call.
        while (MsgWaitForMultipleObjectsEx(1, &thread.value, INFINITE, QS_SENDMESSAGE, 0) == WAIT_OBJECT_0 + 1) {
            MSG message{};
            PeekMessageW(&message, nullptr, 0, 0, PM_NOREMOVE | PM_QS_SENDMESSAGE);
        }
        if (Succeeded()) Shell_NotifyIconW(NIM_DELETE, &icon);
    }
    bool Succeeded() const {
        DWORD code{};
        return GetExitCodeThread(thread.value, &code) && code == 0;
    }
};

LRESULT CALLBACK TrayProc(HWND hwnd, UINT message, WPARAM wp, LPARAM lp) {
    auto tray = reinterpret_cast<Tray*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    if (!tray) return DefWindowProcW(hwnd, message, wp, lp);
    if (message == TrayActionMessage) { tray->Dispatch(static_cast<Action>(wp)); return 0; }
    if (message == WM_HOTKEY && wp > 0 && wp <= std::size(Commands)) {
        tray->Dispatch(Commands[wp - 1].action);
        return 0;
    }
    if (message==WM_MEASUREITEM) {
        auto item=reinterpret_cast<MEASUREITEMSTRUCT*>(lp);
        if (item->CtlType==ODT_MENU) { item->itemWidth=295; item->itemHeight=29; return TRUE; }
    }
    if (message==WM_DRAWITEM) {
        const auto& item=*reinterpret_cast<const DRAWITEMSTRUCT*>(lp);
        if (item.CtlType==ODT_MENU) {
            const auto dc=item.hDC;
            auto box=item.rcItem;
            FillRect(dc,&box,ui::DarkBrush(dc));
            if (item.itemState&ODS_SELECTED) {
                const auto highlight=CreateSolidBrush(RGB(10,115,224));
                FillRect(dc,&box,highlight);
                DeleteObject(highlight);
            }
            SetBkMode(dc,TRANSPARENT);
            box.left+=13; box.right-=12;
            if (item.itemID==MenuTitle) {
                SetTextColor(dc,RGB(190,190,191));
                DrawTextW(dc,L"WinShot X",-1,&box,DT_VCENTER|DT_SINGLELINE);
            } else if (item.itemID>0 && item.itemID<=std::size(Commands)) {
                const auto index=item.itemID-1;
                DrawTextW(dc,Commands[index].label,-1,&box,DT_VCENTER|DT_SINGLELINE|DT_NOPREFIX);
                if (tray->hotkeys[index]) {
                    const auto hotkey=ShortcutText(tray->options.shortcuts[index]);
                    SetTextColor(dc,RGB(200,200,202));
                    DrawTextW(dc,hotkey.c_str(),-1,&box,DT_VCENTER|DT_SINGLELINE|DT_RIGHT|DT_NOPREFIX);
                }
            }
            return TRUE;
        }
    }
    if (message == TrayEvent) {
        if (lp == WM_RBUTTONUP) {
            POINT point{};
            GetCursorPos(&point);
            SetForegroundWindow(hwnd);
            const auto chosen = TrackPopupMenu(tray->Menu(), TPM_RETURNCMD | TPM_RIGHTBUTTON,
                point.x, point.y, 0, hwnd, nullptr);
            PostMessageW(hwnd, WM_NULL, 0, 0);
            if (chosen > 0 && chosen <= std::size(Commands)) tray->Dispatch(Commands[chosen - 1].action);
        } else if (lp == WM_LBUTTONDBLCLK) tray->Dispatch(Action::All);
        return 0;
    }
    if (message == tray->restartMessage) { tray->RestoreIcon(); return 0; }
    if (message == WM_DISPLAYCHANGE && !tray->busy) tray->desktop.reset();
    if (message == WM_CLOSE) { tray->Dispatch(Action::Exit); return 0; }
    return DefWindowProcW(hwnd, message, wp, lp);
}

std::wstring PipeName(const UserAcl& access, const wchar_t* probe) {
    DWORD session{};
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &session)) Check(HRESULT_FROM_WIN32(GetLastError()));
    auto name = L"\\\\.\\pipe\\WinShotX.Native." + access.sid + L"." + std::to_wstring(session);
    if (probe) {
        constexpr std::wstring_view prefix = L"Local\\WinShotX.Native.Bench.";
        const std::wstring_view identifier(probe);
        if (!identifier.starts_with(prefix) || identifier.size() != prefix.size() + 32) Check(E_INVALIDARG);
        name += L".Benchmark.";
        name += identifier.substr(prefix.size());
    }
    return name;
}

bool Forward(const std::wstring& name, Action action) {
    if (action == Action::None) return true;
    for (int attempt = 0; attempt < 5; ++attempt) {
        Handle pipe(CreateFileW(name.c_str(), GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr));
        if (pipe) {
            DWORD bytes{};
            const auto value = static_cast<DWORD>(action);
            return WriteFile(pipe.value, &value, sizeof(value), &bytes, nullptr) && bytes == sizeof(value);
        }
        if (GetLastError() != ERROR_PIPE_BUSY || !WaitNamedPipeW(name.c_str(), 100)) break;
    }
    return false;
}

struct PipeServer {
    Handle pipe, event;
    OVERLAPPED operation{};
    DWORD command{};
    enum Phase { Connect, Read } phase{};
    PipeServer(HANDLE handle) : pipe(handle), event(CreateEventW(nullptr, TRUE, FALSE, nullptr)) {
        if (!event) Check(HRESULT_FROM_WIN32(GetLastError()));
        BeginConnect();
    }
    ~PipeServer() {
        CancelIoEx(pipe.value, &operation);
        DWORD bytes{};
        GetOverlappedResult(pipe.value, &operation, &bytes, TRUE);
    }
    void Reset(Phase next) {
        phase = next;
        ResetEvent(event.value);
        operation = {};
        operation.hEvent = event.value;
    }
    void BeginConnect() {
        Reset(Connect);
        if (ConnectNamedPipe(pipe.value, &operation)) { SetEvent(event.value); return; }
        const auto error = GetLastError();
        if (error == ERROR_PIPE_CONNECTED) SetEvent(event.value);
        else if (error != ERROR_IO_PENDING) Check(HRESULT_FROM_WIN32(error));
    }
    Action Receive() {
        if (phase == Connect) {
            Reset(Read);
            command = 0;
            DWORD read{};
            if (ReadFile(pipe.value, &command, sizeof(command), &read, &operation)) {
                SetEvent(event.value);
                return Action::None;
            }
            if (GetLastError() == ERROR_IO_PENDING) return Action::None;
        } else {
            DWORD read{};
            const bool received = GetOverlappedResult(pipe.value, &operation, &read, FALSE) &&
                read == sizeof(command) && (command <= static_cast<DWORD>(Action::History) ||
                command == static_cast<DWORD>(Action::Settings) || command == static_cast<DWORD>(Action::Previous));
            DisconnectNamedPipe(pipe.value);
            BeginConnect();
            return received ? static_cast<Action>(command) : Action::None;
        }
        DisconnectNamedPipe(pipe.value);
        BeginConnect();
        return Action::None;
    }
};
}

void TestShortcutBinding(PCWSTR base,UINT index,Action expected) {
    const auto path=std::wstring(base)+L".shortcut.ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    auto settings=DefaultSettings();
    settings.shortcuts.fill({});
    const Shortcut shortcut{MOD_CONTROL|MOD_ALT|MOD_SHIFT,VK_F13+index};
    settings.shortcuts[index]=shortcut;
    WriteSettingsFile(path,settings);
    Tray tray;
    tray.options=ReadSettingsFile(path);
    const auto id=index+1;
    if (tray.options.shortcuts!=settings.shortcuts || tray.RegisterShortcuts(tray.options) ||
        tray.HotkeyAction(id)!=expected) Check(E_FAIL);
    // Windows denies this chord to a second registration while the tray owns it.
    struct Conflict {
        HWND window=CreateWindowExW(0,L"STATIC",L"",WS_POPUP,0,0,0,0,nullptr,nullptr,nullptr,nullptr);
        ~Conflict() { if (window) DestroyWindow(window); }
    } other;
    if (!other.window) Check(E_FAIL);
    if (RegisterHotKey(other.window,1,shortcut.modifiers,shortcut.key)) Check(E_FAIL);
    settings.shortcuts[index]={};
    WriteSettingsFile(path,settings);
    tray.options=ReadSettingsFile(path);
    if (tray.options.shortcuts[index].key || tray.RegisterShortcuts(tray.options) ||
        tray.HotkeyAction(id)!=Action::None || !RegisterHotKey(other.window,1,shortcut.modifiers,shortcut.key)) Check(E_FAIL);
    settings.shortcuts[index]=shortcut;
    WriteSettingsFile(path,settings);
    tray.options=ReadSettingsFile(path);
    if (tray.RegisterShortcuts(tray.options)!=1 || tray.HotkeyAction(id)!=Action::None) Check(E_FAIL);
    if (!UnregisterHotKey(other.window,1)) Check(E_FAIL);
}
Action ParseAction(std::wstring command) {
    if (_wcsnicmp(command.c_str(), L"winshot://", 10) == 0) command.erase(0, 10);
    if (command.starts_with(L"--")) command.erase(0, 2);
    if (command.ends_with(L"/")) command.pop_back();
    const std::pair<std::wstring_view, Action> actions[]{
        {L"region",Action::Region},{L"window",Action::Window},{L"fullscreen",Action::Fullscreen},
        {L"all",Action::All},{L"all-in-one",Action::All},{L"ocr",Action::Ocr},
        {L"record",Action::Record},{L"color",Action::Color},{L"scroll",Action::Scroll},
        {L"quit",Action::Exit},{L"exit",Action::Exit},{L"history",Action::History},{L"previous",Action::Previous},{L"settings",Action::Settings}};
    for (const auto& [name, action] : actions) if (_wcsicmp(command.c_str(), name.data()) == 0) return action;
    if (!command.empty()) Check(E_INVALIDARG);
    return Action::None;
}

int RunTray(Action initial, const wchar_t* readyEvent, bool probe, Clock entry) {
    StartupTrace trace{entry};
    trace.Mark(StartupTrace::Entry);
    trace.Mark(StartupTrace::EntrySinceProcessCreation);
    UserAcl access;
    const auto name = PipeName(access, readyEvent);
    if (probe && initial != Action::None) return Forward(name, initial) ? 0 : 2;
    auto handle = CreateNamedPipeW(name.c_str(), PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_REJECT_REMOTE_CLIENTS, 1, 0, sizeof(DWORD), 0, &access.attributes);
    if (handle == INVALID_HANDLE_VALUE) return !probe && Forward(name, initial) ? 0 : 2;
    PipeServer server(handle);
    trace.Mark(StartupTrace::Pipe);
    if (initial == Action::Exit) return 0;
    Tray tray;
    tray.probe = probe;
    MSG initializeQueue{};
    PeekMessageW(&initializeQueue,nullptr,0,0,PM_NOREMOVE);
    tray.options = probe ? DefaultSettings() : TraySettings();
    const auto registrationFailures = tray.RegisterShortcuts(tray.options);
    trace.Mark(StartupTrace::Hotkeys);
    if (registrationFailures) {
        if (probe) return 6;
        tray.Error(L"Some shortcuts are already in use. You can still use the tray menu.");
    }
    Handle stop, ready, inputsReady;
    if (readyEvent) {
        const std::wstring probeName(readyEvent);
        stop.value = OpenEventW(SYNCHRONIZE, FALSE, (probeName + L".Stop").c_str());
        inputsReady.value = OpenEventW(EVENT_MODIFY_STATE, FALSE, (probeName + L".Inputs").c_str());
        ready.value = OpenEventW(EVENT_MODIFY_STATE, FALSE, readyEvent);
        if (!ready || !stop) return 7;
    }
    trace.Mark(StartupTrace::InputsReady);
    if (inputsReady && !SetEvent(inputsReady.value)) return 7;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    tray.restartMessage = RegisterWindowMessageW(L"TaskbarCreated");
    const auto instance = GetModuleHandleW(nullptr);
    constexpr auto className = L"WinShotX.Native.Host";
    const WNDCLASSW cls{CS_DBLCLKS, TrayProc, 0, 0, instance, nullptr, nullptr, nullptr, nullptr, className};
    if (!RegisterClassW(&cls)) return 3;
    tray.window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, className, L"WinShot X", WS_POPUP,
        0, 0, 0, 0, nullptr, nullptr, instance, &tray);
    if (!tray.window) return 4;
    SetAppWindowIcons(tray.window);
    trace.Mark(StartupTrace::Window);
    tray.PrepareIcon();
    IconStartup icon{trace, tray.icon, Handle{}};
    icon.thread.value = CreateThread(nullptr, 0, IconStartup::Add, &icon, 0, nullptr);
    if (!icon.thread) return 5;
    tray.Dispatch(initial);
    while (!tray.quit) {
        const HANDLE handles[]{server.event.value, icon.thread ? icon.thread.value : stop.value, stop.value};
        const DWORD count = 1 + static_cast<DWORD>(bool(icon.thread)) + static_cast<DWORD>(bool(stop));
        const auto reason = MsgWaitForMultipleObjectsEx(count, handles, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (reason == WAIT_OBJECT_0) tray.Dispatch(server.Receive());
        else if (icon.thread && reason == WAIT_OBJECT_0 + 1) {
            tray.iconAdded = icon.Succeeded();
            CloseHandle(icon.thread.value);
            icon.thread.value = nullptr;
            if (!tray.iconAdded) return 5;
            if (tray.restartPending) tray.RestoreIcon();
            if (tray.pendingError) tray.Error(tray.pendingError);
            if (ready) {
                trace.Mark(StartupTrace::Ready);
                trace.Publish(readyEvent);
                if (!SetEvent(ready.value)) return 7;
            }
        } else if (stop && reason == WAIT_OBJECT_0 + count - 1) break;
        else if (reason == WAIT_OBJECT_0 + count) {
            MSG message{};
            while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
                if (message.message == WM_QUIT) return 0;
                if (message.message == WM_HOTKEY && !message.hwnd) {
                    tray.Dispatch(tray.HotkeyAction(message.wParam));
                    continue;
                }
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        } else return 8;
    }
    return 0;
}
}
