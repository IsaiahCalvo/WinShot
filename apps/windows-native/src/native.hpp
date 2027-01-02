#pragma once
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <wrl/client.h>
#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <span>
#include <functional>
#include <string_view>
#include <vector>

namespace ws {
using Microsoft::WRL::ComPtr;
using Clock = LARGE_INTEGER;
inline Clock Now() { Clock tick{}; QueryPerformanceCounter(&tick); return tick; }
double Milliseconds(Clock start);
inline int Width(RECT r) { return r.right - r.left; }
inline int Height(RECT r) { return r.bottom - r.top; }
void Check(HRESULT hr);
struct Handle {
    HANDLE value{};
    explicit Handle(HANDLE handle = nullptr) : value(handle == INVALID_HANDLE_VALUE ? nullptr : handle) {}
    ~Handle() { if (value) CloseHandle(value); }
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    explicit operator bool() const { return value != nullptr; }
};
struct Image {
    UINT width{}, height{};
    std::vector<std::uint8_t> pixels;
};
std::vector<RECT> ConcealWordBoxes(const Image& crop);
struct OcrWord { RECT bounds; std::wstring text; bool newLine; };
std::vector<OcrWord> ReadOcrWords(const Image& image,std::wstring_view language={});
HICON AppIcon(int width, int height);
void SetAppWindowIcons(HWND window);
Image AppIconPixels(unsigned size);
void TestAppIcon();
struct Display {
    RECT bounds{};
    HMONITOR monitor{};
    UINT dpi{96};
    DXGI_MODE_ROTATION rotation{};
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<IDXGIOutput1> output;
    ComPtr<IDXGIOutputDuplication> duplication;
    HRESULT duplicationError{DXGI_ERROR_UNSUPPORTED};
    ComPtr<ID3D11Texture2D> snapshot;
    const char* backend{};
};
struct CompositionCache;
class Desktop {
public:
    std::vector<Display> displays;
    RECT bounds{};
    std::shared_ptr<CompositionCache> composition;
    void Initialize();
    void ReopenDuplication();
    bool Freeze(UINT timeout, bool allowWgc);
    bool Refresh(Display& display, UINT timeout, bool allowWgc);
    Image Crop(RECT area) const;
    Image Screenshot(RECT area,bool downscale,bool cursor=false,const CURSORINFO* sampledCursor=nullptr) const;
};
void TestRotation(ID3D11Device* device, ID3D11DeviceContext* context);
ComPtr<ID3D11Texture2D> CaptureWgc(Display& display, ULONGLONG deadline);
struct WgcStream;
std::shared_ptr<WgcStream> OpenWgc(const Display& display);
bool PollWgc(WgcStream& stream, Display& display);
ComPtr<ID3D11Texture2D> Texture(ID3D11Device* device, UINT width, UINT height,
    DXGI_FORMAT format, UINT bind, D3D11_USAGE usage = D3D11_USAGE_DEFAULT, UINT cpu = 0);
std::vector<std::uint8_t> EncodePng(const Image& image);
std::vector<std::uint8_t> EncodeJpeg(const Image& image);
void CopyImage(HWND owner, const Image& image);
void CopyText(HWND owner, const std::wstring& text);
std::wstring ColorAt(const Image& image);
std::array<std::wstring, 4> ColorRows(const Image& image);
std::wstring Recognize(const Image& image, std::wstring_view language={}, bool join=false);
std::vector<std::wstring> OcrLanguages();
std::wstring RecognizeCapture(const Image& image);
bool CheckOcr();
Image OcrFixture(ID3D11Device* device=nullptr,PCWSTR firstLine=L"WINSHOT NATIVE TEST");
void WarmOcr();
void DismissOcrCard();
void TestScrollHud(PCWSTR report);
void TestResultCard(PCWSTR report);
bool CopyOcrCapture(HWND owner,const Image& image);
void TestOcrFormatting(bool links);
void TestOcrLinkMenu(std::wstring_view text,bool enabled,PCWSTR url);
void TestOcr(ID3D11Device* device,PCWSTR base=nullptr,unsigned control=0);
void TestEditorTopmost(PCWSTR base);
void TestEditorFlip(ID3D11Device* device);
void TestEditorResize(ID3D11Device* device);
void TestEditorCrop(ID3D11Device* device);
void TestMarkCommands(unsigned control);
void TestConfiguredRecording(ID3D11Device* device,PCWSTR base,bool gif);
void TestRecordingQuality(ID3D11Device* device,PCWSTR base);
void TestRecordingPreference(ID3D11Device* device,PCWSTR base,unsigned control);
void TestSelfTimer(PCWSTR base);
Image ReadClipboardImage(HWND owner);
std::wstring ReadClipboardText(HWND owner);
void ApplyEditorTopmost(bool enabled);
void TestAddCapture(ID3D11Device* device,PCWSTR base,bool gif);
void TestRound11Editor(unsigned control);
void TestEditorWordRedaction();
void TestEditorMarkClipboard();
void TestEditorPreferences(bool dock);
void TestEditorKeyboardLayout();
void TestEditorHandoffs();
void TestPinActions();
void TestGifPreferences(PCWSTR base,unsigned control);
void TestEditorPaste(HWND owner);
void TestEditorTopmostLive(PCWSTR base);
enum class Action { None, Region, Window, Fullscreen, All, Color, Ocr, Record, Exit, Scroll, History,
    Copy, Edit, Save, Pin, Settings, Previous, Measure, TogglePins, ClosePins, SelfTimer, LoadClipboard, TimedFullscreen, PinLast };
enum PostCapture : unsigned { PostCard=1, PostCopy=2, PostSave=4, PostEdit=8, PostPin=16 };
struct CaptureCommand {
    Action action{};
    unsigned then{}, delay{};
    RECT area{};
};
struct Selection {
    RECT area{};
    Action action{};
    POINT start{}, end{};
    std::vector<RECT> regions{};
    HWND window{}, interrupted{};
    bool keepSnapshot{};
};
void ShowToast(PCWSTR message);
void NotifyCapture(HWND host,unsigned style,PCWSTR message);
void ShowCountdown(unsigned seconds,RECT area);
void CloseFeedback();
void DeleteOwnedTemporaries();
UINT MonitorDpi(HMONITOR monitor,bool physical=false);
void ShowMeasurement(HWND owner,const Desktop& desktop,POINT start,POINT end);
struct MeasurementGuide { POINT start,end; std::wstring report; };
std::span<const MeasurementGuide> MeasurementGuides();
void TestMeasurement(ID3D11Device* device,bool contrast);
void TestMeasurementCopy(HWND owner);
void TestMeasurementGuides();
void TestScreenshotScale(ID3D11Device* device,PCWSTR base,bool settings);
void TestScreenshotCursor(ID3D11Device* device,PCWSTR base);
struct SelectorDispatch {
    HWND host{};
    bool interrupted{};
};
Selection Select(Desktop& desktop, Action mode,RECT initial={},SelectorDispatch* dispatch=nullptr);
void TestCaptureDispatch();
void TestWarmCards();
void TestWarmEditors();
void DrainScreenshotJobs(bool wait);
RECT PreviousRegion(RECT previous,RECT desktop);
void TestPreviousRegion();
void TestSelectorSettings(ID3D11Device* device,PCWSTR base,unsigned control);
double TestOverlay(Desktop& desktop);
void TestSelectorGeometry();
void TestPopupWindowTargets();
void TestSelectorInput(ID3D11Device* device,PCWSTR base,unsigned control);
void TestSelectorNudge();
void TestMixedDpiGeometry(ID3D11Device* device);
void TestSelectorEdges();
void TestSelectorActions();
void Edit(Image image);
enum class QuickEdit { Annotate, Backdrop, Resize };
HWND EditCardImage(Image image,QuickEdit mode,std::function<void(Image)> onApply);
void TestApplyCardEditor(HWND window,QuickEdit mode);
void TestCardEditorReturn(QuickEdit mode);
void TestCardFocusedKeys();
bool CanRestoreCapture();
void RestoreCapture(HWND owner);
void TestCardRestore();
void TestSharePayload(PCWSTR base);
struct FileShare;
inline constexpr UINT_PTR ShareTimeout=0x7041;
void ShareLocalFile(HWND owner,std::wstring path,std::shared_ptr<FileShare>& session);
void CheckShare(HWND owner,std::shared_ptr<FileShare>& session);
void PrintLocalImage(HWND owner,const Image& image);
void RevealLocalFile(PCWSTR path);
void RestoreLocalCapture(HWND owner,PCWSTR path);
void OpenWithRegisteredApp(HWND owner,PCWSTR path);
ComPtr<IDataObject> ShellFileData(PCWSTR path);
void TestOpenWithFile(PCWSTR path);
void TestCardOpenWith(PCWSTR base);
HWND OpenImageFile(const wchar_t* path, bool show=true);
int RunFileEditor(const wchar_t* path);
using MediaExported = std::function<void(const std::wstring&,Image)>;
bool EditMediaFile(const wchar_t* path, bool standalone, MediaExported exported={}, HWND* opened=nullptr);
Image DecodeLocalImage(const wchar_t* path);
std::wstring PickLocalFile(HWND owner, const wchar_t* filter);
std::wstring ParseEditUri(std::wstring_view uri);
void RememberLocalFile(std::wstring path);
void ShowHistory(HWND owner);
std::vector<std::wstring> RecentCaptureFiles(size_t limit);
bool RecentCapturePresent(PCWSTR path);
bool RecentCaptureCanPin(PCWSTR path);
HBITMAP RecentCaptureThumbnail(PCWSTR path);
void OpenRecentCapture(HWND owner,PCWSTR path,unsigned action);
void TestHistoryRound16(PCWSTR base);
void TestPinWorkArea();
std::vector<std::uint8_t> EncodeLocalImageLike(PCWSTR path,const Image& image);
bool CanPinLastCapture();
void PinLastCapture();
void CopyFileList(HWND owner,const std::vector<std::wstring>& paths);
void TestHistoryBulkSelection();
void TestImageFiles(const wchar_t* base);
void TestEditRoute();
void TestHistoryModel();
void TestHistoryPersistence(ID3D11Device* device, PCWSTR base, PCWSTR video);
void TestGifEdit(const wchar_t* base);
void TestGifLoops();
void TestGifOutput(PCWSTR base,bool palette);
void TestVideoEdit(const wchar_t* source);
void TestRecordedMp4(PCWSTR path);
void TestVideoTrim(PCWSTR source);
void TestVideoRange(bool estimate);
void TestMediaPlayback(PCWSTR path,bool gif);
void WriteLocalFile(const wchar_t* path, const std::uint8_t* data, size_t size);
void TestEditorTools(ID3D11Device* device);
void TestDrawingPreference(PCWSTR base,unsigned control);
void TestEditorViewport(unsigned control);
void TestEditorFrameZero();
void TestSelectorChrome(ID3D11Device* device);
void TestEditorHandles();
void TestEditableProject(ID3D11Device* device);
void TestEditorComposition(ID3D11Device* device);
void TestEditorPixels(ID3D11Device* device, bool blackout);
void TestWholeInkErase(ID3D11Device* device);
void TestEditorExport(ID3D11Device* device, bool rotate);
void TestEditorHistory(ID3D11Device* device);
void TestEditorRevisions(ID3D11Device* device);
void TestPinLock();
void TestArrowHeads(ID3D11Device* device);
void TestImportedLayer(ID3D11Device* device, PCWSTR base);
void TestEditorPrivacy(ID3D11Device* device);
void Pin(Image image);
void TogglePins();
void ClosePins();
void TestPinVisibility();
void TestPinnedImage(const Image& image);
void TestCardPin();
void TestCardSaveAs(PCWSTR base);
void TestPrintFit();
void TestCardEditing(PCWSTR base,PCWSTR recording,unsigned control);
void TestCardSave(PCWSTR base);
void TestPostCaptureWindows(PCWSTR base, PCWSTR recording, unsigned control);
void TestCombinedCaptureWindows(PCWSTR base,PCWSTR recording,bool still);
int TestCaptureClipboard(PCWSTR base,PCWSTR recording,unsigned control);
void FinishRecording(HWND owner,const std::wstring& path,PCWSTR previewSource);
void PlayShutter(HWND owner);
HWND PinScreenshot(const Image& image,bool enabled,bool show=true);
void TestScreenshotPin(PCWSTR base);
void TestHistorySort(PCWSTR base);
void QuickAccess(Image image);
void FinishScreenshot(HWND owner,Image image,unsigned then=0,HWND foreground=nullptr);
void ApplyCaptureOverride(struct NativeSettings& settings,unsigned then);
void RecordingCard(Image preview,const std::wstring& path);
void BeginPngDrag(const Image& image, std::wstring name);
enum class FileDragResult { Canceled, Copied, Failed };
void BeginShellFileDrag(std::wstring path, HWND window, UINT done, UINT_PTR id);
void TestPngDrag(const Image& image,const std::wstring& name);
inline constexpr UINT TrayActionMessage = WM_APP + 3;
void PresentColor(Image image, HWND owner);
using SaveDialogHook=UINT_PTR (CALLBACK*)(HWND,UINT,WPARAM,LPARAM);
void SaveFlatImage(HWND owner,const Image& image,bool webp=false,SaveDialogHook hook=nullptr);
void CaptureScroll(Desktop& desktop, HWND owner, RECT area);
void TestCaptureActions();
void TestFilenameTemplate(PCWSTR base);
void TestDisplayP3();
void TestConfiguredExport(PCWSTR base, unsigned control);
void TestScreenshotSave(PCWSTR base);
void TestEditorOpenFile(PCWSTR base);
void TestHistorySettings(PCWSTR base, unsigned control);
void TestCardLayout();
void TestCardPlacement(ID3D11Device* device, PCWSTR base, bool scale);
void TestCardDismiss(PCWSTR base, bool varyingDelay);
void RenderParityProof(PCWSTR directory);
void RenderVisualProof(const wchar_t* directory, bool settingsOnly=false);
void TestRedactions(ID3D11Device* device);
struct ConcealMetrics {
    unsigned words{}, unchanged{}, blurred{}, pixelated{}, lightEdges{}, strongEdges{}, eraseError{};
};
void TestConceal(ID3D11Device* device, std::array<ConcealMetrics, 2>& text, std::array<unsigned, 4>& region);
double TestEditor(ID3D11Device* device);
struct EncodeResult {
    double fps{}, cpuPercent{}, fixtureMs{}, fixtureCpuMs{}, frameSubmitMs{}, audioSubmitMs{}, finalizeMs{};
    double sampleAllocateMs{}, gpuConversionSubmitMs{}, videoWriterMs{};
    bool hardware{};
    unsigned frames{};
};
EncodeResult TestRecorder(const wchar_t* file, unsigned frames);
void TestRecordingAspects();
void TestRecordingAudioMix();
struct RecordingSession {
    HWND controls{};
    bool paused{};
};
void Record(Desktop& desktop, HWND owner, RECT area, RecordingSession& session);
void TestRecordingSession(PCWSTR base);
void TestRecordingHud(ID3D11Device* device);
void TestRecordingCollision(PCWSTR base);
int RunTray(CaptureCommand initial, const wchar_t* readyEvent, bool probe, Clock entry = {});
Action ParseAction(std::wstring command);
CaptureCommand ParseCaptureCommand(std::wstring command);
void TestCaptureUri(PCWSTR base,bool delay);
void TestShortcutBinding(PCWSTR base,UINT index,Action expected);
int SelfTest(const wchar_t* report, const wchar_t* video);
}
