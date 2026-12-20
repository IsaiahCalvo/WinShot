#include "native.hpp"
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
    {Action::Fullscreen,L"Copy full desktop", '2'}, {Action::Record,L"Record region", '3'},
    {Action::Ocr,L"Copy text", '4'}, {Action::Color,L"Pick color", '5'},
    {Action::Scroll,L"Scrolling capture", '6'},
    {Action::All,L"All-in-one", '7'}, {Action::Window,L"Capture window", '8'},
    {Action::History,L"History", 0}, {Action::Settings,L"Settings", 0}, {Action::Exit,L"Exit", 0}};

struct UserAcl {
    std::wstring sid;
    SECURITY_ATTRIBUTES attributes{sizeof(attributes)};
    UserAcl() {
        HANDLE raw{};
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw)) Check(HRESULT_FROM_WIN32(GetLastError()));
        Handle token(raw);
        DWORD bytes{};
        GetTokenInformation(token.value, TokenUser, nullptr, 0, &bytes);
        std::vector<std::uint8_t> storage(bytes);
        if (!GetTokenInformation(token.value, TokenUser, storage.data(), bytes, &bytes))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        PWSTR str{};
        if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(storage.data())->User.Sid, &str))
            Check(HRESULT_FROM_WIN32(GetLastError()));
        struct Local { HLOCAL value; ~Local() { LocalFree(value); } } cleanup{str};
        sid = str;
        const auto sddl = L"D:P(A;;GA;;;" + sid + L")";
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.c_str(), SDDL_REVISION_1,
            &attributes.lpSecurityDescriptor, nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    ~UserAcl() { LocalFree(attributes.lpSecurityDescriptor); }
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
        if (probe) {
            icon.uFlags |= NIF_STATE;
            icon.dwState = icon.dwStateMask = NIS_HIDDEN;
        }
        icon.uCallbackMessage = TrayEvent;
        icon.hIcon = LoadIconW(nullptr, IDI_APPLICATION);
        wcscpy_s(icon.szTip, L"WinShot X");
    }
    void RestoreIcon() {
        if (iconAdded) Shell_NotifyIconW(NIM_ADD, &icon);
        else restartPending = true;
    }
    HMENU Menu() {
        if (menu) return menu;
        menu = CreatePopupMenu();
        if (!menu) return nullptr;
        for (UINT i = 0; i < std::size(Commands); ++i) {
            const auto& command = Commands[i];
            wchar_t text[80]{};
            if (hotkeys[i]) swprintf_s(text, L"%s\t%s", command.label, ShortcutText(options.shortcuts[i]).c_str());
            else wcscpy_s(text, command.label);
            AppendMenuW(menu, MF_STRING, i + 1, text);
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
            hotkeys[i] = RegisterHotKey(nullptr,i+1,key.modifiers|MOD_NOREPEAT,key.key) != FALSE;
            if (!hotkeys[i]) ++failed;
        }
        return failed;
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
                auto next = options;
                if (EditSettings(window,next)) {
                    if (RegisterShortcuts(next)) {
                        RegisterShortcuts(options);
                        MessageBoxW(window,L"One or more shortcuts are already in use. Choose a different shortcut.",
                            L"WinShot X Settings",MB_ICONWARNING);
                    } else {
                        try { StoreSettings(next); }
                        catch (...) { RegisterShortcuts(options); throw; }
                        options = next;
                        Settings() = std::move(next);
                        if (menu) { DestroyMenu(menu); menu = nullptr; }
                    }
                }
                busy = false;
                return;
            }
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
            auto selection = action == Action::Fullscreen ? Selection{desktop->bounds, action} : Select(*desktop, action);
            switch (selection.action) {
            case Action::None: break;
            case Action::Record: Record(*desktop, window, selection.area); break;
            case Action::Color: {
                const auto x = selection.area.left, y = selection.area.top;
                auto sample = desktop->Crop(selection.area);
                Image loupe{16, 16, std::vector<BYTE>(16*16*4, 255)};
                RECT tile{x-8,y-8,x+8,y+8}, visible{};
                if (IntersectRect(&visible, &tile, &desktop->bounds)) {
                    const auto pixels = desktop->Crop(visible);
                    for (UINT row = 0; row < pixels.height; ++row)
                        memcpy(loupe.pixels.data() + (size_t(visible.top-tile.top+row)*16 + visible.left-tile.left)*4,
                            pixels.pixels.data() + size_t(row)*pixels.width*4, pixels.width*4);
                }
                PresentColor(std::move(sample), std::move(loupe));
                break;
            }
            case Action::Scroll: CaptureScroll(*desktop, window, selection.area); break;
            case Action::Ocr: {
                const auto text = Recognize(desktop->Crop(selection.area));
                if (text.empty()) Error(L"No text found in the selection.");
                else CopyText(window, text);
                break;
            }
            case Action::Copy:
            case Action::Fullscreen: CopyImage(window, desktop->Crop(selection.area)); break;
            case Action::Edit: Edit(desktop->Crop(selection.area)); break;
            case Action::Save: SaveFlatImage(window, desktop->Crop(selection.area)); break;
            case Action::Pin: Pin(desktop->Crop(selection.area)); break;
            default: QuickAccess(desktop->Crop(selection.area)); break;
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
    if (message == WM_HOTKEY && wp > 0 && wp <= std::size(Commands)) {
        tray->Dispatch(Commands[wp - 1].action);
        return 0;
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
                read == sizeof(command) && command <= static_cast<DWORD>(Action::History);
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

Action ParseAction(std::wstring command) {
    if (_wcsnicmp(command.c_str(), L"winshot://", 10) == 0) command.erase(0, 10);
    if (command.starts_with(L"--")) command.erase(0, 2);
    if (command.ends_with(L"/")) command.pop_back();
    const std::pair<std::wstring_view, Action> actions[]{
        {L"region",Action::Region},{L"window",Action::Window},{L"fullscreen",Action::Fullscreen},
        {L"all",Action::All},{L"all-in-one",Action::All},{L"ocr",Action::Ocr},
        {L"record",Action::Record},{L"color",Action::Color},{L"scroll",Action::Scroll},
        {L"quit",Action::Exit},{L"exit",Action::Exit},{L"history",Action::History}};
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
    tray.options = probe ? DefaultSettings() : Settings();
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
    tray.restartMessage = RegisterWindowMessageW(L"TaskbarCreated");
    const auto instance = GetModuleHandleW(nullptr);
    constexpr auto className = L"WinShotX.Native.Host";
    const WNDCLASSW cls{CS_DBLCLKS, TrayProc, 0, 0, instance, nullptr, nullptr, nullptr, nullptr, className};
    if (!RegisterClassW(&cls)) return 3;
    tray.window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, className, L"WinShot X", WS_POPUP,
        0, 0, 0, 0, nullptr, nullptr, instance, &tray);
    if (!tray.window) return 4;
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
                if (message.message == WM_HOTKEY && !message.hwnd && message.wParam > 0 &&
                    message.wParam <= std::size(Commands)) {
                    tray.Dispatch(Commands[message.wParam-1].action);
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
