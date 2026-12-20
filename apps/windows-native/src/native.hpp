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
HICON AppIcon(int width, int height);
void SetAppWindowIcons(HWND window);
Image AppIconPixels(unsigned size);
void TestAppIcon();
struct Display {
    RECT bounds{};
    HMONITOR monitor{};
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
};
void TestRotation(ID3D11Device* device, ID3D11DeviceContext* context);
ComPtr<ID3D11Texture2D> CaptureWgc(Display& display, UINT timeout);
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
void TestOcr(ID3D11Device* device,PCWSTR base=nullptr,unsigned control=0);
void TestEditorTopmost(PCWSTR base);
void TestConfiguredRecording(ID3D11Device* device,PCWSTR base,bool gif);
enum class Action { None, Region, Window, Fullscreen, All, Color, Ocr, Record, Exit, Scroll, History,
    Copy, Edit, Save, Pin, Settings, Previous };
struct Selection { RECT area{}; Action action{}; };
Selection Select(Desktop& desktop, Action mode,RECT initial={});
RECT PreviousRegion(RECT previous,RECT desktop);
void TestPreviousRegion();
void TestSelectorSettings(ID3D11Device* device,PCWSTR base,unsigned control);
double TestOverlay(Desktop& desktop);
void TestSelectorGeometry();
void TestSelectorNudge();
void TestSelectorEdges();
void TestSelectorActions();
void Edit(Image image);
HWND OpenImageFile(const wchar_t* path, bool show=true);
int RunFileEditor(const wchar_t* path);
bool EditMediaFile(const wchar_t* path, bool standalone);
Image DecodeLocalImage(const wchar_t* path);
std::wstring PickLocalFile(HWND owner, const wchar_t* filter);
std::wstring ParseEditUri(std::wstring_view uri);
void RememberLocalFile(std::wstring path);
void ShowHistory(HWND owner);
void CopyFileList(HWND owner,const std::vector<std::wstring>& paths);
void TestHistoryBulkSelection();
void TestImageFiles(const wchar_t* base);
void TestEditRoute();
void TestHistoryModel();
void TestHistoryPersistence(ID3D11Device* device, PCWSTR base, PCWSTR video);
void TestGifEdit(const wchar_t* base);
void TestGifLoops();
void TestVideoEdit(const wchar_t* source);
void TestRecordedMp4(PCWSTR path);
void TestVideoTrim(PCWSTR source);
void WriteLocalFile(const wchar_t* path, const std::uint8_t* data, size_t size);
void TestEditorTools(ID3D11Device* device);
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
HWND PinScreenshot(const Image& image,bool enabled,bool show=true);
void TestScreenshotPin(PCWSTR base);
void TestHistorySort(PCWSTR base);
void QuickAccess(Image image);
void FinishScreenshot(HWND owner,Image image);
void RecordingCard(Image preview,const std::wstring& path);
void BeginPngDrag(const Image& image, std::wstring name);
inline constexpr UINT TrayActionMessage = WM_APP + 3;
void PresentColor(Image image, HWND owner);
void SaveFlatImage(HWND owner, const Image& image, bool webp = false);
void CaptureScroll(Desktop& desktop, HWND owner, RECT area);
void TestCaptureActions();
void TestConfiguredExport(PCWSTR base, unsigned control);
void TestScreenshotSave(PCWSTR base);
void TestEditorOpenFile(PCWSTR base);
void TestHistorySettings(PCWSTR base, unsigned control);
void TestCardLayout();
void TestCardPlacement(PCWSTR base, bool scale);
void TestCardDismiss(PCWSTR base, bool varyingDelay);
void RenderVisualProof(const wchar_t* directory, bool settingsOnly=false);
void TestRedactions(ID3D11Device* device);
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
void Record(Desktop& desktop, HWND owner, RECT area);
int RunTray(Action initial, const wchar_t* readyEvent, bool probe, Clock entry = {});
Action ParseAction(std::wstring command);
void TestShortcutBinding(PCWSTR base,UINT index,Action expected);
int SelfTest(const wchar_t* report, const wchar_t* video);
}
