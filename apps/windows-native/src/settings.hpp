#pragma once
#include "native.hpp"

namespace ws {
struct Shortcut {
    UINT modifiers{}, key{};
    bool operator==(const Shortcut&) const = default;
};
enum class ImageFormat { Png, Bmp, WebP, Jpeg };
inline constexpr unsigned AnnotationColors[]{0xFF453A,0x30D158,0x0A84FF,0xFF9F0A,0x1C1C1E,0xFFFFFF};
struct NativeSettings {
    std::array<Shortcut,16> shortcuts{};
    std::wstring folder;
    bool startAtLogin{}, checkUpdates{true}, playSounds{}, showIcon{true}, hideDesktopIcons{};
    unsigned shutterSound{}, selfTimerSeconds{3};
    // Card, clipboard, export, editor. Recording always saves a file.
    std::array<bool,4> screenshot{true,true,false,false};
    std::array<bool,4> recording{true,false,true,false};
    unsigned screenshotCursor{}, imageFormat{}, downscaleHiDpi{}, historyAge{}, recordingRate{}, gifRate{};
    unsigned screenshotBackground{}, backgroundColor{}, backgroundShadow{}, trimWindowShadow{};
    unsigned windowBackground{}, windowPadding{1}, freezeScreen{1}, askForName{};
    unsigned ocrAutoCopy{1}, ocrShowCard{1}, ocrDismissSeconds{5}, ocrDetectQr{1};
    unsigned notifyOcr{}, notifyCopy{2}, notifySave{2};
    unsigned crosshairMode{}, showCrosshair{1}, showMagnifier{}, adjustSelection{1}, rememberAllInOne{};
    unsigned measureTolerance{}, historyEnabled{1}, ocrJoin{}, ocrDetectLinks{1}, editorTopmost{}, screenshotPin{};
    unsigned quickCorner{3}, quickScale{100}, quickDismiss{}, quickDismissSeconds{8};
    unsigned quickSaveImmediately{}, quickDismissAction{}, quickActiveDisplay{1}, quickCloseAfterDrag{};
    unsigned pinCorners{}, pinShadow{}, pinBorder{};
    unsigned recordingQuality{}, cameraCorner{3}, recordingCursor{1}, recordingTimer{1};
    unsigned countdown{}, recordingControls{1}, scaleVideo{}, maxResolution{}, rememberRecording{};
    unsigned commandsOnly{1}, keyPosition{4}, hideCursorTyping{};
    RECT lastRecording{};
    std::array<unsigned,5> recordingInputs{};
    unsigned autoExpandCanvas{}, gifQuality{}, gifSize{}, optimizeGif{1};
    unsigned selectorHintSessions{}, editorSnapping{}, editorZoomMode{}, editorDockRight{};
    unsigned smoothPen{1}, inverseArrow{}, annotateColor{}, annotateStroke{}, redactionStyle{}, sanitizedExport{1};
    std::wstring ocrLanguage;
    std::wstring name{L"WinShot X {kind} {date} {time}"};
};
Image FrameScreenshot(Image source,HWND window,RECT area,const NativeSettings& settings);
NativeSettings ReadSettingsFile(const std::wstring& path);
void WriteSettingsFile(const std::wstring& path, const NativeSettings& settings);
unsigned RecordingFps(const NativeSettings& settings, bool gif);
NativeSettings DefaultSettings();
NativeSettings TraySettings();
NativeSettings& Settings();
std::wstring SettingsFolder();
std::wstring ShortcutText(Shortcut shortcut);
std::wstring CaptureFilename(std::wstring_view pattern, std::wstring_view kind, std::wstring_view extension,
    SYSTEMTIME time,unsigned* counter=nullptr,PCWSTR app=L"",PCWSTR title=L"");
void RememberSavedCapture(const NativeSettings& settings,const std::wstring& path);
std::wstring CaptureFilenameForSave(std::wstring_view pattern,std::wstring_view kind,
    std::wstring_view extension,SYSTEMTIME time,HWND foreground);
std::wstring CaptureCollisionName(std::wstring_view stem,std::wstring_view extension,unsigned index,bool explicitName);
std::wstring SuggestCaptureName(const std::wstring& folder,std::wstring_view stem,std::wstring_view extension);
std::wstring PickFolder(HWND owner, PCWSTR title, PCWSTR initialFolder=nullptr);
bool EditSettings(HWND owner, NativeSettings& candidate);
void StoreSettings(const NativeSettings& settings);
void TestSettings();
void TestShippedSettingsSnapshot(PCWSTR base);
void TestSettingsPersistence(PCWSTR base);
void TestSettingsCompatibility(ID3D11Device* device,PCWSTR base);
void TestSettingsPage(ID3D11Device* device, unsigned page, PCWSTR base);
PCWSTR ScreenshotExtension(unsigned format);
bool WebPExportAvailable();
}
