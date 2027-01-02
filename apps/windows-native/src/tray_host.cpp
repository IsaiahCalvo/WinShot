#include "chrome.hpp"
#include "settings.hpp"
#include <cwctype>
#include <wtsapi32.h>
#include <utility>
#pragma comment(lib,"wtsapi32.lib")
#include <iterator>
#include <shellapi.h>
#include <sddl.h>
#include <roapi.h>
#include <dwmapi.h>
#include <cwchar>
#include <string_view>
#include <cstring>

#include "../../../src/CaptureMenu.h"

namespace ws {
namespace {
constexpr UINT TrayEvent = WM_APP + 1;
constexpr UINT TrayId = 1;
constexpr UINT DrainReplacement = WM_APP+8;
constexpr UINT_PTR IdleGraphics = 0x7ffffff0;
constexpr UINT IdleMs = 8000;
bool HasCaptureWindows() {
    bool active=false;
    EnumThreadWindows(GetCurrentThreadId(),[](HWND hwnd,LPARAM data)->BOOL {
        wchar_t name[80]{};
        GetClassNameW(hwnd,name,int(std::size(name)));
        if (wcscmp(name,L"WinShotX.Native.Editor") && wcscmp(name,L"WinShotX.Native.CaptureCard")) return TRUE;
        *reinterpret_cast<bool*>(data)=true;
        return FALSE;
    },reinterpret_cast<LPARAM>(&active));
    return active;
}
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
struct Command { Action action; const wchar_t* label; UINT key; const char* glyph; };
constexpr Command Commands[]{
    {Action::Region,L"Capture Area",'1',capture_menu::area},
    {Action::Fullscreen,L"Capture Fullscreen",'2',capture_menu::display},
    {Action::Record,L"Record Screen",'3',capture_menu::video},
    {Action::Ocr,L"Capture Text (OCR)",'4',capture_menu::ocr},
    {Action::Color,L"Color Picker",'5',capture_menu::color},
    {Action::Scroll,L"Scrolling Capture",'6',capture_menu::scroll},
    {Action::All,L"All-in-One",'7',capture_menu::reticle},
    {Action::Window,L"Capture Window",'8',capture_menu::window},
    {Action::History,L"Capture History",0,capture_menu::history},
    {Action::Previous,L"Capture Previous Area",0,capture_menu::previous},
    {Action::Measure,L"Measure",0,capture_menu::ruler},
    {Action::Settings,L"Settings\u2026",0,capture_menu::gear},
    {Action::Exit,L"Quit WinShot",0,capture_menu::power},
    {Action::TogglePins,L"Toggle pin visibility",0,capture_menu::pin},
    {Action::ClosePins,L"Close all pins",0,capture_menu::pin},
    {Action::SelfTimer,L"Capture Fullscreen (Self-Timer)",0,capture_menu::timer},
    {Action::LoadClipboard,L"Load clipboard image",0,capture_menu::clipboard},
    {Action::PinLast,L"Pin last capture",0,capture_menu::pin}};

constexpr UINT MenuOpen=39,MenuTitle=40;
constexpr UINT MenuRestoreCapture=41,MenuPinLast=42,MenuPinFile=43,MenuRecentFirst=1000;
constexpr PCWSTR RecentCommands[]{L"Restore to Quick Access",L"Edit",L"Copy",L"Pin to screen",L"Show in folder"};
constexpr UINT MenuOrder[]{7,1,10,2,8,16,6,0,3,4,5,11,0,9,MenuOpen,17,14,15,0,12,13};
constexpr UINT CommandFromShortcut(UINT index) { return index<11 ? index : index+2; }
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

bool InputDesktopBlocked() {
    const auto input=OpenInputDesktop(0,FALSE,DESKTOP_READOBJECTS);
    if (!input) return true;
    wchar_t visible[256]{}, own[256]{};
    DWORD size{};
    const bool named=GetUserObjectInformationW(input,UOI_NAME,visible,sizeof(visible),&size) &&
        GetUserObjectInformationW(GetThreadDesktop(GetCurrentThreadId()),UOI_NAME,own,sizeof(own),&size);
    CloseDesktop(input);
    return named && wcscmp(visible,own)!=0;
}

struct Tray {
    HWND window{};
    NOTIFYICONDATAW icon{sizeof(NOTIFYICONDATAW)};
    UINT restartMessage{};
    bool busy{}, probe{}, quit{}, apartment{}, iconAdded{}, restartPending{};
    std::unique_ptr<Desktop> desktop;
    SelectorDispatch selector;
    CaptureCommand replacement{};
    bool stale{};
    void Invalidate() {
        stale=true;
        selector.interrupted=true;
        if (!busy && !recording.controls) desktop.reset();
        // Sent broadcasts can run inside GetMessage without returning a queued
        // message. Wake the modal selector so it observes the interruption.
        if (busy && window) PostMessageW(window,WM_NULL,0,0);
    }
    void ReleaseIdle() {
        if (busy || recording.controls || HasCaptureWindows()) return;
        if (window) KillTimer(window,IdleGraphics);
        desktop.reset();
        ReleaseUiGraphics();
        // Match the resident host: discard cold pages only after the windows,
        // snapshots and cached GPU readback resources have been released.
        HEAP_OPTIMIZE_RESOURCES_INFORMATION optimize{HEAP_OPTIMIZE_RESOURCES_CURRENT_VERSION,0};
        HeapSetInformation(nullptr,HeapOptimizeResources,&optimize,sizeof(optimize));
        SetProcessWorkingSetSizeEx(GetCurrentProcess(),SIZE_T(-1),SIZE_T(-1),0);
    }
    void FinishDispatch() {
        busy=false;
        if (stale && !recording.controls) desktop.reset();
        if (!window || quit) return;
        SetTimer(window,IdleGraphics,IdleMs,nullptr);
        if (replacement.action!=Action::None) PostMessageW(window,DrainReplacement,0,0);
    }
    bool hotkeys[std::size(Commands)]{};
    NativeSettings options;
    RECT previous{};
    RecordingSession recording;
    HMENU menu{};
    std::vector<std::pair<UINT_PTR,CaptureCommand>> scheduled;
    UINT_PTR nextTimer{};
    ~Tray() {
        DrainScreenshotJobs(true);
        ReleaseUiGraphics();
        for (UINT i = 0; i < std::size(Commands); ++i)
            if (hotkeys[i]) UnregisterHotKey(nullptr, i + 1);
        if (window) {
            WTSUnRegisterSessionNotification(window);
            RemovePropW(window,L"WinShotX.BalloonVisible");
            RemovePropW(window,L"WinShotX.LastShutter");
            if (iconAdded) Shell_NotifyIconW(NIM_DELETE, &icon);
            DestroyWindow(window);
        }
        if (menu) DestroyMenu(menu);
        CloseFeedback();
        DeleteOwnedTemporaries();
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
        if (menu) {
            EnableMenuItem(menu,MenuRestoreCapture,MF_BYCOMMAND|(CanRestoreCapture() ? MF_ENABLED : MF_GRAYED));
            return menu;
        }
        menu = CreatePopupMenu();
        if (!menu) return nullptr;
        AppendMenuW(menu,MF_OWNERDRAW|MF_DISABLED,MenuTitle, nullptr);
        AppendMenuW(menu,MF_SEPARATOR,0,nullptr);
        for (const auto id : MenuOrder) {
            if (!id) AppendMenuW(menu,MF_SEPARATOR,0,nullptr);
            else AppendMenuW(menu,MF_OWNERDRAW,id,nullptr);
            if (id==MenuOpen) {
                wchar_t label[]=L"Restore Last Overlay";
                const MENUITEMINFOW restore{sizeof(restore),MIIM_ID|MIIM_FTYPE|MIIM_STATE|MIIM_STRING,
                    MFT_OWNERDRAW,UINT(CanRestoreCapture() ? MFS_ENABLED : MFS_DISABLED),MenuRestoreCapture,
                    nullptr,nullptr,nullptr,0,label,0,nullptr};
                InsertMenuItemW(menu,GetMenuItemCount(menu),TRUE,&restore);
            }
        }
        InsertMenuW(menu,GetMenuItemCount(menu)-3,MF_BYPOSITION|MF_OWNERDRAW,MenuPinLast,nullptr);
        InsertMenuW(menu,GetMenuItemCount(menu)-3,MF_BYPOSITION|MF_OWNERDRAW,MenuPinFile,nullptr);
        return menu;
    }
    UINT TrackMenu(POINT point) {
        if (recording.controls) {
            const auto controls=CreatePopupMenu();
            if (!controls) return 0;
            AppendMenuW(controls,MF_STRING,1,recording.paused ? L"Resume recording" : L"Pause recording");
            AppendMenuW(controls,MF_STRING,2,L"Stop recording");
            const auto action=TrackPopupMenu(controls,TPM_RETURNCMD|TPM_RIGHTBUTTON,point.x,point.y,0,window,nullptr);
            DestroyMenu(controls);
            if (action==1) PostMessageW(recording.controls,WM_APPCOMMAND,0,APPCOMMAND_MEDIA_PLAY_PAUSE<<16);
            if (action==2) PostMessageW(recording.controls,WM_CLOSE,0,0);
            return 0;
        }
        const auto root=Menu();
        if (!root) return 0;
        EnableMenuItem(root,MenuPinLast,MF_BYCOMMAND|(CanPinLastCapture() ? MF_ENABLED : MF_GRAYED));
        const auto recentMenu=CreatePopupMenu();
        if (!recentMenu) return 0;
        struct RecentMenu {
            HMENU root,menu;
            std::vector<HBITMAP> thumbnails;
            ~RecentMenu() {
                if (const auto count=GetMenuItemCount(root); count>=4 && GetSubMenu(root,count-4)==menu)
                    RemoveMenu(root,count-4,MF_BYPOSITION);
                DestroyMenu(menu);
                for (const auto bitmap : thumbnails) DeleteObject(bitmap);
            }
        } cleanup{root,recentMenu,{}};
        const auto captures=RecentCaptureFiles(6);
        if (!captures.empty() && !apartment) {
            Check(RoInitialize(RO_INIT_MULTITHREADED));
            apartment=true;
        }
        for (size_t i=0;i<captures.size();++i) {
            const auto& capture=captures[i];
            const auto file=capture.c_str();
            const auto name=capture.substr(capture.find_last_of(L"\\/")+1);
            if (!RecentCapturePresent(file)) {
                AppendMenuW(recentMenu,MF_STRING|MF_GRAYED,0,(name+L" (missing)").c_str());
                continue;
            }
            const auto actions=CreatePopupMenu();
            if (!actions) continue;
            for (UINT command=0;command<std::size(RecentCommands);++command) {
                const auto state=command==3 && !RecentCaptureCanPin(file) ? MF_GRAYED : MF_ENABLED;
                AppendMenuW(actions,MF_STRING|state,MenuRecentFirst+UINT(i)*UINT(std::size(RecentCommands))+command,
                    RecentCommands[command]);
            }
            const auto position=GetMenuItemCount(recentMenu);
            if (!AppendMenuW(recentMenu,MF_POPUP,reinterpret_cast<UINT_PTR>(actions),name.c_str())) {
                DestroyMenu(actions);
                continue;
            }
            if (const auto bitmap=RecentCaptureThumbnail(file)) {
                cleanup.thumbnails.push_back(bitmap);
                MENUITEMINFOW info{sizeof(info),MIIM_BITMAP};
                info.hbmpItem=bitmap;
                SetMenuItemInfoW(recentMenu,position,TRUE,&info);
            }
        }
        if (captures.empty()) AppendMenuW(recentMenu,MF_STRING|MF_GRAYED,0,L"No recent captures");
        InsertMenuW(root,GetMenuItemCount(root)-3,MF_BYPOSITION|MF_POPUP,
            reinterpret_cast<UINT_PTR>(recentMenu),L"Recent Captures");
        const auto chosen=TrackPopupMenu(root,TPM_RETURNCMD|TPM_RIGHTBUTTON,point.x,point.y,0,window,nullptr);
        if (chosen>=MenuRecentFirst) {
            const auto offset=chosen-MenuRecentFirst;
            const auto index=offset/std::size(RecentCommands);
            if (index<captures.size()) OpenRecentCapture(window,captures[index].c_str(),unsigned(offset%std::size(RecentCommands)));
        }
        return chosen;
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
        return id>0 && id<=options.shortcuts.size() && hotkeys[id-1] ?
            Commands[CommandFromShortcut(UINT(id-1))].action : Action::None;
    }
    void Error(const wchar_t* message) { ShowToast(message); }
    void Schedule(CaptureCommand command) {
        const auto id=++nextTimer;
        if (!SetTimer(window,id,1000,nullptr)) {
            Error(L"Could not schedule the capture.");
            return;
        }
        try { scheduled.emplace_back(id,command); }
        catch (...) { KillTimer(window,id); throw; }
        ShowCountdown(command.delay,command.area);
    }
    CaptureCommand Expire(UINT_PTR id) {
        const auto match=std::find_if(scheduled.begin(),scheduled.end(),
            [id](const auto& entry) { return entry.first==id; });
        if (match==scheduled.end()) return {};
        if (match->second.delay>1) {
            ShowCountdown(--match->second.delay,match->second.area);
            return {};
        }
        auto command=match->second;
        command.delay=0;
        KillTimer(window,id);
        scheduled.erase(match);
        return command;
    }
    void Dispatch(Action action) { Dispatch(CaptureCommand{action}); }
    void Dispatch(CaptureCommand command) {
        const auto action=command.action;
        if (recording.controls && action==Action::Record) {
            PostMessageW(recording.controls,WM_CLOSE,0,0);
            return;
        }
        if (action == Action::Exit) { quit = true; PostQuitMessage(0); return; }
        if (action == Action::None || probe) return;
        if (busy) {
            replacement=command;
            selector.interrupted=true;
            return;
        }
        replacement={};
        if (action == Action::TogglePins) { TogglePins(); return; }
        if (action == Action::ClosePins) { ClosePins(); return; }
        if (action==Action::SelfTimer && !command.delay)
            command={Action::TimedFullscreen,0,Settings().selfTimerSeconds};
        // A delayed region capture selects first and counts down afterwards.
        if (command.delay && action!=Action::Region) {
            try { Schedule(command); }
            catch (...) { Error(L"Could not schedule the capture."); }
            return;
        }
        busy = true;
        struct Finish { Tray& tray; ~Finish() { tray.FinishDispatch(); } } finish{*this};
        selector={window,false};
        CloseFeedback();
        try {
            if (InputDesktopBlocked()) throw HRESULT{E_ACCESSDENIED};
            if (!apartment) {
                Check(RoInitialize(RO_INIT_MULTITHREADED));
                apartment = true;
            }
            if (action==Action::PinLast) {
                PinLastCapture();
                return;
            }
            if (action==Action::LoadClipboard) {
                auto image=ReadClipboardImage(window);
                if (image.pixels.empty()) Error(L"The clipboard has no image.");
                else Edit(std::move(image));
                return;
            }
            if (action == Action::History) {
                ShowHistory(window);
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
                        if (next.editorTopmost!=current.editorTopmost) ApplyEditorTopmost(next.editorTopmost);
                        options = next;
                        Settings() = std::move(next);
                        if (menu) { DestroyMenu(menu); menu = nullptr; }
                    }
                }
                return;
            }
            DismissOcrCard();
            if (action==Action::Ocr || action==Action::All) WarmOcr();
            const auto foreground=GetForegroundWindow();
            const DesktopIcons icons(Settings().hideDesktopIcons);
            if (stale) { desktop.reset(); stale=false; }
            UINT wait{};
            if (!desktop) {
                auto next = std::make_unique<Desktop>();
                next->Initialize();
                desktop = std::move(next);
                wait = 80;
            }
            if (action==Action::TimedFullscreen || !IsRectEmpty(&command.area)) wait = 80;
            try { desktop->Freeze(wait, true); }
            catch (HRESULT error) {
                if (error==HRESULT_FROM_WIN32(ERROR_TIMEOUT)) throw;
                desktop->Initialize();
                desktop->Freeze(200, true);
            }
            if (selector.interrupted || stale) return;
            Selection selection;
            if (action==Action::Fullscreen || action==Action::TimedFullscreen) selection={desktop->bounds,action};
            else if (!IsRectEmpty(&command.area)) selection={command.area,Action::Region};
            else if (action==Action::Previous) {
                const auto region=PreviousRegion(previous,desktop->bounds);
                if (!IsRectEmpty(&region)) selection={region,Action::Region};
                else Error(L"No previous capture region is available on this desktop.");
            } else {
                selection=Select(*desktop,action,PreviousRegion(previous,desktop->bounds),&selector);
                if (selection.action!=Action::None && action!=Action::Color) previous=selection.area;
                if (command.delay && selection.action!=Action::None) {
                    command.area=selection.area;
                    Schedule(command);
                    selection={};
                }
            }
            if (selector.interrupted || stale) return;
            if (selection.action!=Action::None && !selection.keepSnapshot && !Settings().freezeScreen && !selection.window &&
                (action==Action::Region || action==Action::All || action==Action::Ocr || action==Action::Window)) {
                Check(DwmFlush());
                desktop->Freeze(200,true);
            }
            if (selection.window && !selection.keepSnapshot) {
                // Alt-click only. Wait for composition and the next frame.
                struct Restore { HWND hwnd; ~Restore() { if (IsWindow(hwnd)) SetForegroundWindow(hwnd); } } restore{selection.interrupted};
                Check(DwmFlush());
                desktop->Freeze(200,true);
            }
            const auto screenshot=[&] {
                const auto& options=Settings();
                if (selection.regions.empty())
                    return FrameScreenshot(desktop->Screenshot(selection.area,options.downscaleHiDpi!=0,
                        options.screenshotCursor!=0),selection.window,selection.area,options);
                Image image{UINT(Width(selection.area)),UINT(Height(selection.area)),{}};
                image.pixels.resize(size_t(image.width)*image.height*4);
                for (const auto& region : selection.regions) {
                    const auto tile=desktop->Screenshot(region,false,options.screenshotCursor!=0);
                    for (UINT row=0;row<tile.height;++row) {
                        const auto dest=(size_t(region.top-selection.area.top+row)*image.width+
                            region.left-selection.area.left)*4;
                        memcpy(image.pixels.data()+dest,tile.pixels.data()+size_t(row)*tile.width*4,size_t(tile.width)*4);
                    }
                }
                return FrameScreenshot(std::move(image),nullptr,selection.area,options);
            };
            switch (selection.action) {
            case Action::None: break;
            case Action::Record: Record(*desktop, window, selection.area,recording); break;
            case Action::Color: {
                // The selector is hidden when Select returns. Wait for that frame before reading the desktop.
                Check(DwmFlush());
                const auto screen=GetDC(nullptr);
                if (!screen) Check(E_ACCESSDENIED);
                const auto pixel=GetPixel(screen,selection.area.left,selection.area.top);
                ReleaseDC(nullptr,screen);
                if (pixel==CLR_INVALID) Check(E_ACCESSDENIED);
                Image sample{1,1,{GetBValue(pixel),GetGValue(pixel),GetRValue(pixel),255}};
                CopyText(window,ColorRows(sample)[0]);
                PresentColor(std::move(sample),window);
                break;
            }
            case Action::Measure: ShowMeasurement(window,*desktop,selection.start,selection.end); break;
            case Action::Scroll: CaptureScroll(*desktop, window, selection.area); break;
            case Action::Ocr: {
                if (CopyOcrCapture(window,desktop->Crop(selection.area))) PlayShutter(window);
                break;
            }
            case Action::Copy:
                CopyImage(window,screenshot());
                PlayShutter(window);
                NotifyCapture(window,Settings().notifyCopy,L"Image copied to the clipboard.");
                break;
            case Action::Fullscreen:
                if (!command.then) {
                    CopyImage(window,screenshot());
                    PlayShutter(window);
                    NotifyCapture(window,Settings().notifyCopy,L"Image copied to the clipboard.");
                }
                else FinishScreenshot(window,screenshot(),command.then,foreground);
                break;
            case Action::Edit: Edit(screenshot()); break;
            case Action::Save: SaveFlatImage(window,screenshot()); break;
            case Action::Pin: Pin(screenshot()); break;
            default:
                if (command.then ? (command.then & PostCard)!=0 : Settings().screenshot[0])
                    UiGraphics(desktop->displays.front().device.Get());
                FinishScreenshot(window,screenshot(),command.then,foreground);
                break;
            }
        } catch (HRESULT error) {
            desktop.reset();
            if (action==Action::Ocr && error==HRESULT_FROM_WIN32(ERROR_NOT_FOUND))
                Error(L"The selected OCR language is unavailable. Install its Windows language pack.");
            else if (error==E_ACCESSDENIED || error==DXGI_ERROR_ACCESS_DENIED)
                Error(L"Windows denied access to the selected screen contents.");
            else Error(L"Capture could not finish. Check display and clipboard access.");
        } catch (...) {
            desktop.reset();
            Error(L"Capture could not finish. Check display access, clipboard availability, and installed OCR languages.");
        }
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
    if (message==DrainReplacement) {
        if (!tray->busy) tray->Dispatch(std::exchange(tray->replacement,CaptureCommand{}));
        return 0;
    }
    if (message == WM_TIMER) {
        if (wp==IdleGraphics) { tray->ReleaseIdle(); return 0; }
        tray->Dispatch(tray->Expire(wp));
        return 0;
    }
    if (message == TrayActionMessage) { tray->Dispatch(static_cast<Action>(wp)); return 0; }
    if (message == WM_HOTKEY) {
        tray->Dispatch(tray->HotkeyAction(wp));
        return 0;
    }
    if (message==WM_MEASUREITEM) {
        auto item=reinterpret_cast<MEASUREITEMSTRUCT*>(lp);
        if (item->CtlType==ODT_MENU) { item->itemWidth=MulDiv(376,GetDpiForWindow(hwnd),96); item->itemHeight=MulDiv(29,GetDpiForWindow(hwnd),96); return TRUE; }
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
            if (item.itemID==MenuOpen || item.itemID==MenuPinFile || item.itemID==MenuPinLast) {
                capture_menu::Draw(dc,box,item.itemID==MenuOpen ? capture_menu::photo : capture_menu::pin,
                    (item.itemState&ODS_DISABLED)!=0);
                DrawTextW(dc,item.itemID==MenuOpen ? L"Open Image\u2026" :
                    item.itemID==MenuPinLast ? L"Pin last capture" : L"Pin image file\u2026",-1,&box,DT_VCENTER|DT_SINGLELINE);
            } else if (item.itemID==MenuRestoreCapture) {
                capture_menu::Draw(dc,box,capture_menu::restore,(item.itemState&ODS_DISABLED)!=0);
                if (item.itemState&ODS_DISABLED) SetTextColor(dc,RGB(135,135,137));
                DrawTextW(dc,L"Restore Last Overlay",-1,&box,DT_VCENTER|DT_SINGLELINE);
            } else if (item.itemID==MenuTitle) {
                SetTextColor(dc,RGB(190,190,191));
                DrawTextW(dc,L"WinShot X",-1,&box,DT_VCENTER|DT_SINGLELINE);
            } else if (item.itemID>0 && item.itemID<=std::size(Commands)) {
                const auto index=item.itemID-1;
                capture_menu::Draw(dc,box,Commands[index].glyph);
                DrawTextW(dc,Commands[index].label,-1,&box,DT_VCENTER|DT_SINGLELINE|DT_NOPREFIX);
                const auto shortcut=index<11 ? index : index>=13 ? index-2 : UINT_MAX;
                if (shortcut<tray->options.shortcuts.size() && tray->hotkeys[shortcut]) {
                    const auto hotkey=ShortcutText(tray->options.shortcuts[shortcut]);
                    SetTextColor(dc,RGB(200,200,202));
                    DrawTextW(dc,hotkey.c_str(),-1,&box,DT_VCENTER|DT_SINGLELINE|DT_RIGHT|DT_NOPREFIX);
                }
            }
            return TRUE;
        }
    }
    if (message == TrayEvent) {
        // Reflect the shell's actual balloon lifecycle, including asynchronous dismissal.
        if (lp==NIN_BALLOONSHOW) SetPropW(hwnd,L"WinShotX.BalloonVisible",HANDLE(INT_PTR(1)));
        if (lp==NIN_BALLOONHIDE || lp==NIN_BALLOONTIMEOUT || lp==NIN_BALLOONUSERCLICK)
            RemovePropW(hwnd,L"WinShotX.BalloonVisible");
        if (lp == WM_RBUTTONUP) {
            POINT point{};
            GetCursorPos(&point);
            SetForegroundWindow(hwnd);
            UINT chosen{};
            try { chosen=tray->TrackMenu(point); }
            catch (...) { tray->Error(L"Could not open the selected recent capture."); }
            PostMessageW(hwnd, WM_NULL, 0, 0);
            if (chosen > 0 && chosen <= std::size(Commands)) tray->Dispatch(Commands[chosen - 1].action);
            else if (chosen==MenuPinLast || chosen==MenuPinFile || chosen==MenuOpen) {
                try {
                    if (!tray->apartment) {
                        Check(RoInitialize(RO_INIT_MULTITHREADED));
                        tray->apartment=true;
                    }
                    if (chosen==MenuPinLast) PinLastCapture();
                    else {
                        const auto path=PickLocalFile(hwnd,L"Still images\0*.png;*.jpg;*.jpeg;*.bmp;*.webp;*.tif;*.tiff\0\0");
                        if (!path.empty()) {
                            auto image=DecodeLocalImage(path.c_str());
                            if (chosen==MenuOpen) Edit(std::move(image));
                            else Pin(std::move(image));
                        }
                    }
                } catch (...) { tray->Error(chosen==MenuOpen ? L"Could not open the image." : L"Could not pin the capture."); }
            }
            else if (chosen==MenuRestoreCapture) {
                try { RestoreCapture(hwnd); }
                catch (...) { tray->Error(L"Could not restore the recently closed capture."); }
            }
        } else if (lp == WM_LBUTTONDBLCLK) tray->Dispatch(Action::All);
        return 0;
    }
    if (message == tray->restartMessage) { tray->RestoreIcon(); return 0; }
    if (message==WM_DISPLAYCHANGE || (message==WM_WTSSESSION_CHANGE && wp==WTS_SESSION_UNLOCK) ||
        (message==WM_POWERBROADCAST && (wp==PBT_APMRESUMEAUTOMATIC || wp==PBT_APMRESUMESUSPEND)))
        tray->Invalidate();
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

DWORD EncodeCommand(CaptureCommand command) {
    return static_cast<DWORD>(command.action) | (command.then << 8) | (command.delay << 16);
}
CaptureCommand DecodeCommand(DWORD value) {
    const auto action = static_cast<Action>(value & 255);
    const auto then = (value >> 8) & 255;
    const auto delay = value >> 16;
    if ((action > Action::History && action != Action::Settings && action != Action::Previous &&
        action != Action::Measure && action != Action::SelfTimer && action != Action::LoadClipboard) ||
        then > 31 || delay > 60) return {};
    return {action,then,delay};
}
bool Forward(const std::wstring& name, CaptureCommand command) {
    if (command.action == Action::None) return true;
    for (int attempt = 0; attempt < 5; ++attempt) {
        Handle pipe(CreateFileW(name.c_str(), GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr));
        if (pipe) {
            DWORD bytes{};
            const auto value = EncodeCommand(command);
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
    CaptureCommand Receive() {
        if (phase == Connect) {
            Reset(Read);
            command = 0;
            DWORD read{};
            if (ReadFile(pipe.value, &command, sizeof(command), &read, &operation)) {
                SetEvent(event.value);
                return {};
            }
            if (GetLastError() == ERROR_IO_PENDING) return {};
        } else {
            DWORD read{};
            const bool received = GetOverlappedResult(pipe.value, &operation, &read, FALSE) &&
                read == sizeof(command);
            DisconnectNamedPipe(pipe.value);
            BeginConnect();
            return received ? DecodeCommand(command) : CaptureCommand{};
        }
        DisconnectNamedPipe(pipe.value);
        BeginConnect();
        return {};
    }
};
}

void NotifyCapture(HWND host,unsigned style,PCWSTR message) {
    if (style==2) return;
    if (style==1 && host) {
        NOTIFYICONDATAW data{sizeof(data)};
        data.hWnd=host;
        data.uID=TrayId;
        data.uFlags=NIF_INFO;
        data.dwInfoFlags=NIIF_INFO|NIIF_NOSOUND;
        wcscpy_s(data.szInfoTitle,L"WinShot X");
        wcscpy_s(data.szInfo,message);
        if (Shell_NotifyIconW(NIM_MODIFY,&data)) return;
    }
    ShowToast(message);
}

void TestCaptureDispatch() {
    Tray tray;
    tray.busy=true;
    tray.desktop=std::make_unique<Desktop>();
    tray.desktop->displays.emplace_back();
    for (int i=0;i<50;++i) {
        tray.selector.interrupted=false;
        tray.Dispatch(Action::Region);
        tray.Dispatch(Action::Window);
        if (!tray.selector.interrupted || tray.replacement.action!=Action::Window) Check(E_FAIL);
    }
    tray.ReleaseIdle();
    if (!tray.desktop) Check(E_FAIL);
    tray.Invalidate();
    if (!tray.stale || !tray.desktop) Check(E_FAIL);
    tray.FinishDispatch();
    if (tray.desktop) Check(E_FAIL);
    tray.desktop=std::make_unique<Desktop>();
    UiGraphics();
    tray.ReleaseIdle();
    if (tray.desktop || uiGraphicsCache.device || uiGraphicsCache.card.draw) Check(E_FAIL);
}
void TestSelfTimer(PCWSTR base) {
    const auto path=std::wstring(base)+L".self-timer.ini";
    struct Restore {
        PCWSTR path;
        NativeSettings original=Settings();
        ~Restore() { Settings()=std::move(original); DeleteFileW(path); }
    } restore{path.c_str()};
    Tray tray;
    tray.window=CreateWindowExW(0,L"STATIC",L"",0,0,0,0,0,HWND_MESSAGE,nullptr,nullptr,nullptr);
    if (!tray.window) Check(E_FAIL);
    auto settings=DefaultSettings();
    for (unsigned seconds : {1u,3u}) {
        settings.selfTimerSeconds=seconds;
        WriteSettingsFile(path,settings);
        Settings()=ReadSettingsFile(path);
        if (Settings().selfTimerSeconds!=seconds) Check(E_FAIL);
        const auto start=Now();
        tray.Dispatch(Action::SelfTimer);
        if (tray.scheduled.size()!=1 || tray.busy) Check(E_FAIL);
        MSG event{};
        CaptureCommand command{};
        const auto wait=1000.0*seconds;
        while (command.action==Action::None && Milliseconds(start)<wait+1500)
            if (PeekMessageW(&event,tray.window,WM_TIMER,WM_TIMER,PM_REMOVE)) command=tray.Expire(event.wParam);
            else MsgWaitForMultipleObjectsEx(0,nullptr,20,QS_TIMER,MWMO_INPUTAVAILABLE);
        if (Milliseconds(start)<wait-20) Check(E_FAIL);
        CloseFeedback();
        if (command.action!=Action::TimedFullscreen || command.delay || command.then || !tray.scheduled.empty() ||
            tray.Expire(event.wParam).action!=Action::None) Check(E_FAIL);
    }
}
void TestShortcutBinding(PCWSTR base,UINT index,Action expected) {
    const auto path=std::wstring(base)+L".shortcut-"+std::to_wstring(index)+L".ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    auto settings=DefaultSettings();
    settings.shortcuts.fill({});
    const Shortcut shortcut{MOD_CONTROL|MOD_ALT|MOD_SHIFT,index<11 ? VK_F13+index : VK_F1+index-11};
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
        {L"region",Action::Region},{L"capture-area",Action::Region},{L"window",Action::Window},{L"fullscreen",Action::Fullscreen},
        {L"all",Action::All},{L"all-in-one",Action::All},{L"ocr",Action::Ocr},
        {L"measure",Action::Measure},{L"record",Action::Record},{L"color",Action::Color},{L"scroll",Action::Scroll},
        {L"quit",Action::Exit},{L"exit",Action::Exit},{L"history",Action::History},{L"previous",Action::Previous},{L"settings",Action::Settings},{L"self-timer",Action::SelfTimer},{L"clipboard",Action::LoadClipboard}};
    for (const auto& [name, action] : actions) if (_wcsicmp(command.c_str(), name.data()) == 0) return action;
    if (!command.empty()) Check(E_INVALIDARG);
    return Action::None;
}

CaptureCommand ParseCaptureCommand(std::wstring command) {
    if (_wcsnicmp(command.c_str(),L"winshot://",10)) return {ParseAction(std::move(command))};
    std::wstring_view uri(command);
    uri = uri.substr(0,uri.find(L'#'));
    const auto question = uri.find(L'?');
    CaptureCommand result{ParseAction(std::wstring(uri.substr(0,question)))};
    if (question == uri.npos) return result;
    auto query = uri.substr(question+1);
    constexpr auto equal=[](std::wstring_view a,PCWSTR b) {
        return a.size() == wcslen(b) && _wcsnicmp(a.data(),b,a.size()) == 0;
    };
    const auto trim=[](std::wstring_view value) {
        while (!value.empty() && iswspace(value.front())) value.remove_prefix(1);
        while (!value.empty() && iswspace(value.back())) value.remove_suffix(1);
        return value;
    };
    const auto hex=[](wchar_t c) {
        return c>=L'0' && c<=L'9' ? c-L'0' : c>=L'a' && c<=L'f' ? c-L'a'+10 :
            c>=L'A' && c<=L'F' ? c-L'A'+10 : -1;
    };
    while (!query.empty()) {
        const auto end=query.find_first_of(L"&;");
        const auto field=query.substr(0,end);
        query=end==query.npos ? std::wstring_view{} : query.substr(end+1);
        const auto separator=field.find(L'=');
        if (separator==field.npos) continue;
        const auto key=trim(field.substr(0,separator));
        const bool then=equal(key,L"then");
        if (!then && !equal(key,L"delay") && !equal(key,L"delayed")) continue;
        std::wstring value(trim(field.substr(separator+1)));
        bool valid=true;
        for (size_t i=0;i<value.size();++i) {
            if (value[i]!=L'%') continue;
            if (i+2>=value.size() || hex(value[i+1])<0 || hex(value[i+2])<0) { valid=false; break; }
            value.replace(i,3,1,wchar_t(hex(value[i+1])*16+hex(value[i+2])));
        }
        if (!valid) continue;
        if (then) {
            unsigned mask{};
            size_t start{};
            for (size_t i=0;i<=value.size();++i) {
                if (i<value.size() && value[i]!=L',' && value[i]!=L'+' && !iswspace(value[i])) continue;
                const auto token=std::wstring_view(value).substr(start,i-start);
                if (equal(token,L"copy")) mask|=PostCopy;
                if (equal(token,L"save")) mask|=PostSave;
                if (equal(token,L"edit") || equal(token,L"annotate")) mask|=PostEdit;
                if (equal(token,L"pin")) mask|=PostPin;
                if (equal(token,L"thumbnail") || equal(token,L"overlay")) mask|=PostCard;
                start=i+1;
            }
            if (mask) result.then=mask;
        } else {
            unsigned seconds{};
            bool digits=!value.empty();
            for (const auto c : value) {
                if (c<L'0' || c>L'9') { digits=false; break; }
                seconds=std::min(60u,seconds*10+unsigned(c-L'0'));
            }
            result.delay=digits ? seconds : 0;
        }
    }
    return result;
}

void TestCaptureUri(PCWSTR base,bool delay) {
    const auto path=std::wstring(base)+L".uri.ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    auto settings=DefaultSettings();
    settings.screenshot={true,false,false,false};
    WriteSettingsFile(path,settings);
    const auto parse=[](PCWSTR query) {
        const auto parsed=ParseCaptureCommand(std::wstring(L"WINSHOT://capture-area?")+query);
        const auto decoded=DecodeCommand(EncodeCommand(parsed));
        if (decoded.action!=Action::Region || decoded.then!=parsed.then || decoded.delay!=parsed.delay) Check(E_FAIL);
        return decoded;
    };
    if (delay) {
        for (const auto& [query,seconds] : std::initializer_list<std::pair<PCWSTR,unsigned>>{
            {L"delayed=1",1},{L"DELAY=60",60},{L"delayed=99",60},{L"delayed=0",0},{L"delay=-2",0},
            {L"delay=1.5",0},{L"delay=3#&delay=9",3},{L"future=4#?delayed=5",0},{L"future=delay%3D5",0}}) {
            const auto command=parse(query);
            if (command.delay!=seconds || command.then) Check(E_FAIL);
        }
    } else {
        for (const auto& [query,mask] : std::initializer_list<std::pair<PCWSTR,unsigned>>{
            {L"then=copy%2Csave+edit%20pin,THUMBNAIL,unknown",31},{L"then=annotate,overlay",PostEdit|PostCard},
            {L"Then=save&then=unrecognized",PostSave},{L"then=unrecognized",0},{L"then=",0}}) {
            const auto command=parse(query);
            if (command.then!=mask || command.delay) Check(E_FAIL);
            auto options=ReadSettingsFile(path);
            ApplyCaptureOverride(options,command.then);
            const std::array expected{bool((mask ? mask : PostCard)&PostCard),bool(mask&PostCopy),
                bool(mask&PostSave),bool(mask&PostEdit)};
            if (options.screenshot!=expected || bool(options.screenshotPin)!=bool(mask&PostPin)) Check(E_FAIL);
        }
    }
    if (ReadSettingsFile(path).screenshot!=settings.screenshot || ReadSettingsFile(path).screenshotPin) Check(E_FAIL);
}

int RunTray(CaptureCommand initial, const wchar_t* readyEvent, bool probe, Clock entry) {
    StartupTrace trace{entry};
    trace.Mark(StartupTrace::Entry);
    trace.Mark(StartupTrace::EntrySinceProcessCreation);
    UserAcl access;
    const auto name = PipeName(access, readyEvent);
    if (probe && initial.action != Action::None) return Forward(name, initial) ? 0 : 2;
    auto handle = CreateNamedPipeW(name.c_str(), PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_REJECT_REMOTE_CLIENTS, 1, 0, sizeof(DWORD), 0, &access.attributes);
    if (handle == INVALID_HANDLE_VALUE) return !probe && Forward(name, initial) ? 0 : 2;
    PipeServer server(handle);
    trace.Mark(StartupTrace::Pipe);
    if (initial.action == Action::Exit) return 0;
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
    WTSRegisterSessionNotification(tray.window,NOTIFY_FOR_THIS_SESSION);
    SetAppWindowIcons(tray.window);
    trace.Mark(StartupTrace::Window);
    tray.PrepareIcon();
    IconStartup icon{trace, tray.icon, Handle{}};
    icon.thread.value = CreateThread(nullptr, 0, IconStartup::Add, &icon, 0, nullptr);
    if (!icon.thread) return 5;
    if (!probe && initial.action==Action::None && !registrationFailures) {
        const auto folder=SettingsFolder();
        if (!folder.empty() && GetFileAttributesW((folder+L"\\Native.ini").c_str())==INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW((folder+L"\\settings.json").c_str())==INVALID_FILE_ATTRIBUTES) {
            ShowToast(L"Welcome to WinShot X. Press Ctrl+Alt+Shift+1 to select an area or right-click the tray icon for more tools.");
            try { StoreSettings(Settings()); } catch (...) {}
        }
    }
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
