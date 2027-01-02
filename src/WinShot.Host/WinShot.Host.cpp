#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <appmodel.h>
#include <shellapi.h>
#include <deque>
#include <algorithm>
#include <wtsapi32.h>
#include "FrozenFrame.h"
#pragma comment(lib, "wtsapi32.lib")
#include "Keys.h"
#include "Pipe.h"
#include "../CaptureMenu.h"

namespace {
using std::wstring;
using std::vector;

wstring env(const wchar_t* key, wstring fallback = {}) {
    DWORD n = GetEnvironmentVariableW(key, nullptr, 0);
    if (!n) return fallback;
    wstring value(n, 0);
    value.resize(GetEnvironmentVariableW(key, value.data(), n));
    return value;
}

wstring fullPath(const wstring& path) {
    wchar_t shortPath[MAX_PATH];
    DWORD n = GetFullPathNameW(path.c_str(), ARRAYSIZE(shortPath), shortPath, nullptr);
    if (!n) return {};
    if (n < ARRAYSIZE(shortPath)) return wstring(shortPath, n);
    wstring result(n, 0);
    n = GetFullPathNameW(path.c_str(), n, result.data(), nullptr);
    if (!n || n >= result.size()) return {};
    result.resize(n);
    return result;
}

vector<wstring> parseArgs(int argc, wchar_t** argv) {
    vector<wstring> result;
    bool files = false;
    for (int i = 1; i < argc; ++i) {
        wstring arg = argv[i];
        if (!files && arg == L"--test-mode") {
            SetEnvironmentVariableW(L"WINSHOT_TEST_MODE", L"1");
            continue;
        }
        if (!files && (!_wcsicmp(arg.c_str(), L"--open") || !_wcsicmp(arg.c_str(), L"--edit"))) { files = true; continue; }
        if (!files && arg == L"--action") {
            if (++i < argc) result.push_back(argv[i]);
            break;
        }
        if (!files && (arg.find(L"--") == 0 || arg.find(L"scroll-region:") == 0 || _wcsnicmp(arg.c_str(), L"winshot:", 8) == 0 ||
            arg.find_first_of(L".\\/:") == arg.npos)) {
            result.push_back(arg);
            break;
        }
        if (!files && !_wcsnicmp(arg.c_str(), L"edit:", 5)) arg.erase(0, 5);
        files = true;
        result.push_back(L"edit:" + fullPath(arg));
    }
    return result;
}

bool quit(const wstring& cmd) {
    return cmd == L"--quit" || cmd == L"--exit" || cmd == L"exit" || cmd == L"quit" ||
        cmd == L"winshot://exit";
}

// Quote one Windows argv element, including backslashes before quotes.
wstring quote(const wstring& arg) {
    wstring s = L"\"";
    size_t slashes = 0;
    for (auto c : arg) {
        if (c == '\\') { ++slashes; continue; }
        s.append(c == '"' ? slashes * 2 + 1 : slashes, L'\\');
        s += c;
        slashes = 0;
    }
    s.append(slashes * 2, L'\\');
    return s + L"\"";
}

wstring siblingWorker() {
    wchar_t path[MAX_PATH];
    DWORD n = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
    wstring exe(path, n);
    if (n == ARRAYSIZE(path)) {
        exe.resize(32768);
        exe.resize(GetModuleFileNameW(nullptr, exe.data(), static_cast<DWORD>(exe.size())));
    }
    return exe.substr(0, exe.find_last_of(L'\\') + 1) + L"WinShot.exe";
}

bool launchWorker(const wstring& exe, wstring& line, bool packaged, PROCESS_INFORMATION& pi) {
    if (!packaged) {
        STARTUPINFOW startup{};
        startup.cb = sizeof(startup);
        return CreateProcessW(exe.c_str(), line.data(), nullptr, nullptr, FALSE,
            CREATE_NO_WINDOW, nullptr, nullptr, &startup, &pi) != FALSE;
    }

    // Desktop Bridge children can break away by default. Keep this worker in
    // the package so it shares settings, startup registration and the pipe name.
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &size);
    if (!size) return false;
    vector<unsigned char> storage(size);
    auto attributes = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
    if (!InitializeProcThreadAttributeList(attributes, 1, 0, &size)) return false;
    STARTUPINFOEXW startup{};
    startup.StartupInfo.cb = sizeof(startup);
    startup.lpAttributeList = attributes;
    DWORD policy = PROCESS_CREATION_DESKTOP_APP_BREAKAWAY_OVERRIDE;
    bool launched = UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_DESKTOP_APP_POLICY,
        &policy, sizeof(policy), nullptr, nullptr) && CreateProcessW(exe.c_str(), line.data(), nullptr,
        nullptr, FALSE, EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW, nullptr, nullptr, &startup.StartupInfo, &pi);
    DeleteProcThreadAttributeList(attributes);
    return launched;
}

int startManagedTray(const vector<wstring>& commands) {
    auto exe = siblingWorker();
    auto line = quote(exe);
    if (!commands.empty() && commands.front().find(L"edit:") == 0) {
        line += L" --open";
        for (const auto& cmd : commands) line += L" " + quote(cmd.substr(5));
    } else if (!commands.empty()) line += L" " + quote(quit(commands.front()) ? L"exit" : commands.front());
    if (!SetEnvironmentVariableW(L"WINSHOT_HOST_FALLBACK", L"1")) return 1;
    PROCESS_INFORMATION pi{};
    if (!launchWorker(exe, line, true, pi)) return 1;
    AllowSetForegroundWindow(pi.dwProcessId);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return 0;
}

constexpr UINT TrayMessage = WM_APP + 1;
enum Timer : UINT_PTR { Reload = 1, RetryWorker, ReadTimeout, RetryTray, RetryWatch, TrimWorkingSet, RetryKeys };
const struct { PCWSTR text; PCWSTR command; const char* icon; } menuItems[] = {
    {L"All-in-One", L"all-in-one", capture_menu::reticle},
    {L"Capture Area", L"capture-area", capture_menu::area},
    {L"Capture Previous Area", L"capture-previous", capture_menu::previous},
    {L"Capture Fullscreen", L"capture-fullscreen", capture_menu::display},
    {L"Capture Window", L"capture-window", capture_menu::window},
    {L"Capture Fullscreen (Self-Timer)", L"self-timer", capture_menu::timer},
    {L"Scrolling Capture", L"scrolling", capture_menu::scroll},
    {L"Record Screen", L"record", capture_menu::video},
    {L"Record Display\u2026", L"record-display", capture_menu::videoPlus},
    {L"Capture Text (OCR)", L"ocr", capture_menu::ocr},
    {L"Color Picker", L"pick-color", capture_menu::color},
    {L"Measure", L"measure", capture_menu::ruler},
    {L"Capture History", L"history", capture_menu::history},
    {L"Open Image\u2026", L"open-image", capture_menu::photo},
    {L"Restore Last Overlay", L"restore-last", capture_menu::restore},
    {L"Settings\u2026", L"settings", capture_menu::gear},
    {L"Quit WinShot", L"exit", capture_menu::power}
};

struct Hotkey {
    UINT modifiers, key;
    const wchar_t* action;

    bool operator==(const Hotkey& other) const {
        return modifiers == other.modifiers && key == other.key &&
            std::wstring_view(action) == other.action;
    }
};

class Host {
    HWND window{};
    HANDLE watcher = INVALID_HANDLE_VALUE;
    HANDLE child{};
    HostPipe input;
    WorkerDelivery delivery;
    wstring settingsPath, workerExe, workerPipe;
    std::deque<WorkerRequest> pending;
    ULONGLONG ackDeadline{};
    bool freezeEnabled = true, watchingSession = false;
    UINT retries{};
    bool closing = false, trayVisible = false, wantTray = false, packaged = false;
    UINT taskbarCreated{};
    NOTIFYICONDATAW icon{};
    vector<Hotkey> registered;
    vector<Hotkey> configuredKeys;

    void tray(bool visible) {
        KillTimer(window, RetryTray);
        if (!visible && trayVisible) {
            if (Shell_NotifyIconW(NIM_DELETE, &icon)) {
                if (HANDLE done = OpenEventW(EVENT_MODIFY_STATE, FALSE, env(L"WINSHOT_TRAY_REMOVED_EVENT").c_str())) {
                    SetEvent(done);
                    CloseHandle(done);
                }
            }
            trayVisible = false;
        }
        if (visible && !trayVisible) {
            // Explorer may not have started yet. Avoid loading the shell until
            // there is a notification area to receive the icon.
            if (FindWindowW(L"Shell_TrayWnd", nullptr)) {
                if (!icon.hIcon)
                    icon.hIcon = static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(1),
                        IMAGE_ICON, GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0));
                trayVisible = icon.hIcon && Shell_NotifyIconW(NIM_ADD, &icon);
                if (!trayVisible) SetTimer(window, RetryTray, 3000, nullptr);
            }
            if (trayVisible && env(L"WINSHOT_TEST_MODE") == L"1")
                SetPropW(window, L"WinShot.TrayAdded", reinterpret_cast<HANDLE>(1));
        }
    }
    void menu() {
        HMENU popup = CreatePopupMenu();
        if (!popup) return;
        const auto background = CreateSolidBrush(RGB(38,38,40));
        MENUINFO theme{sizeof(theme)};
        theme.fMask = MIM_BACKGROUND;
        theme.hbrBack = background;
        SetMenuInfo(popup, &theme);
        for (UINT i = 0; i < ARRAYSIZE(menuItems); ++i) {
            if (i == 7 || i == 12 || i == 15) AppendMenuW(popup, MF_SEPARATOR, 0, nullptr);
            MENUITEMINFOW row{sizeof(row)};
            row.fMask = MIIM_ID | MIIM_FTYPE | MIIM_STRING;
            row.wID = i + 1;
            row.fType = MFT_OWNERDRAW;
            row.dwTypeData = const_cast<LPWSTR>(menuItems[i].text);
            InsertMenuItemW(popup, GetMenuItemCount(popup), TRUE, &row);
        }
        POINT pt{};
        GetCursorPos(&pt);
        SetForegroundWindow(window);
        UINT item = TrackPopupMenu(popup, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, 0, window, nullptr);
        DestroyMenu(popup);
        DeleteObject(background);
        PostMessageW(window, WM_NULL, 0, 0);
        if (item && item <= ARRAYSIZE(menuItems)) dispatch(menuItems[item - 1].command);
    }
    void unbind() {
        KillTimer(window, RetryKeys);
        for (size_t i=0; i<registered.size(); ++i)
            if (registered[i].action) UnregisterHotKey(window, static_cast<int>(i+1));
        registered.clear();
    }
    void reconcile(bool restart = true) {
        KillTimer(window, RetryKeys);
        if (closing) return;
        if (restart) retries = 0;
        auto sameGesture = [](const Hotkey& a, const Hotkey& b) {
            return a.key == b.key && a.modifiers == b.modifiers;
        };
        for (size_t i=0; i<registered.size(); ++i) {
            auto& live = registered[i];
            if (!live.action) continue;
            auto wanted = std::find_if(configuredKeys.begin(),configuredKeys.end(),
                [&](auto& key){ return sameGesture(key,live); });
            if (wanted!=configuredKeys.end()) live.action = wanted->action;
            else {
                UnregisterHotKey(window,static_cast<int>(i+1));
                live = {};
            }
        }
        bool failed = false;
        for (const auto& key : configuredKeys) {
            if (std::any_of(registered.begin(),registered.end(),
                [&](auto& live){ return live.action && sameGesture(live,key); })) continue;
            size_t i = 0;
            while (i<registered.size() && registered[i].action) ++i;
            if (!RegisterHotKey(window,static_cast<int>(i+1),key.modifiers,key.key)) {
                failed = true;
                continue;
            }
            if (i==registered.size()) registered.push_back(key);
            else registered[i] = key;
        }
        // Only unresolved shortcuts need unlock notifications. Avoid the
        // session service connection in the normal, fully registered host.
        if (failed && !watchingSession)
            watchingSession = WTSRegisterSessionNotification(window,NOTIFY_FOR_THIS_SESSION)!=FALSE;
        else if (!failed && watchingSession) {
            WTSUnRegisterSessionNotification(window);
            watchingSession = false;
        }
        if (failed && retries<5) SetTimer(window,RetryKeys,500u << retries++,nullptr);
    }
    void reload(bool initial) {
        settings::Config config;
        if (!settings::read(settingsPath, config)) {
            if (!initial) return;
            config = {};
            if (!settings::read(settingsPath + L".bak", config)) {
                config = {};
                if (!settings::read(settingsPath + L".bak2", config)) config = {};
            }
        }
        vector<Hotkey> keys;
        for (auto list : { &config.fields, &config.shortcuts }) {
            for (auto& binding : *list) {
                UINT mods;
                UINT vk = parseGesture(binding.gesture, mods);
                if (vk) keys.push_back({mods, vk, binding.action});
            }
        }
        configuredKeys = std::move(keys);
        reconcile();
        freezeEnabled = config.freeze;
        wantTray = config.tray && env(L"WINSHOT_NO_TRAY") != L"1";
        tray(wantTray);
    }
    void watch() {
        auto dir = settingsPath.substr(0, settingsPath.find_last_of(L"\\/"));
        watcher = FindFirstChangeNotificationW(dir.c_str(), FALSE,
            FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE);
        if (watcher == INVALID_HANDLE_VALUE) SetTimer(window, RetryWatch, 2000, nullptr);
        else KillTimer(window, RetryWatch);
    }
    bool spawn() {
        wstring line = quote(workerExe) + L" --worker";
        PROCESS_INFORMATION pi{};
        if (!launchWorker(workerExe, line, packaged, pi)) return false;
        AllowSetForegroundWindow(pi.dwProcessId);
        CloseHandle(pi.hThread);
        child = pi.hProcess;
        return true;
    }
    void childExited() {
        CloseHandle(child);
        child = nullptr;
        SetTimer(window, TrimWorkingSet, 1000, nullptr);
    }
    bool retryDelivery() {
        if (GetTickCount64() < pending.front().deadline) {
            SetTimer(window, RetryWorker, 15, nullptr);
            return true;
        }
        OutputDebugStringW(L"WinShot worker pipe timed out\n");
        return false;
    }
    void pump() {
        KillTimer(window, RetryWorker);
        if (delivery.active()) return;
        while (!pending.empty()) {
            auto& request = pending.front();
            if (GetTickCount64() >= request.deadline) { pending.pop_front(); continue; }
            if (child && WaitForSingleObject(child, 0) == WAIT_OBJECT_0) childExited();
            DWORD error = delivery.start(workerPipe, request.command, request.header);
            if (error == ERROR_SUCCESS) {
                ackDeadline = (std::min)(request.deadline,GetTickCount64()+750);
                return;
            }
            if (!child && !closing && error == ERROR_FILE_NOT_FOUND && GetTickCount64() < pending.front().deadline) {
                if (!spawn()) OutputDebugStringW(L"Could not launch WinShot worker\n");
            }
            if (child || !closing || error == ERROR_PIPE_BUSY) {
                // Wait for startup or for the retiring worker to release its instance.
                if (retryDelivery()) return;
            }
            pending.pop_front();
        }
        if (closing) DestroyWindow(window);
    }
    void dispatch(const wstring& cmd) {
        if (closing || cmd.empty()) return;
        if (quit(cmd)) {
            closing = true;
            unbind();
            tray(false);
            delivery.cancel();
            pending.clear();
        }
        auto& request = pending.emplace_back(closing ? L"--quit" : cmd,closing ? 350u : 10000u);
        auto action = std::wstring_view(cmd);
        if (action.substr(0,7)==L"hotkey:") action.remove_prefix(7);
        // A warm worker already has a resident duplication device. Never freeze
        // its selector on a replacement key, or a delayed/live capture.
        if ((freezeEnabled || action==L"capture-fullscreen") && !child && pending.size()==1 &&
            (action==L"capture-area" || action==L"capture-window" || action==L"capture-window-background" ||
             action==L"all-in-one" || action==L"ocr" || action==L"measure" || action==L"capture-fullscreen")) {
            bool test = env(L"WINSHOT_TEST_MODE")==L"1";
            if ((!test || env(L"WINSHOT_TEST_FREEZE")==L"1") && request.freeze(test) && test) {
                LARGE_INTEGER now{};
                QueryPerformanceCounter(&now);
                SetPropW(window,L"WinShot.Frozen",reinterpret_cast<HANDLE>(now.QuadPart));
            }
        }
        if (!request.header.empty()) request.header += L"|";
        pump();
    }
    LRESULT message(UINT msg, WPARAM w, LPARAM l) {
        if (msg == taskbarCreated && taskbarCreated) {
            trayVisible = false;
            tray(wantTray && !closing);
            return 0;
        }
        switch (msg) {
        case WM_MEASUREITEM: {
            auto& row = *reinterpret_cast<MEASUREITEMSTRUCT*>(l);
            if (row.CtlType != ODT_MENU) return FALSE;
            const auto dpi = GetDpiForWindow(window);
            row.itemWidth = MulDiv(274, dpi, 96);
            row.itemHeight = MulDiv(29, dpi, 96);
            return TRUE;
        }
        case WM_DRAWITEM: {
            const auto& row = *reinterpret_cast<DRAWITEMSTRUCT*>(l);
            if (row.CtlType != ODT_MENU || !row.itemID || row.itemID > ARRAYSIZE(menuItems)) return FALSE;
            auto box = row.rcItem;
            auto brush = CreateSolidBrush(row.itemState & ODS_SELECTED ? RGB(10,115,224) : RGB(38,38,40));
            FillRect(row.hDC, &box, brush);
            DeleteObject(brush);
            box.left += (box.bottom-box.top)/3;
            const auto& entry = menuItems[row.itemID-1];
            capture_menu::Draw(row.hDC, box, entry.icon);
            SetBkMode(row.hDC, TRANSPARENT);
            SetTextColor(row.hDC, RGB(246,246,248));
            DrawTextW(row.hDC, entry.text, -1, &box, DT_SINGLELINE | DT_VCENTER);
            return TRUE;
        }
        case WM_HOTKEY:
            if (w && w <= registered.size() && registered[w-1].action)
                dispatch(wstring(L"hotkey:") + registered[w-1].action);
            return 0;
        case WM_DISPLAYCHANGE: reconcile(); return 0;
        case WM_WTSSESSION_CHANGE:
            if (w==WTS_SESSION_UNLOCK) reconcile();
            return 0;
        case TrayMessage:
            if (l == WM_RBUTTONUP) menu();
            if (l == WM_LBUTTONDBLCLK) dispatch(L"tray-double-click");
            return 0;
        case WM_TIMER:
            switch (w) {
            case Reload: KillTimer(window, Reload); if (!closing) reload(false); break;
            case RetryWatch: watch(); if (!closing) reload(false); break;
            case RetryWorker: pump(); break;
            case RetryKeys: reconcile(false); break;
            case RetryTray: tray(wantTray && !closing); break;
            case ReadTimeout: KillTimer(window, ReadTimeout); input.timeout(); break;
            case TrimWorkingSet:
                KillTimer(window, TrimWorkingSet);
                if (!child) {
                    HEAP_OPTIMIZE_RESOURCES_INFORMATION optimize{HEAP_OPTIMIZE_RESOURCES_CURRENT_VERSION,0};
                    HeapSetInformation(nullptr,HeapOptimizeResources,&optimize,sizeof(optimize));
                    SetProcessWorkingSetSizeEx(GetCurrentProcess(), SIZE_T(-1), SIZE_T(-1), 0);
                }
                break;
            }
            return 0;
        case WM_CLOSE: dispatch(L"exit"); return 0;
        case WM_DESTROY:
            if (watchingSession) WTSUnRegisterSessionNotification(window);
            unbind();
            tray(false);
            PostQuitMessage(0);
            return 0;
        }
        return DefWindowProcW(window, msg, w, l);
    }
    static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
        auto self = reinterpret_cast<Host*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        if (msg == WM_NCCREATE) {
            self = static_cast<Host*>(reinterpret_cast<CREATESTRUCTW*>(l)->lpCreateParams);
            self->window = hwnd;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        }
        return self ? self->message(msg, w, l) : DefWindowProcW(hwnd, msg, w, l);
    }
public:
    ~Host() {
        if (watcher != INVALID_HANDLE_VALUE) FindCloseChangeNotification(watcher);
        if (child) CloseHandle(child);
        if (icon.hIcon) DestroyIcon(icon.hIcon);
    }
    int run(HINSTANCE module, const wstring& pipe, const vector<wstring>& commands, bool inPackage, LONGLONG started) {
        packaged = inPackage;
        workerPipe = pipe;
        if (!input.start(pipe + L".Host")) return 2;
        LARGE_INTEGER pipeReady, windowReady, readyAt, frequency;
        QueryPerformanceCounter(&pipeReady);
        workerExe = env(L"WINSHOT_WORKER_EXE");
        if (workerExe.empty()) workerExe = siblingWorker();
        settingsPath = fullPath(env(L"WINSHOT_SETTINGS_PATH", env(L"APPDATA") + L"\\WinShot\\settings.json"));
        WNDCLASSW wc{};
        wc.lpfnWndProc = proc;
        wc.hInstance = module;
        wc.lpszClassName = L"WinShot.Host";
        if (!RegisterClassW(&wc) || !CreateWindowExW(WS_EX_TOOLWINDOW, wc.lpszClassName, L"WinShot.Host",
            WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, module, this)) return 3;
        QueryPerformanceCounter(&windowReady);
        taskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");
        icon.cbSize = sizeof(icon);
        icon.hWnd = window;
        icon.uID = 1;
        icon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        icon.uCallbackMessage = TrayMessage;
        wcscpy_s(icon.szTip, L"WinShot");
        watch();
        reload(true);
        SetTimer(window, TrimWorkingSet, 1000, nullptr);
        if (HANDLE ready = OpenEventW(EVENT_MODIFY_STATE, FALSE, env(L"WINSHOT_READY_EVENT").c_str())) {
            QueryPerformanceCounter(&readyAt);
            QueryPerformanceFrequency(&frequency);
            auto microseconds = [&](LONGLONG from, LONGLONG to) {
                return reinterpret_cast<HANDLE>((to - from) * 1000000 / frequency.QuadPart);
            };
            SetPropW(window, L"WinShot.Start.Pipe", microseconds(started, pipeReady.QuadPart));
            SetPropW(window, L"WinShot.Start.Window", microseconds(pipeReady.QuadPart, windowReady.QuadPart));
            SetPropW(window, L"WinShot.Start.Settings", microseconds(windowReady.QuadPart, readyAt.QuadPart));
            SetEvent(ready);
            CloseHandle(ready);
        }
        for (const auto& command : commands) dispatch(command);
        // Only first launch needs a welcome window. Subsequent logons stay native.
        if (commands.empty() && env(L"WINSHOT_TEST_MODE") != L"1" &&
            GetFileAttributesW(settingsPath.c_str()) == INVALID_FILE_ATTRIBUTES)
            dispatch(L"welcome");
        for (;;) {
            HANDLE events[4] = {input.event()};
            DWORD count = 1;
            DWORD changeIndex = count;
            if (watcher != INVALID_HANDLE_VALUE) events[count++] = watcher;
            DWORD childIndex = count;
            if (child) events[count++] = child;
            DWORD deliveryIndex = count;
            if (delivery.active()) events[count++] = delivery.event();
            const auto now = GetTickCount64();
            if (delivery.active() && now >= ackDeadline) {
                delivery.cancel();
                if (closing || ++pending.front().attempts >= 2) pending.pop_front();
                else pending.front().deadline = (std::min)(pending.front().deadline, now + 1000);
                pump();
                continue;
            }
            DWORD wait = delivery.active() ? static_cast<DWORD>(ackDeadline-now) : INFINITE;
            DWORD result = MsgWaitForMultipleObjectsEx(count, events, wait, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            if (result == WAIT_FAILED) { DestroyWindow(window); return 4; }
            if (result == WAIT_OBJECT_0) dispatch(input.poll(window, ReadTimeout));
            if (childIndex != deliveryIndex && result == WAIT_OBJECT_0 + childIndex) {
                childExited();
                if (!pending.empty()) pump();
            }
            if (deliveryIndex < count && result == WAIT_OBJECT_0 + deliveryIndex) {
                auto delivered = delivery.poll();
                if (delivered != WorkerDelivery::Result::Pending) {
                    if (delivered == WorkerDelivery::Result::Rejected &&
                        !closing && retryDelivery()) continue;
                    pending.pop_front();
                    pump();
                }
            }
            if (changeIndex != childIndex && result == WAIT_OBJECT_0 + changeIndex) {
                if (!FindNextChangeNotification(watcher)) {
                    FindCloseChangeNotification(watcher);
                    watch();
                }
                SetTimer(window, Reload, 150, nullptr);
            }
            MSG msg;
            while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
                if (msg.message == WM_QUIT) return 0;
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }
};
}

int wmain(int argc, wchar_t** argv) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    LARGE_INTEGER started;
    QueryPerformanceCounter(&started);
    auto commands = parseArgs(argc, argv);
    wchar_t family[PACKAGE_FAMILY_NAME_MAX_LENGTH + 1]{};
    UINT32 length = ARRAYSIZE(family);
    wstring suffix;
    // The sparse Explorer extension shares the portable install's tray.
    if (GetCurrentPackageFamilyName(&length, family) == ERROR_SUCCESS && _wcsnicmp(family, L"WinShot.Explorer_", 17))
        suffix = wstring(L".") + family;
    auto instance = env(L"WINSHOT_HOST_INSTANCE", L"Local\\WinShot_Host_SingleInstance" + suffix);
    auto name = env(L"WINSHOT_PIPE_NAME", L"WinShot.Commands.Worker" + suffix);
    if (env(L"WINSHOT_TEST_MODE") == L"1" && (env(L"WINSHOT_SETTINGS_PATH").empty() ||
        name == L"WinShot.Commands.Worker" + suffix || instance == L"Local\\WinShot_Host_SingleInstance" + suffix)) return 6;
    if (!suffix.empty() && env(L"WINSHOT_TEST_MODE") != L"1") {
        if (HANDLE fallback = OpenMutexW(SYNCHRONIZE, FALSE, (L"WinShot-SingleInstance" + suffix).c_str())) {
            CloseHandle(fallback);
            return startManagedTray(commands);
        }
    }
    auto pipe = L"\\\\.\\pipe\\" + name;
    HANDLE mutex = CreateMutexW(nullptr, FALSE, instance.c_str());
    if (!mutex) return 1;
    int result = 0;
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        for (const auto& cmd : commands) {
            int tries = 0;
            while (!sendLine(pipe + L".Host", cmd)) {
                if (++tries == 100) { result = 5; break; }
                Sleep(10);
            }
        }
    } else if (commands.empty() || !quit(commands.front())) {
        result = Host().run(GetModuleHandleW(nullptr), pipe, commands, !suffix.empty(), started.QuadPart);
    }
    CloseHandle(mutex);
    // These failures happen before any command is delivered to the worker.
    if (!suffix.empty() && env(L"WINSHOT_TEST_MODE") != L"1" && (result == 2 || result == 3))
        return startManagedTray(commands);
    return result;
}
