#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <appmodel.h>
#include <shellapi.h>
#include <deque>
#include "Keys.h"
#include "Pipe.h"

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
enum Timer : UINT_PTR { Reload = 1, RetryWorker, ReadTimeout, RetryTray, RetryWatch, TrimWorkingSet };
const struct { const wchar_t* text; const wchar_t* command; } menuItems[] = {
    {L"Capture Region", L"capture-area"}, {L"Capture Window", L"capture-window"},
    {L"Capture Fullscreen", L"capture-fullscreen"}, {L"Scrolling Capture", L"scrolling"},
    {L"All-in-One", L"all-in-one"}, {L"Record Screen", L"record"},
    {L"Capture Text (OCR)", L"ocr"}, {L"Color Picker", L"pick-color"},
    {L"History", L"history"}, {L"Settings", L"settings"}, {L"Quit", L"exit"}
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
    std::deque<wstring> pending;
    ULONGLONG deadline{};
    bool closing = false, trayVisible = false, wantTray = false, packaged = false;
    UINT taskbarCreated{};
    NOTIFYICONDATAW icon{};
    vector<const wchar_t*> actions;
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
        for (UINT i = 0; i < ARRAYSIZE(menuItems); ++i) {
            if (i == 8 || i == 10) AppendMenuW(popup, MF_SEPARATOR, 0, nullptr);
            AppendMenuW(popup, MF_STRING, i + 1, menuItems[i].text);
        }
        POINT pt{};
        GetCursorPos(&pt);
        SetForegroundWindow(window);
        UINT item = TrackPopupMenu(popup, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, 0, window, nullptr);
        DestroyMenu(popup);
        PostMessageW(window, WM_NULL, 0, 0);
        if (item && item <= ARRAYSIZE(menuItems)) dispatch(menuItems[item - 1].command);
    }
    void unbind() {
        for (int id = 1; id <= static_cast<int>(actions.size()); ++id) UnregisterHotKey(window, id);
        actions.clear();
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
        // The worker may save its capture settings while exiting. Keep the
        // existing registrations live when their gestures have not changed.
        if (keys != configuredKeys) {
            unbind();
            for (const auto& key : keys)
                if (RegisterHotKey(window, static_cast<int>(actions.size()) + 1, key.modifiers, key.key))
                    actions.push_back(key.action);
            configuredKeys = std::move(keys);
        }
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
        if (GetTickCount64() < deadline) {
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
            const auto& cmd = pending.front();
            if (child && WaitForSingleObject(child, 0) == WAIT_OBJECT_0) childExited();
            DWORD error = delivery.start(workerPipe, cmd);
            if (error == ERROR_SUCCESS) return;
            if (!child && !closing && error == ERROR_FILE_NOT_FOUND && GetTickCount64() < deadline) {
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
            if (delivery.active()) pending.erase(pending.begin() + 1, pending.end());
            else pending.clear();
        }
        if (pending.empty() || closing) deadline = GetTickCount64() + 10000;
        pending.push_back(closing ? L"--quit" : cmd);
        pump();
    }
    LRESULT message(UINT msg, WPARAM w, LPARAM l) {
        if (msg == taskbarCreated && taskbarCreated) {
            trayVisible = false;
            tray(wantTray && !closing);
            return 0;
        }
        switch (msg) {
        case WM_HOTKEY:
            if (w && w <= actions.size()) dispatch(wstring(L"hotkey:") + actions[w - 1]);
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
            case RetryTray: tray(wantTray && !closing); break;
            case ReadTimeout: KillTimer(window, ReadTimeout); input.timeout(); break;
            case TrimWorkingSet:
                KillTimer(window, TrimWorkingSet);
                if (!child) SetProcessWorkingSetSizeEx(GetCurrentProcess(), SIZE_T(-1), SIZE_T(-1), 0);
                break;
            }
            return 0;
        case WM_CLOSE: dispatch(L"exit"); return 0;
        case WM_DESTROY:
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
        if (!commands.empty()) {
            pending.assign(commands.begin(), commands.end());
            deadline = GetTickCount64() + 10000;
            pump();
        }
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
            DWORD result = MsgWaitForMultipleObjectsEx(count, events, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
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
                        (!closing || pending.front() == L"--quit") && retryDelivery()) continue;
                    pending.pop_front();
                    if (!pending.empty()) deadline = GetTickCount64() + 10000;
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
