#include "motion.hpp"
#include "settings.hpp"
#include "chrome.hpp"
#include "resource.h"
#include "rust_core.hpp"
#include <dwmapi.h>
#include <shlobj.h>
#include <shellapi.h>
#include <mfapi.h>
#include <algorithm>
#include <cwctype>
#include <cmath>
#include <optional>
#include <windowsx.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Json.h>
#include <roapi.h>
#include <filesystem>
#include <fstream>

namespace ws {
namespace {
constexpr const wchar_t* Fields[]{L"Capture region",L"Copy full desktop",L"Record region",L"Copy text",
    L"Pick color",L"Scrolling capture",L"All-in-one",L"Capture window",L"History",L"Capture previous region",
    L"Measure screen",L"Toggle pin visibility",L"Close all pins",L"Self-timer",L"Load clipboard image",L"Pin last capture"};
std::optional<Shortcut> ParseShortcut(std::wstring text) {
    std::erase_if(text, [](wchar_t c) { return std::iswspace(c); });
    std::transform(text.begin(),text.end(),text.begin(),[](wchar_t c){ return wchar_t(std::towupper(c)); });
    if (text.empty() || text==L"UNASSIGNED") return Shortcut{};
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
constexpr const wchar_t* BehaviorKeys[]{L"StartAtLogin",L"CheckUpdates",L"PlaySounds",L"ShowIcon",L"HideDesktopIcons"};
constexpr bool NativeSettings::* BehaviorFlags[]{&NativeSettings::startAtLogin,&NativeSettings::checkUpdates,
    &NativeSettings::playSounds,&NativeSettings::showIcon,&NativeSettings::hideDesktopIcons};
constexpr PCWSTR SoundNames[]{L"Default",L"Classic",L"Subtle",L"Silent"};
enum Page : unsigned { General, Shortcuts, QuickAccessPage, RecordingPage, Screenshots, Annotate, Advanced, About };
struct Option {
    Page page;
    PCWSTR key, label;
    unsigned NativeSettings::*value;
    std::initializer_list<PCWSTR> labels;
    unsigned row;
};
const Option Options[]{
    {Screenshots,L"ImageFormat",L"Image format",&NativeSettings::imageFormat,{L"PNG",L"BMP",L"WebP",L"JPEG"},0},
    {General,L"ScreenshotPin",L"Pin after capture",&NativeSettings::screenshotPin,{L"Off",L"On"},1},
    {Advanced,L"CrosshairMode",L"Crosshair mode",&NativeSettings::crosshairMode,{L"Hold Ctrl",L"Always",L"Never"},2},
    {Advanced,L"ShowCrosshair",L"Show crosshair",&NativeSettings::showCrosshair,{L"Off",L"On"},3},
    {Advanced,L"ShowMagnifier",L"Magnifier",&NativeSettings::showMagnifier,{L"With Ctrl or Alt",L"Always",L"Never"},4},
    {Advanced,L"AdjustSelection",L"Adjust region before capture",&NativeSettings::adjustSelection,{L"Off",L"On"},5},
    {Advanced,L"RememberAllInOne",L"Reuse region in All-in-one",&NativeSettings::rememberAllInOne,{L"Off",L"On"},6},
    {Screenshots,L"HistoryEnabled",L"Keep capture history",&NativeSettings::historyEnabled,{L"Off",L"On"},0},
    {Screenshots,L"HistoryAge",L"History retention",&NativeSettings::historyAge,{L"No time limit",L"7 days",L"30 days",L"90 days"},1},
    {RecordingPage,L"RecordingRate",L"Video frame rate",&NativeSettings::recordingRate,{L"60 fps",L"30 fps",L"24 fps"},0},
    {RecordingPage,L"GifRate",L"GIF frame rate",&NativeSettings::gifRate,{L"12 fps",L"6 fps",L"24 fps"},1},
    {Annotate,L"EditorTopmost",L"Keep editor above other windows",&NativeSettings::editorTopmost,{L"Off",L"On"},0},
    {General,L"OcrJoin",L"Join OCR text into one line",&NativeSettings::ocrJoin,{L"Off",L"On"},1},
};
struct NumberSetting { PCWSTR key; unsigned NativeSettings::*value; unsigned low, high; };
constexpr NumberSetting NewSettings[]{
    {L"ScreenshotBackground",&NativeSettings::screenshotBackground,0,1},
    {L"BackgroundColor",&NativeSettings::backgroundColor,0,3},
    {L"BackgroundShadow",&NativeSettings::backgroundShadow,0,1},
    {L"TrimWindowShadow",&NativeSettings::trimWindowShadow,0,1},
    {L"WindowBackground",&NativeSettings::windowBackground,0,1},
    {L"WindowPadding",&NativeSettings::windowPadding,0,2},
    {L"FreezeScreen",&NativeSettings::freezeScreen,0,1},
    {L"AskForName",&NativeSettings::askForName,0,1},
    {L"NotifyOcr",&NativeSettings::notifyOcr,0,2},
    {L"NotifyCopy",&NativeSettings::notifyCopy,0,2},
    {L"NotifySave",&NativeSettings::notifySave,0,2},
    {L"AutoExpandCanvas",&NativeSettings::autoExpandCanvas,0,1},
    {L"GifQuality",&NativeSettings::gifQuality,0,2},
    {L"GifSize",&NativeSettings::gifSize,0,3},
    {L"OptimizeGif",&NativeSettings::optimizeGif,0,1},
    {L"MeasureTolerance",&NativeSettings::measureTolerance,0,3},
    {L"SelectorHintSessions",&NativeSettings::selectorHintSessions,0,5},
    {L"EditorSnapping",&NativeSettings::editorSnapping,0,1},
    {L"EditorZoomMode",&NativeSettings::editorZoomMode,0,3},
    {L"EditorPinDockRight",&NativeSettings::editorDockRight,0,1},
    {L"SmoothPen",&NativeSettings::smoothPen,0,1},
    {L"InverseArrow",&NativeSettings::inverseArrow,0,1},
    {L"ScreenshotCursor",&NativeSettings::screenshotCursor,0,1},
    {L"SelfTimerSeconds",&NativeSettings::selfTimerSeconds,1,10},
    {L"QuickDismissAction",&NativeSettings::quickDismissAction,0,2},
    {L"QuickActiveDisplay",&NativeSettings::quickActiveDisplay,0,1},
    {L"RecordingCursor",&NativeSettings::recordingCursor,0,1},
    {L"RecordingTimer",&NativeSettings::recordingTimer,0,1},
    {L"RecordingCountdownSeconds",&NativeSettings::countdown,0,5},
    {L"ShowRecordingControls",&NativeSettings::recordingControls,0,1},
    {L"ScaleHiDpiVideo",&NativeSettings::scaleVideo,0,1},
    {L"RecordingMaxResolution",&NativeSettings::maxResolution,0,3},
    {L"RememberLastSelection",&NativeSettings::rememberRecording,0,1},
    {L"KeystrokesCommandOnly",&NativeSettings::commandsOnly,0,1},
    {L"KeystrokePosition",&NativeSettings::keyPosition,0,5},
    {L"HideCursorWhenTyping",&NativeSettings::hideCursorTyping,0,1},
    {L"DownscaleHiDpi",&NativeSettings::downscaleHiDpi,0,1},
    {L"OcrAutoCopy",&NativeSettings::ocrAutoCopy,0,1},
    {L"OcrShowCard",&NativeSettings::ocrShowCard,0,1},
    {L"OcrDismissSeconds",&NativeSettings::ocrDismissSeconds,0,8},
    {L"OcrDetectQr",&NativeSettings::ocrDetectQr,0,1},
    {L"OcrDetectLinks",&NativeSettings::ocrDetectLinks,0,1},
    {L"QuickCorner",&NativeSettings::quickCorner,0,3},
    {L"QuickScale",&NativeSettings::quickScale,75,150},
    {L"QuickDismiss",&NativeSettings::quickDismiss,0,1},
    {L"QuickDismissSeconds",&NativeSettings::quickDismissSeconds,0,86400},
    {L"QuickSaveImmediately",&NativeSettings::quickSaveImmediately,0,1},
    {L"OverlayCloseAfterDragging",&NativeSettings::quickCloseAfterDrag,0,1},
    {L"PinnedRoundedCorners",&NativeSettings::pinCorners,0,1},
    {L"PinnedShadow",&NativeSettings::pinShadow,0,1},
    {L"PinnedBorder",&NativeSettings::pinBorder,0,1},
    {L"RecordingQuality",&NativeSettings::recordingQuality,0,2},
    {L"CameraCorner",&NativeSettings::cameraCorner,0,3},
    {L"AnnotateColor",&NativeSettings::annotateColor,0,5},
    {L"AnnotateStroke",&NativeSettings::annotateStroke,0,3},
    {L"RedactionStyle",&NativeSettings::redactionStyle,0,2},
    {L"SanitizedExport",&NativeSettings::sanitizedExport,0,1},
};
constexpr PCWSTR InputKeys[]{L"RecordMic",L"RecordSystemAudio",L"RecordCamera",L"RecordClicks",L"RecordKeystrokes"};
constexpr PCWSTR ShippedHotkeys[]{
    L"HotkeyCaptureRegion",L"HotkeyCaptureFullscreen",L"HotkeyRecord",L"HotkeyOcr",
    L"HotkeyPickColor",L"HotkeyScrolling",L"HotkeyAllInOne",L"HotkeyCaptureWindow",
    L"HotkeyHistory",L"HotkeyCapturePrevious",L"HotkeyMeasure",L"HotkeyPinToggleVisibility",
    L"HotkeyPinCloseAll",L"HotkeySelfTimer",L"HotkeyLoadClipboard",L"HotkeyPinLast"
};
void ReadShippedSnapshot(const std::wstring& path,NativeSettings& result,bool trayOnly) {
    using namespace winrt::Windows::Data::Json;
    std::ifstream input(std::filesystem::path(path),std::ios::binary);
    if (!input) return;
    const std::string bytes{std::istreambuf_iterator<char>(input),{}};
    std::string_view utf8(bytes);
    if (utf8.starts_with("\xef\xbb\xbf")) utf8.remove_prefix(3);
    const auto initialized=RoInitialize(RO_INIT_MULTITHREADED);
    if (FAILED(initialized) && initialized!=RPC_E_CHANGED_MODE) return;
    struct Apartment { bool owned; ~Apartment() { if (owned) RoUninitialize(); } } apartment{SUCCEEDED(initialized)};
    try {
        JsonObject json{nullptr};
        if (!JsonObject::TryParse(winrt::to_hstring(utf8),json)) return;
        const auto read=[&](PCWSTR key,JsonValueType type) -> IJsonValue {
            if (!json.HasKey(key)) return nullptr;
            const auto value=json.GetNamedValue(key);
            return value.ValueType()==type ? value : nullptr;
        };
        const auto flag=[&](PCWSTR key,auto& target) {
            if (const auto value=read(key,JsonValueType::Boolean)) target=value.GetBoolean();
        };
        const auto string=[&](PCWSTR key,std::wstring& target) {
            if (const auto value=read(key,JsonValueType::String)) target=value.GetString().c_str();
        };
        const auto number=[&](PCWSTR key,unsigned& target,unsigned low,unsigned high) {
            if (const auto value=read(key,JsonValueType::Number)) {
                const auto n=value.GetNumber();
                if (std::isfinite(n) && n>=low && n<=high && std::floor(n)==n) target=unsigned(n);
            }
        };
        const auto choice=[&](PCWSTR key,unsigned& target,std::initializer_list<PCWSTR> names) {
            if (const auto value=read(key,JsonValueType::String)) {
                const auto name=value.GetString();
                unsigned index{};
                for (const auto candidate : names) {
                    if (!_wcsicmp(name.c_str(),candidate)) { target=index; break; }
                    ++index;
                }
            }
        };
        static_assert(std::size(ShippedHotkeys)==std::tuple_size_v<decltype(result.shortcuts)>);
        for (size_t i=0;i<result.shortcuts.size();++i)
            if (const auto value=read(ShippedHotkeys[i],JsonValueType::String))
                if (const auto key=ParseShortcut(value.GetString().c_str())) result.shortcuts[i]=*key;
        flag(L"ShowTrayIcon",result.showIcon);
        if (trayOnly) return;
        string(L"SaveFolder",result.folder);
        string(L"FileNameTemplate",result.name);
        string(L"OcrLanguage",result.ocrLanguage);
        // Managed settings use "auto" for the native user-profile default.
        if (!_wcsicmp(result.ocrLanguage.c_str(),L"auto")) result.ocrLanguage.clear();
        flag(L"LaunchAtStartup",result.startAtLogin);
        flag(L"CheckForUpdatesOnStartup",result.checkUpdates);
        flag(L"HideDesktopIconsDuringCapture",result.hideDesktopIcons);
        flag(L"PlaySounds",result.playSounds);
        flag(L"AutoCopyToClipboard",result.screenshot[1]);
        flag(L"ScreenshotShowOverlay",result.screenshot[0]);
        flag(L"ScreenshotCopy",result.screenshot[1]);
        flag(L"ScreenshotSave",result.screenshot[2]);
        flag(L"ScreenshotOpenAnnotate",result.screenshot[3]);
        flag(L"RecordingShowOverlay",result.recording[0]);
        flag(L"RecordingCopy",result.recording[1]);
        flag(L"OpenVideoEditorAfterRecording",result.recording[3]);
        flag(L"RecordingOpenEditor",result.recording[3]);
        flag(L"ShowCrosshair",result.showCrosshair);
        if (const auto value=read(L"ShowMagnifier",JsonValueType::Boolean))
            result.showMagnifier=value.GetBoolean() ? 1 : 2;
        flag(L"AdjustSelectionBeforeCapturing",result.adjustSelection);
        flag(L"AllInOneRememberLast",result.rememberAllInOne);
        flag(L"AlwaysOnTop",result.editorTopmost);
        flag(L"EditorSnapping",result.editorSnapping);
        flag(L"SmoothPencil",result.smoothPen);
        flag(L"InverseArrowDirection",result.inverseArrow);
        flag(L"AutoExpandCanvas",result.autoExpandCanvas);
        flag(L"OverlayAutoClose",result.quickDismiss);
        flag(L"OverlayMoveToActiveScreen",result.quickActiveDisplay);
        flag(L"OverlayCloseAfterDragging",result.quickCloseAfterDrag);
        flag(L"DownscaleHiDpi",result.downscaleHiDpi);
        flag(L"CursorOnScreenshots",result.screenshotCursor);
        flag(L"CaptureCursor",result.recordingCursor);
        flag(L"ShowRecordingTimer",result.recordingTimer);
        flag(L"ShowRecordingControls",result.recordingControls);
        flag(L"ScaleHiDpiVideo",result.scaleVideo);
        flag(L"RememberLastSelection",result.rememberRecording);
        flag(L"HideCursorWhenTyping",result.hideCursorTyping);
        flag(L"KeystrokesCommandOnly",result.commandsOnly);
        number(L"RecordingCountdownSeconds",result.countdown,0,5);
        choice(L"RecordingMaxResolution",result.maxResolution,{L"original",L"4K",L"1080p",L"720p"});
        choice(L"KeystrokePosition",result.keyPosition,
            {L"top-left",L"top-center",L"top-right",L"bottom-left",L"bottom-center",L"bottom-right"});
        flag(L"HistoryEnabled",result.historyEnabled);
        flag(L"OcrAutoCopy",result.ocrAutoCopy);
        flag(L"OcrShowCard",result.ocrShowCard);
        number(L"OcrDismissSeconds",result.ocrDismissSeconds,0,8);
        flag(L"OcrDetectQr",result.ocrDetectQr);
        flag(L"OcrJoinLines",result.ocrJoin);
        flag(L"OcrDetectLinks",result.ocrDetectLinks);
        flag(L"ScreenshotPin",result.screenshotPin);
        flag(L"PinnedRoundedCorners",result.pinCorners);
        flag(L"PinnedShadow",result.pinShadow);
        flag(L"PinnedBorder",result.pinBorder);
        flag(L"OptimizeGifs",result.optimizeGif);
        flag(L"RecordAudio",result.recordingInputs[0]);
        flag(L"RecordSystemAudio",result.recordingInputs[1]);
        flag(L"ShowClickHighlights",result.recordingInputs[3]);
        flag(L"ShowKeystrokes",result.recordingInputs[4]);
        number(L"SelectorHintSessions",result.selectorHintSessions,0,5);
        if (const auto value=read(L"SelectorHintSessions",JsonValueType::Number))
            if (value.GetNumber()>=5) result.selectorHintSessions=5;
        number(L"OverlayAutoCloseSeconds",result.quickDismissSeconds,0,86400);
        number(L"SelfTimerSeconds",result.selfTimerSeconds,1,10);
        choice(L"ImageFormat",result.imageFormat,{L"png",L"bmp",L"webp",L"jpeg"});
        if (const auto value=read(L"ImageFormat",JsonValueType::String))
            if (!_wcsicmp(value.GetString().c_str(),L"jpg")) result.imageFormat=unsigned(ImageFormat::Jpeg);
        choice(L"CrosshairMode",result.crosshairMode,{L"command",L"always",L"never"});
        choice(L"ShutterSound",result.shutterSound,{L"default",L"classic",L"subtle",L"silent"});
        choice(L"EditorZoomMode",result.editorZoomMode,{L"Fit",L"FitWidth",L"FitHeight",L"Free"});
        choice(L"EditorPinDock",result.editorDockRight,{L"Left",L"Right"});
        choice(L"OverlayPosition",result.quickCorner,{L"top-left",L"top-right",L"bottom-left",L"bottom-right"});
        choice(L"OverlayAutoCloseAction",result.quickDismissAction,{L"save-close",L"copy-close",L"close"});
        choice(L"OverlaySaveButtonBehavior",result.quickSaveImmediately,{L"ask",L"export"});
        choice(L"WebcamOverlayCorner",result.cameraCorner,{L"top-left",L"top-right",L"bottom-left",L"bottom-right"});
        choice(L"GifSize",result.gifSize,{L"auto",L"800",L"480",L"320"});
        unsigned fps{};
        number(L"RecordingFps",fps,1,240);
        if (fps==60 || fps==30 || fps==24) result.recordingRate=fps==60 ? 0 : fps==30 ? 1 : 2;
        fps=0;
        number(L"GifFps",fps,1,240);
        if (fps==12 || fps==6 || fps==24) result.gifRate=fps==12 ? 0 : fps==6 ? 1 : 2;
        unsigned days{};
        number(L"HistoryRetentionDays",days,0,3650);
        if (days==7 || days==30 || days==90) result.historyAge=days==7 ? 1 : days==30 ? 2 : 3;
    } catch (const winrt::hresult_error&) {
        // A missing or malformed legacy snapshot leaves native defaults in place.
    }
}
__declspec(noinline) void ReadFullSettings(const std::wstring& path,NativeSettings& result) {
    wchar_t text[32768];
    GetPrivateProfileStringW(L"Native",L"Folder",result.folder.c_str(),text,DWORD(std::size(text)),path.c_str());
    result.folder = text;
    GetPrivateProfileStringW(L"Native",L"Name",result.name.c_str(),text,DWORD(std::size(text)),path.c_str());
    result.name = text;
    const auto read = [&](PCWSTR key, unsigned fallback) {
        return GetPrivateProfileIntW(L"Native",key,int(fallback),path.c_str());
    };
    for (size_t i=0;i<std::size(BehaviorFlags);++i)
        result.*BehaviorFlags[i]=read(BehaviorKeys[i],result.*BehaviorFlags[i])!=0;
    result.shutterSound=std::min(read(L"ShutterSound",result.shutterSound),UINT(std::size(SoundNames)-1));
    for (size_t i=0;i<result.screenshot.size();++i) {
        result.screenshot[i]=read((L"Screenshot"+std::to_wstring(i)).c_str(),result.screenshot[i])!=0;
        if (i!=2) result.recording[i]=read((L"Recording"+std::to_wstring(i)).c_str(),result.recording[i])!=0;
    }
    for (const auto& option : Options) {
        const auto value=read(option.key,result.*option.value);
        if (value<option.labels.size()) result.*option.value=value;
    }
    for (const auto& item : NewSettings)
        result.*item.value=std::clamp(read(item.key,result.*item.value),item.low,item.high);
    for (size_t i=0;i<std::size(InputKeys);++i)
        result.recordingInputs[i]=read(InputKeys[i],result.recordingInputs[i])!=0;
    GetPrivateProfileStringW(L"Native",L"OcrLanguage",result.ocrLanguage.c_str(),text,DWORD(std::size(text)),path.c_str());
    result.ocrLanguage=_wcsicmp(text,L"auto") ? text : L"";
    GetPrivateProfileStringW(L"Native",L"LastRecordingRegion",L"",text,DWORD(std::size(text)),path.c_str());
    LONG x{},y{},w{},h{};
    wchar_t extra{};
    if (swscanf_s(text,L"%ld,%ld,%ld,%ld%c",&x,&y,&w,&h,&extra,1u)==4 &&
        w>=2 && h>=2 && w<=16384 && h<=16384 && x<=LONG_MAX-w && y<=LONG_MAX-h)
        result.lastRecording={x,y,x+w,y+h};
}
NativeSettings ReadFile(const std::wstring& path, bool trayOnly=false) {
    auto result=DefaultSettings();
    if (std::wstring_view(path).ends_with(L".json")) {
        ReadShippedSnapshot(path,result,trayOnly);
        return result;
    }
    const auto shipped=std::filesystem::path(path).parent_path()/L"settings.json";
    if (std::filesystem::path(path).filename()==L"Native.ini")
        ReadShippedSnapshot(shipped.wstring(),result,trayOnly);
    if (GetFileAttributesW(path.c_str())==INVALID_FILE_ATTRIBUTES) return result;
    for (size_t i=0;i<result.shortcuts.size();++i) {
        const auto key=L"Hotkey"+std::to_wstring(i);
        wchar_t text[64];
        const auto length=GetPrivateProfileStringW(L"Native",key.c_str(),L"",text,DWORD(std::size(text)),path.c_str());
        if (!length) continue;
        if (length==std::size(text)-1) {
            std::wstring full(32768,L'\0');
            const auto fullLength=GetPrivateProfileStringW(L"Native",key.c_str(),L"",full.data(),
                DWORD(full.size()),path.c_str());
            full.resize(fullLength);
            if (const auto shortcut=ParseShortcut(std::move(full))) result.shortcuts[i]=*shortcut;
        } else if (const auto shortcut=ParseShortcut(text)) result.shortcuts[i]=*shortcut;
    }
    if (trayOnly) result.showIcon=GetPrivateProfileIntW(L"Native",L"ShowIcon",result.showIcon,path.c_str())!=0;
    else ReadFullSettings(path,result);
    return result;
}
NativeSettings ReadSettings(bool trayOnly=false) {
    const auto folder = SettingsFolder();
    return folder.empty() ? DefaultSettings() : ReadFile(folder+L"\\Native.ini",trayOnly);
}
#include "settings_view.inc"
}
NativeSettings DefaultSettings() {
    NativeSettings out;
    for (size_t i = 0; i<8; ++i)
        out.shortcuts[i] = {MOD_CONTROL|MOD_ALT|MOD_SHIFT,UINT('1'+i)};
    return out;
}
NativeSettings ReadSettingsFile(const std::wstring& path) { return ReadFile(path); }
unsigned RecordingFps(const NativeSettings& settings, bool gif) {
    constexpr unsigned videoRates[]{60,30,24}, gifRates[]{12,6,24};
    return gif ? gifRates[settings.gifRate] : videoRates[settings.recordingRate];
}
NativeSettings TraySettings() { return ReadSettings(true); }
NativeSettings& Settings() {
    static auto settings = ReadSettings();
    return settings;
}
std::wstring SettingsFolder() {
    wchar_t folder[32768]{};
    auto size = GetEnvironmentVariableW(L"WINSHOT_X_ROAMING_ROOT",folder,DWORD(std::size(folder)));
    if (!size) size=GetEnvironmentVariableW(L"APPDATA",folder,DWORD(std::size(folder)));
    return size && size < std::size(folder) ? std::wstring(folder) + L"\\WinShot" : std::wstring{};
}
std::wstring ShortcutText(Shortcut shortcut) {
    if (!shortcut.key) return L"Unassigned";
    std::wstring text;
    if (shortcut.modifiers & MOD_CONTROL) text += L"Ctrl+";
    if (shortcut.modifiers & MOD_ALT) text += L"Alt+";
    if (shortcut.modifiers & MOD_SHIFT) text += L"Shift+";
    if (shortcut.modifiers & MOD_WIN) text += L"Win+";
    if (shortcut.key >= VK_F1 && shortcut.key <= VK_F24) text += L"F" + std::to_wstring(shortcut.key - VK_F1 + 1);
    else text += wchar_t(shortcut.key);
    return text;
}
namespace {
std::wstring SanitizeFilename(std::wstring text,size_t maximum) {
    for (auto& c : text)
        if (c<32 || std::wstring_view(L"<>:\"/\\|?*").find(c)!=std::wstring_view::npos) c=L'-';
    const auto first=std::find_if_not(text.begin(),text.end(),[](wchar_t c) { return iswspace(c); });
    text.erase(text.begin(),first);
    if (text.size()>maximum) text.resize(maximum);
    if (!text.empty() && text.back()>=0xd800 && text.back()<=0xdbff) text.pop_back();
    while (!text.empty() && (iswspace(text.back()) || text.back()==L'.')) text.pop_back();
    return text;
}
}
std::wstring CaptureFilename(std::wstring_view pattern,std::wstring_view kind,std::wstring_view extension,
    SYSTEMTIME time,unsigned* counter,PCWSTR app,PCWSTR title) {
    wchar_t date[16]{}, clock[16]{};
    swprintf_s(date,L"%04u-%02u-%02u",unsigned(time.wYear),unsigned(time.wMonth),unsigned(time.wDay));
    swprintf_s(clock,L"%02u.%02u.%02u",unsigned(time.wHour),unsigned(time.wMinute),unsigned(time.wSecond));
    const auto fallback=std::wstring(L"WinShot ")+date+L" at "+clock;
    const auto application=SanitizeFilename(app,60);
    const auto windowTitle=SanitizeFilename(title,60);
    const auto appName=application.empty() ? L"Desktop" : application.c_str();
    std::wstring result;
    bool counted=false;
    const auto number=std::to_wstring(counter ? *counter : 1u);
    const std::pair<std::wstring_view,std::wstring_view> tokens[]{
        {L"{kind}",kind},{L"{date}",date},{L"{time}",clock},{L"{n}",number},
        {L"{app}",appName},{L"{title}",windowTitle.empty() ? appName : windowTitle.c_str()}};
    for (size_t i=0;i<pattern.size();) {
        bool replaced=false;
        if (pattern[i]==L'{') for (const auto& [token,value] : tokens) {
            if (pattern.size()-i<token.size() || _wcsnicmp(pattern.data()+i,token.data(),token.size())) continue;
            result.append(value);
            counted|=token==L"{n}";
            i+=token.size();
            replaced=true;
            break;
        }
        if (!replaced) result+=pattern[i++];
    }
    if (counted && counter) ++*counter;
    result=SanitizeFilename(std::move(result),220);
    if (std::none_of(result.begin(),result.end(),[](wchar_t c) { return iswalnum(c); })) result=fallback;
    return CaptureCollisionName(result,extension,1,false);
}
std::wstring CaptureCollisionName(std::wstring_view stem,std::wstring_view extension,unsigned index,bool explicitName) {
    std::wstring filename(stem);
    auto device=stem.substr(0,stem.find(L'.'));
    while (!device.empty() && device.back()==L' ') device.remove_suffix(1);
    const auto matches=[&](PCWSTR candidate) {
        return device.size()==wcslen(candidate) && !_wcsnicmp(device.data(),candidate,device.size());
    };
    if (matches(L"CON") || matches(L"PRN") || matches(L"NUL") || matches(L"AUX") ||
        (device.size()==4 && (!_wcsnicmp(device.data(),L"COM",3) || !_wcsnicmp(device.data(),L"LPT",3)) &&
        std::wstring_view(L"123456789\u00b9\u00b2\u00b3").find(device[3])!=device.npos)) filename.insert(0,1,L'_');
    if (index>1) filename+=(explicitName ? L" (" : L" ")+std::to_wstring(index)+(explicitName ? L")" : L"");
    if (!extension.empty()) {
        if (extension.front()!=L'.') filename+=L'.';
        filename.append(extension);
    }
    return filename;
}
std::wstring SuggestCaptureName(const std::wstring& folder,std::wstring_view stem,std::wstring_view extension) {
    for (UINT index=1;index<10000;++index) {
        auto name=CaptureCollisionName(stem,extension,index,true);
        if (folder.empty() || GetFileAttributesW((folder+L"\\"+name).c_str())==INVALID_FILE_ATTRIBUTES) return name;
    }
    Check(HRESULT_FROM_WIN32(ERROR_FILE_EXISTS));
    return {};
}
std::wstring CaptureFilenameForSave(std::wstring_view pattern,std::wstring_view kind,std::wstring_view extension,
    SYSTEMTIME time,HWND foreground) {
    static unsigned counter=1;
    wchar_t app[32768]{},title[256]{};
    if (foreground) {
        GetWindowTextW(foreground,title,int(std::size(title)));
        DWORD pid{};
        GetWindowThreadProcessId(foreground,&pid);
        Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,FALSE,pid));
        DWORD length=DWORD(std::size(app));
        if (process) QueryFullProcessImageNameW(process.value,0,app,&length);
    }
    auto name=wcsrchr(app,L'\\');
    name=name ? name+1 : app;
    if (auto ext=wcsrchr(name,L'.')) *ext=L'\0';
    return CaptureFilename(pattern,kind,extension,time,&counter,name,title);
}
namespace {
std::vector<wchar_t> ReadProfileList(const auto& read) {
    std::vector<wchar_t> data(1024);
    for (;;) {
        if (read(data.data(),DWORD(data.size()))<data.size()-2) return data;
        if (data.size()>=1024*1024) Check(HRESULT_FROM_WIN32(ERROR_BUFFER_OVERFLOW));
        data.resize(data.size()*2);
    }
}
void PreserveCompatibilityValues(const std::wstring& path,std::wstring& settings) {
    const auto sections=ReadProfileList([&](wchar_t* data,DWORD size) {
        return GetPrivateProfileSectionNamesW(data,size,path.c_str());
    });
    const auto known=settings;
    auto append=[&](PCWSTR section,bool native) {
        const auto entries=ReadProfileList([&](wchar_t* data,DWORD size) {
            return GetPrivateProfileSectionW(section,data,size,path.c_str());
        });
        if (!native) settings+=L"\r\n["+std::wstring(section)+L"]\r\n";
        for (const auto* entry=entries.data();*entry;entry+=wcslen(entry)+1) {
            const auto* equal=wcschr(entry,L'=');
            const auto size=equal ? size_t(equal-entry)+1 : 0;
            bool alreadySaved{};
            if (native && size) for (size_t begin=known.find(L'\n')+1;begin<known.size();) {
                const auto end=known.find(L'\n',begin);
                if (end-begin>=size && !_wcsnicmp(known.data()+begin,entry,size)) {
                    alreadySaved=true;
                    break;
                }
                if (end==std::wstring::npos) break;
                begin=end+1;
            }
            if (!alreadySaved) { settings+=entry; settings+=L"\r\n"; }
        }
    };
    append(L"Native",true);
    for (const auto* name=sections.data();*name;name+=wcslen(name)+1)
        if (_wcsicmp(name,L"Native")) append(name,false);
}
}
void WriteSettingsFile(const std::wstring& path, const NativeSettings& settings) {
    if (std::wstring_view(path).ends_with(L".json")) Check(E_INVALIDARG);
    auto text = std::wstring(L"\uFEFF[Native]\r\nFolder=")+settings.folder+L"\r\nName="+settings.name+L"\r\n";
    for (size_t i = 0; i < settings.shortcuts.size(); ++i)
        text += L"Hotkey"+std::to_wstring(i)+L"="+ShortcutText(settings.shortcuts[i])+L"\r\n";
    const auto append=[&](std::wstring key, unsigned value) {
        text+=key+L"="+std::to_wstring(value)+L"\r\n";
    };
    for (size_t i=0;i<std::size(BehaviorFlags);++i) append(BehaviorKeys[i],settings.*BehaviorFlags[i]);
    append(L"ShutterSound",settings.shutterSound);
    for (const auto& option : Options) append(option.key,settings.*option.value);
    for (const auto& item : NewSettings) append(item.key,settings.*item.value);
    for (size_t i=0;i<std::size(InputKeys);++i) append(InputKeys[i],settings.recordingInputs[i]);
    text+=L"OcrLanguage="+settings.ocrLanguage+L"\r\n";
    const auto r=settings.rememberRecording ? settings.lastRecording : RECT{};
    text+=L"LastRecordingRegion="+std::to_wstring(r.left)+L","+std::to_wstring(r.top)+L","+
        std::to_wstring(Width(r))+L","+std::to_wstring(Height(r))+L"\r\n";
    for (size_t i=0;i<settings.screenshot.size();++i) {
        append(L"Screenshot"+std::to_wstring(i),settings.screenshot[i]);
        if (i!=2) append(L"Recording"+std::to_wstring(i),settings.recording[i]);
    }
    PreserveCompatibilityValues(path,text);
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(text.data()),text.size()*sizeof(wchar_t));
}
void StoreSettings(const NativeSettings& settings) {
    const auto folder = SettingsFolder();
    if (folder.empty()) Check(E_FAIL);
    if (!CreateDirectoryW(folder.c_str(),nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    WriteSettingsFile(folder+L"\\Native.ini",settings);
}
namespace {
int CALLBACK InitializeFolderPicker(HWND window, UINT message, LPARAM, LPARAM initialFolder) {
    if (message==BFFM_INITIALIZED && initialFolder)
        SendMessageW(window,BFFM_SETSELECTIONW,TRUE,initialFolder);
    return 0;
}
}
std::wstring PickFolder(HWND owner, PCWSTR title, PCWSTR initialFolder) {
    wchar_t name[MAX_PATH]{};
    const UINT flags=BIF_RETURNONLYFSDIRS|(initialFolder ? BIF_EDITBOX : 0);
    BROWSEINFOW browse{owner,nullptr,name,title,flags,InitializeFolderPicker,
        reinterpret_cast<LPARAM>(initialFolder),0};
    const auto item=SHBrowseForFolderW(&browse);
    if (!item) return {};
    const auto found=SHGetPathFromIDListW(item,name);
    CoTaskMemFree(item);
    return found ? std::wstring(name) : std::wstring{};
}
namespace {
bool HardwareRecordingAvailable() {
    if (FAILED(MFStartup(MF_VERSION,MFSTARTUP_LITE))) return false;
    MFT_REGISTER_TYPE_INFO output{MFMediaType_Video,MFVideoFormat_H264};
    IMFActivate** encoders{};
    UINT32 count{};
    const auto status=MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER,MFT_ENUM_FLAG_HARDWARE,nullptr,&output,&encoders,&count);
    for (UINT32 i=0;i<count;++i) encoders[i]->Release();
    CoTaskMemFree(encoders);
    MFShutdown();
    return SUCCEEDED(status) && count!=0;
}
struct SettingsWindow {
    HWND window{};
    Dialog& dialog;
    SettingsWindow(Dialog& d, HWND owner, bool fit) : dialog(d) {
        const auto instance=GetModuleHandleW(nullptr);
        constexpr auto clsName=L"WinShotX.Native.Settings";
        const WNDCLASSW cls{0,SettingsProc,0,0,instance,nullptr,LoadCursorW(nullptr,IDC_ARROW),nullptr,nullptr,clsName};
        if (!RegisterClassW(&cls) && GetLastError()!=ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
        constexpr DWORD style=WS_CAPTION|WS_SYSMENU|WS_CLIPCHILDREN;
        RECT size{0,0,SettingsWidth,SettingsHeight};
        AdjustWindowRectExForDpi(&size,style,FALSE,0,GetDpiForSystem());
        MONITORINFO monitor{sizeof(monitor)};
        GetMonitorInfoW(MonitorFromWindow(owner,MONITOR_DEFAULTTOPRIMARY),&monitor);
        const auto work=monitor.rcWork;
        const auto scale=fit ? std::min({float(GetDpiForSystem())/96.f,
            float(Width(work)-32)/Width(size),float(Height(work)-32)/Height(size)}) : 1.f;
        const auto w=int(Width(size)*scale), h=int(Height(size)*scale);
        window=CreateWindowExW(0,clsName,L"WinShot X Settings",style,work.left+(Width(work)-w)/2,
            work.top+(Height(work)-h)/2,w,h,owner,nullptr,instance,nullptr);
        if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
        d.window=window;
        d.field=CreateWindowExW(0,L"EDIT",L"",WS_CHILD|ES_AUTOHSCROLL,0,0,0,0,
            window,nullptr,instance,nullptr);
        if (!d.field) {
            const auto error=GetLastError();
            DestroyWindow(window);
            Check(HRESULT_FROM_WIN32(error));
        }
        RECT client{};
        GetClientRect(window,&client);
        d.editFont=CreateFontW(-MulDiv(14,Height(client),SettingsHeight),0,0,0,FW_NORMAL,FALSE,FALSE,FALSE,
            DEFAULT_CHARSET,OUT_DEFAULT_PRECIS,CLIP_DEFAULT_PRECIS,CLEARTYPE_QUALITY,DEFAULT_PITCH,L"Segoe UI");
        SendMessageW(d.field,WM_SETFONT,reinterpret_cast<WPARAM>(d.editFont),FALSE);
        SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(&d));
        SetAppWindowIcons(window);
        ui::DarkTitle(window);
    }
    ~SettingsWindow() {
        if (IsWindow(window)) DestroyWindow(window);
        if (dialog.editFont) DeleteObject(dialog.editFont);
    }
};
}
bool EditSettings(HWND owner, NativeSettings& candidate) {
    Dialog d{};
    d.SetValues(candidate);
    OpenSettingsGraphics(d);
    d.hardware=HardwareRecordingAvailable();
    d.languages=OcrLanguages();
    d.languages.insert(d.languages.begin(),std::wstring{});
    if (std::find(d.languages.begin(),d.languages.end(),candidate.ocrLanguage)==d.languages.end())
        d.languages.push_back(candidate.ocrLanguage);
    SettingsWindow window(d,owner,true);
    Refresh(d);
    struct Owner {
        HWND hwnd;
        bool enabled;
        ~Owner() { if (enabled) EnableWindow(hwnd,TRUE); }
    } restore{owner,IsWindowEnabled(owner)!=FALSE};
    if (restore.enabled) EnableWindow(owner,FALSE);
    ShowWindow(d.window,SW_SHOW);
    SetFocus(d.window);
    MSG msg{};
    while (IsWindow(d.window)) {
        const auto status=GetMessageW(&msg,nullptr,0,0);
        if (status<=0) { if (!status) PostQuitMessage(int(msg.wParam)); break; }
        if (msg.hwnd==d.field && msg.message==WM_KEYDOWN &&
            (msg.wParam==VK_RETURN || msg.wParam==VK_ESCAPE || msg.wParam==VK_TAB)) {
            EndEdit(d);
            SetFocus(d.window);
            if (msg.wParam==VK_TAB) SendMessageW(d.window,WM_KEYDOWN,VK_TAB,msg.lParam);
            else Refresh(d);
        } else { TranslateMessage(&msg); DispatchMessageW(&msg); }
    }
    if (d.accept) candidate=std::move(d.values);
    return d.accept;
}
Image SettingsVisual(ID3D11Device* device,unsigned page) {
    Dialog d{};
    d.SetValues(DefaultSettings());
    d.values.folder=L"C:\\Pictures\\WinShot";
    d.hardware=page==RecordingPage && HardwareRecordingAvailable();
    d.page=page;
    OpenSettingsGraphics(d,device);
    return SettingsPixels(d);
}
void RenderSettingsProof(ID3D11Device* device, PCWSTR directory) {
    for (unsigned i=0;i<std::size(Tabs);++i) {
        const auto image=SettingsVisual(device,i);
        const auto bytes=EncodePng(image);
        const auto path=std::wstring(directory)+L"\\settings-v2-"+Tabs[i].file+L".png";
        WriteLocalFile(path.c_str(),bytes.data(),bytes.size());
    }
}
void TestSettingsPage(ID3D11Device* device,unsigned page,PCWSTR base) {
    Dialog d{};
    d.SetValues(DefaultSettings());
    OpenSettingsGraphics(d,device);
    SettingsWindow window(d,nullptr,false);
    Refresh(d);
    const auto clickAt=[&](int x,int y) {
        RECT r{};
        GetClientRect(d.window,&r);
        const auto point=MAKELPARAM(MulDiv(x,Width(r),SettingsWidth),MulDiv(y,Height(r),SettingsHeight));
        SendMessageW(d.window,WM_LBUTTONDOWN,MK_LBUTTON,point);
        SendMessageW(d.window,WM_LBUTTONUP,0,point);
    };
    const auto click=[&](int x,int y){clickAt(int(std::lround(PageX(float(x)))),y);};
    const auto tab=TabBox(page);
    clickAt(int((tab.left+tab.right)/2),35);
    if (d.page!=page || d.surface.width!=SettingsWidth || d.surface.height!=SettingsHeight) Check(E_FAIL);
    const auto pixel=[&](unsigned x,unsigned y) {
        const auto i=(size_t(y)*d.surface.width+x)*4;
        const auto& b=d.surface.pixels;
        return unsigned(b[i]) | (unsigned(b[i+1])<<8) | (unsigned(b[i+2])<<16);
    };
    if (pixel(unsigned(tab.left+8),32)!=0x25384F || pixel(12,350)!=0x1C1C1E) Check(E_FAIL);
    switch (page) {
    case General: click(861,176); click(485,500); click(864,615); break;
    case Shortcuts:
        click(655,152);
        if (d.editing!=0) Check(E_FAIL);
        SetWindowTextW(d.field,d.keys[1].c_str());
        if (!d.Conflict(0) || !d.Conflict(1)) Check(E_FAIL);
        click(853,152);
        if (d.Conflict(0) || d.keys[0]!=ShortcutText(DefaultSettings().shortcuts[0])) Check(E_FAIL);
        click(655,152);
        SetWindowTextW(d.field,L"Ctrl+Shift+F8");
        break;
    case QuickAccessPage:
        for (unsigned i=0;i<4;++i) {
            click(i&1 ? 485 : 293,i&2 ? 323 : 226);
            if (d.values.quickCorner!=i) Check(E_FAIL);
            const float scale=float(d.values.quickScale)/100;
            const unsigned glowX=i&1 ? 479 : 301;
            const unsigned glowY=i&2 ? unsigned(344-35*scale+2) : 213;
            if (pixel(unsigned(PageX(float(glowX))),glowY)!=0x0A84FF) Check(E_FAIL);
        }
        click(625,227); click(841,400); click(862,468); click(690,498);
        break;
    case RecordingPage:
        click(648,177); click(830,216);
        for (const auto y:{337,367,449,515,548}) click(864,y);
        click(506,482);
        break;
    case Screenshots:
        click(827,175); click(288,342);
        if (d.editing!=EditName) Check(E_FAIL);
        SetWindowTextW(d.field,L"QA {date}");
        click(373,342); click(456,342);
        if (CaptureFilename(d.values.name,L"capture",ScreenshotExtension(d.values.imageFormat),
            {2026,12,0,20,14,32,8,0})!=L"QA 2026-12-20 2026-12-20 14.32.08.jpg") Check(E_FAIL);
        break;
    case Annotate: click(710,178); click(745,227); click(709,368); click(863,418); break;
    case Advanced: click(861,373); click(861,305); click(861,530); click(861,566); click(861,602); click(840,638); break;
    case About:
        if (!SendMessageW(d.window,WM_GETICON,ICON_SMALL,0) ||
            !SendMessageW(d.window,WM_GETICON,ICON_BIG,0) || pixel(unsigned(PageX(568)),218)==0x262628) Check(E_FAIL);
        break;
    }
    click(861,710);
    if (!d.accept) Check(E_FAIL);
    const auto path=std::wstring(base)+L".settings-tab.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    WriteSettingsFile(path,d.values);
    const auto v=ReadSettingsFile(path);
    switch (page) {
    case General: if (!v.startAtLogin || v.screenshot[0] || !v.ocrJoin) Check(E_FAIL); break;
    case Shortcuts: if (v.shortcuts[0]!=Shortcut{MOD_CONTROL|MOD_SHIFT,VK_F8}) Check(E_FAIL); break;
    case QuickAccessPage:
        if (v.quickCorner!=0 || v.quickScale!=150 || !v.quickDismiss || v.quickDismissSeconds!=5) Check(E_FAIL);
        break;
    case RecordingPage:
        if (RecordingFps(v,false)!=30 || v.recordingQuality!=2 || v.cameraCorner!=0 ||
            v.recordingInputs!=std::array<unsigned,5>{1,1,1,1,1}) Check(E_FAIL);
        break;
    case Screenshots:
        if (v.imageFormat!=unsigned(ImageFormat::Jpeg) || v.name!=L"QA {date} {date} {time}") Check(E_FAIL);
        break;
    case Annotate:
        if (v.annotateColor!=2 || v.annotateStroke!=2 || v.redactionStyle!=1 || v.sanitizedExport) Check(E_FAIL);
        break;
    case Advanced: if (!v.downscaleHiDpi || !v.rememberAllInOne || v.ocrAutoCopy || v.ocrShowCard || v.ocrDetectQr || v.ocrDismissSeconds) Check(E_FAIL); break;
    }
}
void TestSettingsPersistence(PCWSTR base) {
    const auto path=std::wstring(base)+L".settings.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    constexpr wchar_t seed[]=L"\uFEFF[Native]\r\nHotkey0=Ctrl+Alt+F8\r\nHotkey1=invalid\r\n"
        L"Name={kind} prior\r\nFolder=C:\\Fixture\r\nShowIcon=0\r\nRecording2=0\r\n";
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(seed),sizeof(seed)-sizeof(wchar_t));
    const auto defaults=DefaultSettings();
    auto legacy=ReadSettingsFile(path);
    if (legacy.shortcuts[0]!=Shortcut{MOD_CONTROL|MOD_ALT,VK_F8} ||
        legacy.shortcuts[1]!=defaults.shortcuts[1] || legacy.name!=L"{kind} prior" ||
        legacy.folder!=L"C:\\Fixture" || legacy.showIcon || legacy.screenshot!=defaults.screenshot ||
        legacy.recording!=defaults.recording || legacy.checkUpdates!=defaults.checkUpdates) Check(E_FAIL);
    legacy.screenshot={false,false,true,true};
    legacy.recording={false,true,true,true};
    legacy.shutterSound=2;
    legacy.playSounds=true;
    WriteSettingsFile(path,legacy);
    const auto reopened=ReadSettingsFile(path);
    const auto tray=ReadFile(path,true);
    if (reopened.shortcuts!=legacy.shortcuts || reopened.folder!=legacy.folder || reopened.name!=legacy.name ||
        reopened.showIcon!=legacy.showIcon || reopened.screenshot!=legacy.screenshot ||
        reopened.recording!=legacy.recording || reopened.shutterSound!=2 || !reopened.playSounds ||
        tray.shortcuts!=legacy.shortcuts || tray.showIcon!=legacy.showIcon) Check(E_FAIL);
}
void TestShippedSettingsSnapshot(PCWSTR base) {
    const auto path=std::wstring(base)+L".shipped.json";
    const auto native=std::wstring(base)+L".shipped.ini";
    struct Cleanup { const std::wstring& a; const std::wstring& b;
        ~Cleanup() { DeleteFileW(a.c_str()); DeleteFileW(b.c_str()); } } cleanup{path,native};
    constexpr std::string_view snapshot=R"json({
        "HotkeyCaptureRegion":"Alt+S","HotkeyCaptureWindow":"Alt+W","HotkeyCaptureFullscreen":"Alt+F",
        "HotkeyRecord":"Alt+R","HotkeyOcr":"Alt+Q","HotkeyAllInOne":"Alt+A","HotkeyPickColor":"Alt+C",
        "HotkeyScrolling":"Ctrl+Shift+S","HotkeyCapturePrevious":"Ctrl+Shift+6",
        "HotkeyMeasure":"Ctrl+Shift+9","HotkeyHistory":"Ctrl+Shift+0","HotkeyPinLast":"Alt+P",
        "HotkeySelfTimer":"","HotkeyLoadClipboard":"","HotkeyPinCloseAll":"","HotkeyPinToggleVisibility":"",
        "OverlayAutoClose":false,"OverlayAutoCloseSeconds":0,"CrosshairMode":"command","PlaySounds":false,
        "OcrLanguage":"auto","OcrAutoCopy":false,"OcrShowCard":false,"OcrDismissSeconds":8,
        "RecordingShowOverlay":true,"RecordingOpenEditor":false,"EditorSnapping":true,
        "EditorZoomMode":"Fit","EditorPinDock":"Right","AlwaysOnTop":true,
        "SmoothPencil":false,"InverseArrowDirection":true,"SelectorHintSessions":9,
        "EditorPinnedTools":[{"Kind":"Arrow","StrokeWidth":2.5,"StrokeColor":"#0A84FF"}],
        "EditorToolKeyBindings":{"pencil":"P"},"SavedColors":["#0A84FF"]
    })json";
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(snapshot.data()),snapshot.size());
    const auto loaded=ReadSettingsFile(path);
    const auto check=[](const NativeSettings& settings) {
        const UINT chord=MOD_CONTROL|MOD_SHIFT;
        const std::array<Shortcut,16> expected{{{MOD_ALT,'S'},{MOD_ALT,'F'},{MOD_ALT,'R'},{MOD_ALT,'Q'},
            {MOD_ALT,'C'},{chord,'S'},{MOD_ALT,'A'},{MOD_ALT,'W'},{chord,'0'},{chord,'6'},{chord,'9'},
            {},{},{},{},{MOD_ALT,'P'}}};
        if (settings.shortcuts!=expected || settings.quickDismiss || settings.quickDismissSeconds ||
            settings.crosshairMode || settings.playSounds || !settings.recording[0] || settings.recording[3] ||
            !settings.editorSnapping || settings.editorZoomMode || !settings.editorDockRight ||
            !settings.editorTopmost || settings.smoothPen || !settings.inverseArrow ||
            settings.selectorHintSessions!=5 || !settings.ocrLanguage.empty() || settings.ocrAutoCopy ||
            settings.ocrShowCard || settings.ocrDismissSeconds!=8) Check(E_FAIL);
    };
    check(loaded);
    WriteSettingsFile(native,loaded);
    check(ReadSettingsFile(native));
    if (!WritePrivateProfileStringW(L"Native",L"OcrLanguage",L"auto",native.c_str())) Check(E_FAIL);
    check(ReadSettingsFile(native));
    std::ifstream original(std::filesystem::path(path),std::ios::binary);
    if (std::string(std::istreambuf_iterator<char>(original),{})!=snapshot) Check(E_FAIL);
}
void TestSettingsCompatibility(ID3D11Device* device,PCWSTR base) {
    const auto path=std::wstring(base)+L".settings-compatibility.ini";
    struct Cleanup { PCWSTR path; ~Cleanup(){DeleteFileW(path);} } cleanup{path.c_str()};
    constexpr wchar_t seed[]=L"\uFEFF[Native]\r\nQuickCorner=2\r\nLegacyPreviewMode=Custom\r\n"
        L"LegacyRecordingFlag=\r\n\r\n[Future]\r\nResolutionProfile=Native\r\n";
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(seed),sizeof(seed)-sizeof(wchar_t));
    auto saved=ReadSettingsFile(path);
    if (saved.quickCorner!=2) Check(E_FAIL);
    saved.quickCorner=1;
    WriteSettingsFile(path,saved);
    const auto read=[&](PCWSTR section,PCWSTR key) {
        wchar_t value[64]{};
        GetPrivateProfileStringW(section,key,L"missing",value,DWORD(std::size(value)),path.c_str());
        return std::wstring(value);
    };
    if (ReadSettingsFile(path).quickCorner!=1 || read(L"Native",L"LegacyPreviewMode")!=L"Custom" ||
        !read(L"Native",L"LegacyRecordingFlag").empty() || read(L"Future",L"ResolutionProfile")!=L"Native") Check(E_FAIL);
    for (unsigned page=0;page<std::size(Tabs);++page) {
        Dialog before,after;
        before.page=after.page=page;
        before.SetValues(saved);
        after.SetValues(ReadSettingsFile(path));
        OpenSettingsGraphics(before,device);
        OpenSettingsGraphics(after,device);
        if (SettingsPixels(before).pixels!=SettingsPixels(after).pixels) Check(E_FAIL);
    }
}
void TestSettings() {
    if (ParseShortcut(L"ctrl+alt+F8") != Shortcut{MOD_CONTROL|MOD_ALT,VK_F8} ||
        ParseShortcut(L"Ctrl+Ctrl+A") || ParseShortcut(L"Q") ||
        CaptureFilename(L"{kind} {date} {time}",L"capture",L".png",{2026,12,0,19,23,1,2,0}) !=
            L"capture 2026-12-19 23.01.02.png") Check(E_FAIL);
}
}
