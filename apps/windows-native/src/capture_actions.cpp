#include "motion.hpp"
#include <mmsystem.h>
#include "resource.h"
#include "rust_core.hpp"
#include "chrome.hpp"
#include "layered_ui.hpp"
#include <d2d1effects.h>
#include "settings.hpp"
#include "media_files.hpp"
#include <windowsx.h>
#include <commdlg.h>
#include <roapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <dwmapi.h>
#include <wincodec.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <deque>
#include <future>
#include <optional>
#include <shlwapi.h>
#include <thread>
#include <utility>
#include <cmath>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.ApplicationModel.DataTransfer.h>
#include <winrt/Windows.Storage.h>

namespace ws {
struct FileShare {
    using Manager=winrt::Windows::ApplicationModel::DataTransfer::DataTransferManager;
    Manager manager{nullptr};
    winrt::event_token token{};
    std::atomic_bool requested{};
    std::wstring path;
    ~FileShare() { try { if (token.value) manager.DataRequested(token); } catch (...) {} }
};
std::array<std::wstring, 4> ColorRows(const Image& image) {
    const auto text = ColorAt(image);
    std::array<std::wstring, 4> rows;
    size_t start{};
    for (auto& row : rows) {
        const auto end = text.find(L'\n', start);
        row = text.substr(start, end - start);
        if (end == std::wstring::npos) break;
        start = end + 1;
    }
    return rows;
}
namespace {
constexpr wchar_t CardClass[] = L"WinShotX.Native.CaptureCard";
constexpr UINT EditId = 10, CopyId = 11, PinId = 12, SaveId = 13, ColorId = 20;
constexpr UINT SaveAsId=50, RotateRightId=51, RotateLeftId=52, FlipHorizontalId=53,
    FlipVerticalId=54, FitPreviewId=55, SaveAllId=56, BackdropId=57, ResizeCardId=58;
constexpr UINT PrintId=59, OpenId=60, OpenWithId=61, ShowInFolderId=62, RecycleId=63,
    ShareId=64, CloseAllId=65, HideAllId=66;
std::wstring SaveCardImage(HWND owner,const Image& image,LPOFNHOOKPROC hook=nullptr);
std::wstring SaveImageDialog(HWND owner,const Image& image,bool webp,LPOFNHOOKPROC hook,
    std::wstring_view suggested={},const NativeSettings* capture=nullptr);
void SaveFlatImageDialog(HWND owner,const Image& image,bool webp,LPOFNHOOKPROC hook);
std::wstring MaterializeCapture(const Image& image);
struct ClosedCapture {
    Image image;
    std::wstring recording, savedFile, shellFile;
};
std::optional<ClosedCapture> closedCapture;
Image lastScreenshot;
std::wstring lastScreenshotPath;
std::vector<std::wstring> ownedTemporaries;

constexpr UINT CardShellCommand=WM_APP+2;
constexpr UINT CardDragComplete=WM_APP+3;
using ShareFile=winrt::Windows::Storage::StorageFile;

void SetSharePayload(const winrt::Windows::ApplicationModel::DataTransfer::DataPackage& data,
    const ShareFile& file) {
    data.Properties().Title(file.Name());
    data.RequestedOperation(winrt::Windows::ApplicationModel::DataTransfer::DataPackageOperation::Copy);
    data.SetStorageItems({file},true);
}

RECT FitPrintedImage(const Image& image,int width,int height) {
    if (!image.width || !image.height || width<=0 || height<=0) Check(E_INVALIDARG);
    const auto scale=std::min(double(width)/image.width,double(height)/image.height);
    const auto w=std::clamp(int(std::lround(image.width*scale)),1,width);
    const auto h=std::clamp(int(std::lround(image.height*scale)),1,height);
    const auto x=(width-w)/2,y=(height-h)/2;
    return {x,y,x+w,y+h};
}

UINT_PTR CALLBACK PositionPrintDialog(HWND window,UINT message,WPARAM,LPARAM) {
    if (message!=WM_INITDIALOG) return 0;
    RECT bounds{};
    MONITORINFO monitor{sizeof(monitor)};
    if (GetWindowRect(window,&bounds) &&
        GetMonitorInfoW(MonitorFromWindow(GetWindow(window,GW_OWNER),MONITOR_DEFAULTTONEAREST),&monitor)) {
        const auto width=Width(bounds),height=Height(bounds);
        const auto work=monitor.rcWork;
        SetWindowPos(window,nullptr,work.left+std::max(0,(Width(work)-width)/2),
            work.top+std::max(0,(Height(work)-height)/2),0,0,SWP_NOSIZE|SWP_NOZORDER|SWP_NOACTIVATE);
    }
    return 0;
}

void PrintCapture(HWND owner,const Image& image) {
    PRINTDLGW dialog{sizeof(dialog)};
    dialog.hwndOwner=owner;
    dialog.Flags=PD_RETURNDC|PD_NOSELECTION|PD_NOPAGENUMS|PD_USEDEVMODECOPIESANDCOLLATE|PD_ENABLEPRINTHOOK;
    dialog.lpfnPrintHook=PositionPrintDialog;
    dialog.nFromPage=dialog.nToPage=dialog.nMinPage=dialog.nMaxPage=dialog.nCopies=1;
    const auto accepted=PrintDlgW(&dialog);
    struct Cleanup {
        PRINTDLGW& dialog;
        ~Cleanup() { if (dialog.hDC) DeleteDC(dialog.hDC); GlobalFree(dialog.hDevMode); GlobalFree(dialog.hDevNames); }
    } cleanup{dialog};
    if (!accepted) {
        if (const auto error=CommDlgExtendedError()) {
            wchar_t detail[120]{};
            swprintf_s(detail,L"Windows could not open Print (error 0x%04lX). Check that a printer is available.",error);
            MessageBoxW(owner,detail,L"WinShot X",MB_ICONERROR);
        }
        return;
    }
    if (!dialog.hDC) Check(E_FAIL);
    const auto dc=dialog.hDC;
    const auto page=FitPrintedImage(image,GetDeviceCaps(dc,HORZRES),GetDeviceCaps(dc,VERTRES));
    const DOCINFOW doc{sizeof(doc),L"WinShot capture"};
    if (StartDocW(dc,&doc)<=0) Check(E_FAIL);
    const BITMAPINFO bitmap{{sizeof(BITMAPINFOHEADER),LONG(image.width),-LONG(image.height),1,32,BI_RGB}};
    SetStretchBltMode(dc,HALFTONE);
    if (StartPage(dc)<=0 || StretchDIBits(dc,page.left,page.top,Width(page),Height(page),0,0,image.width,
        image.height,image.pixels.data(),&bitmap,DIB_RGB_COLORS,SRCCOPY)==GDI_ERROR || EndPage(dc)<=0) {
        AbortDoc(dc);
        Check(E_FAIL);
    }
    if (EndDoc(dc)<=0) Check(E_FAIL);
}

void RunCardDialog(HWND owner,const std::shared_ptr<std::atomic_bool>& active,auto action) {
    if (active->exchange(true)) return;
    try {
        // Shell and printer dialogs can require an STA and a responsive owner.
        std::thread([owner,action=std::move(action),active] {
            struct Reset {
                std::atomic_bool& active;
                ~Reset() { active=false; }
            } reset{*active};
            try {
                Check(CoInitializeEx(nullptr,COINIT_APARTMENTTHREADED|COINIT_DISABLE_OLE1DDE));
                struct Apartment { ~Apartment() { CoUninitialize(); } } apartment;
                if (IsWindow(owner)) action();
            } catch (...) {
                if (IsWindow(owner)) MessageBoxW(owner,L"WinShot X could not finish this action.",
                    L"WinShot X",MB_ICONERROR);
            }
        }).detach();
    } catch (...) {
        *active=false;
        throw;
    }
}

HWND Control(HWND parent, PCWSTR kind, PCWSTR label, DWORD style, int x, int y, int w, int h, UINT id) {
    auto control = CreateWindowExW(0, kind, label, WS_CHILD | WS_VISIBLE | style, x, y, w, h,
        parent, reinterpret_cast<HMENU>(UINT_PTR(id)), GetModuleHandleW(nullptr), nullptr);
    if (!control) Check(HRESULT_FROM_WIN32(GetLastError()));
    SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
    return control;
}

constexpr UINT OcrId = 14, CloseId = 15, NewColorId = 16, ColorSettingsId = 17, P3Id = 18, RecentId = 30;
constexpr int CardWidth = 192, CaptureHeight = 120, ColorWidth = 440, ColorHeight = 259;
constexpr UINT_PTR DismissCardTimer=1;
struct CardButton { UINT id; ui::Icon icon; RECT box; };
constexpr CardButton CaptureButtons[]{
    {PinId,ui::Icon::CardPin,{9,9,37,37}}, {CloseId,ui::Icon::CardClose,{155,9,183,37}},
    {EditId,ui::Icon::CardEdit,{9,83,37,111}}, {SaveId,ui::Icon::CardSave,{155,83,183,111}},
    {CopyId,ui::Icon::CardCopy,{57,46,135,73}}};
constexpr RECT P3Box{50,221,426,250};
constexpr RECT NewColorBox{14,11,82,34}, ColorSettingsBox{392,8,424,36};
D2D1_RECT_F FloatBox(RECT r) {
    return {float(r.left),float(r.top),float(r.right),float(r.bottom)};
}
std::vector<DWORD>& RecentColors() {
    static std::vector<DWORD> colors;
    return colors;
}
void AddColor(std::vector<DWORD>& colors, DWORD value) {
    std::erase(colors, value);
    colors.insert(colors.begin(), value);
    if (colors.size() > 8) colors.pop_back();
}
#ifdef WINSHOT_USE_RUST_CORE
struct P3Sample {
    std::array<double,4> components{0,0,0,1};
    std::array<double,4> srgb{};
    Image Preview() const {
        const auto channel=[&](size_t i) { return BYTE(std::lround(std::clamp(srgb[i],0.0,1.0)*255)); };
        return {1,1,{channel(2),channel(1),channel(0),255}};
    }
};
P3Sample ConvertP3(const std::wstring& text) {
    constexpr PCWSTR tag=L"color(display-p3";
    constexpr size_t prefix=16;
    if (text.size()<=prefix || _wcsnicmp(text.c_str(),tag,prefix) || !iswspace(text[prefix])) Check(E_INVALIDARG);
    P3Sample sample;
    const auto* cursor=text.c_str()+prefix;
    for (size_t i=0;i<3;++i) {
        if (!iswspace(*cursor)) Check(E_INVALIDARG);
        do { ++cursor; } while (iswspace(*cursor));
        const auto digit=[](wchar_t c) { return c>=L'0' && c<=L'9'; };
        double value{};
        bool seen=false;
        while (digit(*cursor)) {
            seen=true;
            value=value*10+(*cursor++-L'0');
            if (value>1) Check(E_INVALIDARG);
        }
        if (*cursor==L'.') {
            ++cursor;
            double fraction{}, scale=1;
            while (digit(*cursor)) {
                seen=true;
                if (scale<1e16) { fraction=fraction*10+(*cursor-L'0'); scale*=10; }
                ++cursor;
            }
            value+=fraction/scale;
        }
        if (!seen || value>1) Check(E_INVALIDARG);
        sample.components[i]=value;
    }
    while (iswspace(*cursor)) ++cursor;
    if (*cursor++!=L')') Check(E_INVALIDARG);
    while (iswspace(*cursor)) ++cursor;
    if (*cursor || winshot_color_convert(WINSHOT_P3_TO_SRGB,sample.components.data(),sample.srgb.data())!=WINSHOT_OK)
        Check(E_INVALIDARG);
    const bool neutral=sample.components[0]==sample.components[1] && sample.components[1]==sample.components[2];
    for (unsigned i=0;i<3;++i)
        sample.srgb[i]=neutral ? sample.components[i] : std::clamp(sample.srgb[i],0.0,1.0);
    return sample;
}
void ImportP3(HWND window,Image& preview) {
    std::wstring source;
    {
        if (!OpenClipboard(window)) Check(HRESULT_FROM_WIN32(GetLastError()));
        struct Close { ~Close() { CloseClipboard(); } } close;
        const auto data=GetClipboardData(CF_UNICODETEXT);
        if (!data) Check(E_INVALIDARG);
        const auto value=static_cast<PCWSTR>(GlobalLock(data));
        if (!value) Check(E_FAIL);
        struct Unlock { HGLOBAL data; ~Unlock() { GlobalUnlock(data); } } unlock{data};
        const auto limit=std::min<size_t>(GlobalSize(data)/sizeof(wchar_t),256);
        const auto length=wcsnlen(value,limit);
        if (length==limit) Check(E_INVALIDARG);
        source.assign(value,length);
    }
    try {
        preview=ConvertP3(source).Preview();
        const auto label=source+L"\n\nClipped sRGB: "+ColorRows(preview)[0]+L"   "+ColorRows(preview)[1];
        MessageBoxW(window,label.c_str(),L"Display-P3 conversion",MB_OK);
    } catch (HRESULT error) {
        if (error!=E_INVALIDARG) throw;
        MessageBoxW(window,L"Copy a CSS color(display-p3 r g b) value first.",L"Display-P3 conversion",MB_OK);
    }
}
#endif
int CardHit(POINT p, bool color, size_t recent) {
    if (!color) {
        for (const auto& button : CaptureButtons) if (PtInRect(&button.box, p)) return button.id;
    } else {
        if (PtInRect(&NewColorBox,p)) return NewColorId;
        if (PtInRect(&ColorSettingsBox,p)) return ColorSettingsId;
#ifdef WINSHOT_USE_RUST_CORE
        if (PtInRect(&P3Box,p)) return P3Id;
#endif
        for (int i = 0; i < 4; ++i) {
            const RECT r{50,54+i*41,426,91+i*41};
            if (PtInRect(&r,p)) return ColorId+i;
        }
        for (int i = 0; i < int(recent); ++i) {
            const RECT r{94+i*29,8,121+i*29,36};
            if (PtInRect(&r,p)) return RecentId+i;
        }
    }
    return 0;
}
Image PaintCardPixels(Graphics& g, ID3D11Device* device, const Image& image, bool color,
    const std::vector<DWORD>& recent, int active, bool hover,bool recording=false, SIZE size={},
    bool fitPreview=false,unsigned count=0) {
    const auto copy = ui::Format(g,13);
    const auto mono = ui::Format(g,13,false,false,L"Consolas");
    const int w=color ? ColorWidth : CardWidth, h=color ? ColorHeight : CaptureHeight;
    if (!size.cx) size={w,h};
    return RenderPixels(g,device,size.cx,size.cy,[&] {
        g.draw->SetTransform(D2D1::Matrix3x2F::Scale(float(size.cx)/w,float(size.cy)/h));
        g.draw->Clear(ui::Canvas);
        if (color) {
            const auto& p = image.pixels;
            const auto rgb = DWORD(p[2])<<16 | DWORD(p[1])<<8 | p[0];
            g.Fill({0,46,440,47},ui::Hairline);
            g.Round(FloatBox(NewColorBox),6,active==NewColorId ? ui::Accent : ui::Primary);
            ui::Text(g,L"New",{24,11,59,34},copy.Get());
            ui::Glyph(g,ui::Icon::Eyedropper,{57,11,79,34},17);
            if (active==ColorSettingsId) g.Round(FloatBox(ColorSettingsBox),6,ui::Hairline);
            ui::Glyph(g,ui::Icon::Gear,FloatBox(ColorSettingsBox),18);
            g.Round({14,54,40,214},7,D2D1::ColorF(rgb));
#ifdef WINSHOT_USE_RUST_CORE
            g.Round(FloatBox(P3Box),6,active==P3Id ? ui::Selected : ui::Field);
            ui::Text(g,L"Convert Display-P3 from clipboard",{62,221,415,250},copy.Get());
#endif
            const auto rows = ColorRows(image);
            constexpr PCWSTR names[]{L"HEX",L"RGB",L"HSL",L"CMYK"};
            for (int i=0; i<4; ++i) {
                const float y = 54+41*float(i);
                g.Round({50,y,426,y+37},7,active==int(ColorId)+i ? ui::Selected : ui::Field);
                ui::Text(g,names[i],{62,y,110,y+37},copy.Get(),ui::Muted);
                ui::Text(g,rows[i],{112,y,390,y+37},mono.Get());
                ui::Glyph(g,ui::Icon::Copy,{389,y,419,y+37});
            }
            for (size_t i=0; i<recent.size(); ++i) {
                const float x=107+29*float(i);
                const auto value = D2D1::ColorF(recent[i]);
                if (recent[i]==rgb || active==int(RecentId+i))
                    ui::Outline(g,{x-11,11,x+11,33},11,value);
                g.Round({x-8,14,x+8,30},8,value);
                if (recent[i]==rgb) ui::Glyph(g,ui::Icon::Check,{x-8,14,x+8,30},12,ui::Canvas);
            }
            return;
        }
        auto thumb = ImageBitmap(g,image);
        const float horizontal=float(CardWidth)/image.width,vertical=float(CaptureHeight)/image.height;
        const float scale=fitPreview ? std::min(horizontal,vertical) : std::max(horizontal,vertical);
        const float thumbWidth=image.width*scale, thumbHeight=image.height*scale;
        const D2D1_RECT_F dest{(CardWidth-thumbWidth)/2,(CaptureHeight-thumbHeight)/2,
            (CardWidth+thumbWidth)/2,(CaptureHeight+thumbHeight)/2};
        if (hover) {
            ComPtr<ID2D1Effect> fit, blur;
            Check(g.draw->CreateEffect(CLSID_D2D12DAffineTransform,&fit));
            fit->SetInput(0,thumb.Get());
            Check(fit->SetValue(D2D1_2DAFFINETRANSFORM_PROP_TRANSFORM_MATRIX,
                D2D1::Matrix3x2F::Scale(scale,scale)*D2D1::Matrix3x2F::Translation(dest.left,dest.top)));
            Check(g.draw->CreateEffect(CLSID_D2D1GaussianBlur,&blur));
            blur->SetInputEffect(0,fit.Get());
            Check(blur->SetValue(D2D1_GAUSSIANBLUR_PROP_STANDARD_DEVIATION,7.0f));
            Check(blur->SetValue(D2D1_GAUSSIANBLUR_PROP_BORDER_MODE,D2D1_BORDER_MODE_HARD));
            g.draw->DrawImage(blur.Get());
            g.Fill({0,0,CardWidth,CaptureHeight},D2D1::ColorF(0x0F1219,64.f/255));
            for (const auto& button : CaptureButtons) {
                if (recording && button.id==PinId) continue;
                const auto box = FloatBox(button.box);
                g.Round({box.left,box.top+1,box.right,box.bottom+2},14,D2D1::ColorF(0,61.f/255));
                g.Round(box,14,active==int(button.id) ? D2D1::ColorF(0x282B32,175.f/255)
                    : D2D1::ColorF(0x181A20,150.f/255));
                ui::Outline(g,box,14,D2D1::ColorF(0xFFFFFF,36.f/255));
                if (button.id==CopyId) {
                    ui::Glyph(g,button.icon,{69,46,89,73},13,D2D1::ColorF(0xF7F9FC));
                    ui::Text(g,L"Copy",{91,46,132,73},copy.Get());
                } else ui::Glyph(g,button.icon,box,16,D2D1::ColorF(0xF7F9FC));
            }
        } else g.draw->DrawBitmap(thumb.Get(),dest);
        if (count>1 && !hover) {
            const D2D1_RECT_F badge{9,9,39,29};
            g.Round(badge,9,ui::Canvas);
            ui::Text(g,std::to_wstring(count),{14,9,39,29},copy.Get(),ui::Ink);
        }
    });
}

ui::RoundedPanel CardPanel(SIZE size, bool color) {
    const float scale=std::min(float(size.cx)/(color ? ColorWidth : CardWidth),
        float(size.cy)/(color ? ColorHeight : CaptureHeight));
    return {{0,0,size.cx,size.cy},11*scale};
}
std::vector<HWND>& OpenCaptures();
void SaveCaptureStack(const std::wstring& folder);
void ArrangeCaptures(HMONITOR monitor);
Image TransformCard(const Image& source,unsigned command) {
    const bool rotate=command==RotateRightId || command==RotateLeftId;
    Image result{rotate ? source.height : source.width,rotate ? source.width : source.height,
        std::vector<BYTE>(source.pixels.size())};
    for (UINT y=0;y<result.height;++y) for (UINT x=0;x<result.width;++x) {
        UINT sx=x,sy=y;
        switch (command) {
            case RotateRightId: sx=y; sy=source.height-1-x; break;
            case RotateLeftId: sx=source.width-1-y; sy=x; break;
            case FlipHorizontalId: sx=source.width-1-x; break;
            case FlipVerticalId: sy=source.height-1-y; break;
        }
        memcpy(result.pixels.data()+4*(size_t(y)*result.width+x),
            source.pixels.data()+4*(size_t(sy)*source.width+sx),4);
    }
    return result;
}
struct Card {
    Image image;
    ui::LayeredWindow layer;
    ui::RoundedFrame frame;
    std::wstring recording;
    std::wstring savedFile, shellFile;
    std::shared_ptr<int> pendingSave;
    std::shared_ptr<FileShare> share;
    ComPtr<ID3D11Device> device;
    Graphics graphics;
    bool color{}, hover{}, interacting{}, hidden{};
    unsigned dismissAction{}, stackCount{};
    bool fitPreview{};
    HWND owner{};
    HWND imageEditor{};
    std::shared_ptr<int> editLifetime;
    std::shared_ptr<std::atomic_bool> systemDialog;
    HMONITOR monitor{};
    bool dragReady{}, firstBodyClick{}, doublePress{}, pressArmed{};
    UINT_PTR pendingDrag{};
    POINT dragStart{};
    int active{}, pressed{};
    int scale{100};
    int margin{};
    SIZE size{};
    ui::RoundedFrame restingFrame, hoveringFrame;
    motion::Tween hoverAmount, opacity{1}, travel{1};
    motion::FrameTimer timer;
    POINT origin{}, destination{};
    RECT stackBounds{};
    bool leaving{};

    void Sync(HWND window) { timer.Sync(window,hoverAmount.active || opacity.active || travel.active); }
    void Move(HWND window,POINT at) {
        SetWindowPos(window,nullptr,at.x,at.y,0,0,SWP_NOSIZE|SWP_NOZORDER|SWP_NOACTIVATE|SWP_NOOWNERZORDER);
    }
    BYTE Alpha() const { return BYTE(motion::Round(255*opacity.value)); }
    void PaintMotion(HWND window,bool composite) {
        if (!size.cx) return;
        if (composite) {
            if (hoverAmount.value<=0) frame=restingFrame;
            else if (hoverAmount.value>=1) frame=hoveringFrame;
            else {
                frame=restingFrame;
                const auto factor=unsigned(motion::Round(256*hoverAmount.value));
                for (size_t i=0;i<frame.face.pixels.size();++i)
                    frame.face.pixels[i]=BYTE((restingFrame.face.pixels[i]*(256-factor)+
                        hoveringFrame.face.pixels[i]*factor+128)/256);
            }
        }
        layer.Present(window,frame,nullptr,Alpha());
    }
    void Tick(HWND window) {
        const double now=motion::Time();
        const bool moved=travel.active, faded=opacity.active, blended=hoverAmount.active;
        travel.Tick(now);
        opacity.Tick(now);
        hoverAmount.Tick(now);
        Sync(window);
        if (moved) Move(window,motion::Interpolate(origin,destination,travel.value));
        if (leaving) opacity.value=motion::CardExitOpacity(travel.value);
        if (leaving && !travel.active) { DestroyWindow(window); return; }
        if (hidden && !opacity.active) { ShowWindow(window,SW_HIDE); return; }
        if (blended || faded || (leaving && moved)) PaintMotion(window,blended);
    }
    void SetAside(HWND window,bool hide) {
        if (leaving || hidden==hide) return;
        hidden=hide;
        if (hide) {
            KillTimer(window,DismissCardTimer);
            travel.Snap(1);
            ResetHover();
            if (size.cx) Refresh(window);
        }
        else if (Settings().quickDismiss && Settings().quickDismissSeconds)
            SetTimer(window,DismissCardTimer,Settings().quickDismissSeconds*1000,nullptr);
        opacity.Start(hide ? .02 : 1,motion::Quick,hide ? motion::EaseInCubic : motion::EaseOutCubic,
            motion::Time(),motion::Enabled() && size.cx!=0);
        if (hide && !opacity.active) ShowWindow(window,SW_HIDE);
        Sync(window);
    }
    void StartTravel(HWND window,POINT from,POINT to,int duration,motion::Ease curve,bool first=false) {
        origin=from;
        destination=to;
        travel.Snap(0);
        travel.Start(1,duration,curve,motion::Time(),true,first);
        Sync(window);
    }
    void Dismiss(HWND window) {
        if (leaving) return;
        MONITORINFO info{sizeof(info)};
        if (color || !size.cx || !IsWindowVisible(window) || !GetMonitorInfoW(monitor,&info)) {
            DestroyWindow(window);
            return;
        }
        leaving=true;
        KillTimer(window,DismissCardTimer);
        SetWindowLongPtrW(window,GWL_EXSTYLE,GetWindowLongPtrW(window,GWL_EXSTYLE)|WS_EX_TRANSPARENT);
        hoverAmount.Snap(hoverAmount.value);
        opacity.Snap(1);
        RECT box{};
        GetWindowRect(window,&box);
        OffsetRect(&box,margin,margin);
        box.right=box.left+size.cx;
        box.bottom=box.top+size.cy;
        auto to=motion::CardExitTarget(info.rcWork,box,(Settings().quickCorner&1)!=0);
        to.x-=margin;
        to.y-=margin;
        StartTravel(window,{box.left-margin,box.top-margin},to,motion::CardExit,motion::EaseInOutSine,true);
        ArrangeCaptures(monitor);
    }

    const std::wstring& ShellFile() {
        if (!recording.empty()) return recording;
        if (!savedFile.empty()) return savedFile;
        if (shellFile.empty()) shellFile=MaterializeCapture(image);
        return shellFile;
    }
    void Refresh(HWND window, const POINT* position=nullptr) {
        if (!size.cx) return;
        const auto panel=CardPanel(size,color);
        const auto render=[&](bool hovered) {
            return ui::RoundFrame(PaintCardPixels(graphics,device.Get(),image,color,RecentColors(),active,
                hovered,!recording.empty(),size,fitPreview,stackCount),std::span(&panel,1),margin);
        };
        restingFrame=render(false);
        if (!color && (hover || hoverAmount.value>0)) hoveringFrame=render(true);
        if (color) frame=restingFrame;
        if (position) {
            frame=hoverAmount.value>=1 ? hoveringFrame : restingFrame;
            layer.Present(window,frame,position,Alpha());
        } else PaintMotion(window,!color);
    }
    void ResetHover() {
        hover=false;
        active=0;
        hoverAmount.Snap(0);
    }
    void SetHover(HWND window,bool inside,int button) {
        const bool changed=inside!=hover || button!=active;
        hover=inside;
        active=button;
        if (!changed) return;
        if (!color) hoverAmount.Start(inside ? 1 : 0,motion::Quick,motion::EaseOutCubic,motion::Time(),motion::Enabled());
        Refresh(window);
        Sync(window);
    }
    void AutoDismiss(HWND window);
    void Invoke(HWND window, int id,LPOFNHOOKPROC saveHook=nullptr) {
        struct Interaction {
            HWND window;
            Card* card;
            bool previous;
            ~Interaction() {
                if (reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA))==card)
                    card->interacting=previous;
            }
        } interaction{window,this,std::exchange(interacting,true)};
        if (id == NewColorId) { const auto target=owner; DestroyWindow(window); PostMessageW(target,TrayActionMessage,WPARAM(Action::Color),0); }
        else if (id == ColorSettingsId) { const auto target=owner; DestroyWindow(window); PostMessageW(target,TrayActionMessage,WPARAM(Action::Settings),0); }
#ifdef WINSHOT_USE_RUST_CORE
        else if (id==P3Id) { ImportP3(window,image); Refresh(window); }
#endif
        else if (id == CloseId) {
            if (leaving) return;
            if (!color) closedCapture=ClosedCapture{image,recording,savedFile,shellFile};
            Dismiss(window);
        }
        else if (id==CloseAllId) {
            const auto windows=OpenCaptures();
            for (auto capture : windows) if (capture!=window) DestroyWindow(capture);
            Invoke(window,CloseId);
        }
        else if (id==HideAllId) {
            for (auto capture : OpenCaptures()) {
                const auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(capture,GWLP_USERDATA));
                state->SetAside(capture,true);
            }
        }
        else if (id==OpenId || id==OpenWithId || id==ShowInFolderId) {
            const auto path=ShellFile();
            if (GetFileAttributesW(path.c_str())==INVALID_FILE_ATTRIBUTES) {
                MessageBoxW(window,L"The capture file could not be found or opened.",L"WinShot X",MB_ICONWARNING);
                return;
            }
            if (id==ShowInFolderId) {
                RevealLocalFile(path.c_str());
                return;
            }
            if (id==OpenWithId) {
                if (!systemDialog) systemDialog=std::make_shared<std::atomic_bool>(false);
                RunCardDialog(window,systemDialog,[window,path] {
                    OpenWithRegisteredApp(window,path.c_str());
                });
                return;
            } else if (INT_PTR(ShellExecuteW(window,L"open",path.c_str(),nullptr,nullptr,SW_SHOWNORMAL))<=32) {
                Check(E_FAIL);
            }
            if (IsWindow(window)) DestroyWindow(window);
        }
        else if (id==RecycleId) {
            auto path=recording.empty() ? savedFile : recording;
            if (!path.empty() && GetFileAttributesW(path.c_str())!=INVALID_FILE_ATTRIBUTES) {
                path.push_back(L'\0');
                SHFILEOPSTRUCTW operation{window,FO_DELETE,path.c_str(),nullptr,FOF_ALLOWUNDO|FOF_WANTNUKEWARNING};
                if (SHFileOperationW(&operation)) Check(E_FAIL);
                if (operation.fAnyOperationsAborted) return;
            }
            DestroyWindow(window);
        }
        else if (id==ShareId) ShareLocalFile(window,ShellFile(),share);
        else if (id==PrintId) {
            if (!systemDialog) systemDialog=std::make_shared<std::atomic_bool>(false);
            RunCardDialog(window,systemDialog,[window,pixels=image] { PrintCapture(window,pixels); });
        }
        else if (id==FitPreviewId) {
            fitPreview=!fitPreview;
            ResetHover();
            Sync(window);
            Refresh(window);
        }
        else if (id==SaveAllId) {
            const auto folder=PickFolder(window,L"Choose a folder for the Quick Access stack",Settings().folder.c_str());
            if (!folder.empty()) SaveCaptureStack(folder);
        }
        else if (recording.empty() && id>=RotateRightId && id<=FlipVerticalId) {
            image=TransformCard(image,id);
            pendingSave.reset(); savedFile.clear(); shellFile.clear();
            Refresh(window);
        }
        else if (!recording.empty()) {
            if (id==EditId) {
                if (imageEditor && IsWindow(imageEditor)) { SetForegroundWindow(imageEditor); return; }
                editLifetime=std::make_shared<int>(0);
                EditMediaFile(recording.c_str(),false,[this,window,alive=std::weak_ptr<int>(editLifetime)]
                    (const std::wstring& path,Image applied) {
                        if (!alive.lock()) return;
                        recording=path;
                        image=std::move(applied);
                        ResetHover();
                        Sync(window);
                        Refresh(window);
                    },&imageEditor);
            } else if (id==CopyId) {
                CopyFileList(window,{recording});
                DestroyWindow(window);
            } else if (id==SaveId || id==SaveAsId) {
                const auto folder=PickFolder(window,L"Copy the recording to a folder");
                if (folder.empty()) return;
                const auto target=folder+L"\\"+recording.substr(recording.find_last_of(L"\\/")+1);
                if (!CopyFileW(recording.c_str(),target.c_str(),TRUE)) Check(HRESULT_FROM_WIN32(GetLastError()));
            }
        }
        else if (id==EditId || id==BackdropId || id==ResizeCardId) {
            if (imageEditor && IsWindow(imageEditor)) { SetForegroundWindow(imageEditor); return; }
            editLifetime=std::make_shared<int>(0);
            const auto mode=id==BackdropId ? QuickEdit::Backdrop : id==ResizeCardId ? QuickEdit::Resize : QuickEdit::Annotate;
            imageEditor=EditCardImage(image,mode,[this,window,alive=std::weak_ptr<int>(editLifetime)](Image applied) {
                if (!alive.lock()) return;
                image=std::move(applied);
                pendingSave.reset(); savedFile.clear(); shellFile.clear();
                ResetHover();
                Sync(window);
                imageEditor=nullptr;
                Refresh(window);
            });
        }
        else if (id == CopyId) { CopyImage(window, image); DestroyWindow(window); }
        else if (id == PinId) {
            // Finish creating the pin before closing the card, then publish the pin.
            const auto pin=PinScreenshot(image,true,false);
            DestroyWindow(window);
            ShowWindow(pin,SW_SHOWNOACTIVATE);
        }
        else if (id == SaveId || id==SaveAsId) {
            auto path=id==SaveId ? SaveCardImage(window,image) : SaveImageDialog(window,image,false,saveHook);
            if (!path.empty()) {
                if (id==SaveAsId) RememberLocalFile(path);
                pendingSave.reset();
                savedFile=std::move(path);
            }
        }
        else if (id == OcrId) {
            if (!CopyOcrCapture(window,image)) MessageBoxW(window,L"No text found in this capture.",L"WinShot X",MB_OK);
        } else if (id >= ColorId && id < ColorId+4) CopyText(window, ColorRows(image)[id-ColorId]);
        else if (id >= RecentId && size_t(id-RecentId) < RecentColors().size()) {
            const DWORD rgb = RecentColors()[id-RecentId];
            CopyText(window, ColorRows({1,1,{BYTE(rgb),BYTE(rgb>>8),BYTE(rgb>>16),255}})[0]);
        }
    }
};
std::vector<HWND>& OpenCaptures() {
    static std::vector<HWND> windows;
    return windows;
}
RECT CaptureCardBounds(RECT work, UINT dpi, unsigned corner, int scale, int edge) {
    const int margin=std::min({MulDiv(16,dpi,96),std::max(0,(Width(work)-1)/2),std::max(0,(Height(work)-1)/2)});
    const int width=std::max(1,Width(work)-2*margin);
    const int height=std::max(1,Height(work)-2*margin);
    int w=MulDiv(CardWidth,dpi*scale,9600), h=MulDiv(CaptureHeight,dpi*scale,9600);
    if (w>width) { h=std::max(1,MulDiv(h,width,w)); w=width; }
    if (h>height) { w=std::max(1,MulDiv(w,height,h)); h=height; }
    const int x=corner&1 ? work.right-w-margin : work.left+margin;
    const int y=corner&2 ? edge-h : edge;
    return {x,y,x+w,y+h};
}
void PlaceCaptureCard(HWND window, Card& card, const RECT& bounds, UINT dpi) {
    const int margin=ui::ShadowMargin(dpi);
    const POINT origin{bounds.left-margin,bounds.top-margin};
    const SIZE size{Width(bounds),Height(bounds)};
    if (card.size.cx!=size.cx || card.size.cy!=size.cy || card.margin!=margin) {
        card.size=size;
        card.margin=margin;
        card.Refresh(window,&origin);
    } else {
        SetWindowPos(window,HWND_TOPMOST,origin.x,origin.y,0,0,SWP_NOSIZE|SWP_NOACTIVATE);
    }
}
RECT ColorCardBounds(RECT work, UINT dpi) {
    const int right=work.right-MulDiv(16,dpi,96), bottom=work.bottom-MulDiv(16,dpi,96);
    return {right-MulDiv(ColorWidth,dpi,96),bottom-MulDiv(ColorHeight,dpi,96),right,bottom};
}
void ArmCardDismiss(HWND window, const NativeSettings& options) {
    if (options.quickDismiss && options.quickDismissSeconds && !SetTimer(window,DismissCardTimer,options.quickDismissSeconds*1000,nullptr))
        Check(HRESULT_FROM_WIN32(GetLastError()));
}
void ArrangeCaptures(HMONITOR monitor) {
    MONITORINFO info{sizeof(info)};
    if (!GetMonitorInfoW(monitor,&info)) return;
    const auto& windows=OpenCaptures();
    const auto corner=Settings().quickCorner;
    const bool bottom=(corner&2)!=0;
    const auto belongs=[&](HWND window) {
        const auto card=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        return card && !card->hidden && !card->leaving && card->monitor==monitor;
    };
    const auto count=unsigned(std::count_if(windows.begin(),windows.end(),belongs));
    int index=0, edge=bottom ? info.rcWork.bottom : info.rcWork.top;
    for (auto it=windows.rbegin(); it!=windows.rend(); ++it) {
        const auto window=*it;
        const auto card=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        if (!card || card->hidden || card->leaving || card->monitor!=monitor) continue;
        const auto dpi=GetDpiForWindow(window);
        const int margin=MulDiv(16,dpi,96);
        if (index==0) edge+=bottom ? -margin : margin;
        const auto bounds=CaptureCardBounds(info.rcWork,dpi,corner,card->scale,edge);
        if (index>=5 || bounds.top<info.rcWork.top+margin || bounds.bottom>info.rcWork.bottom-margin) ShowWindow(window,SW_HIDE);
        else {
            const auto previous=card->stackCount;
            card->stackCount=index==0 ? count : 0;
            const bool sameSize=card->size.cx==Width(bounds) && card->size.cy==Height(bounds) &&
                card->margin==ui::ShadowMargin(dpi);
            const bool entering=!card->size.cx;
            const bool changed=!EqualRect(&card->stackBounds,&bounds);
            card->stackBounds=bounds;
            const int pad=ui::ShadowMargin(dpi);
            const POINT target{bounds.left-pad,bounds.top-pad};
            if (entering || !sameSize) PlaceCaptureCard(window,*card,bounds,dpi);
            if (changed && motion::Enabled()) {
                RECT current{};
                GetWindowRect(window,&current);
                auto from=POINT{current.left,current.top};
                if (entering) {
                    from=motion::CardEnterOrigin(info.rcWork,bounds,MulDiv(motion::StackGutter,dpi,96));
                    from.x-=pad;
                    from.y-=pad;
                    card->Move(window,from);
                }
                if (from.x!=target.x || from.y!=target.y)
                    card->StartTravel(window,from,target,entering ? motion::CardEnter : motion::Restack,
                        entering ? motion::EaseOutBack : motion::EaseOutCubic);
            } else if (changed) {
                card->travel.Snap(1);
                card->Move(window,target);
                card->Sync(window);
            }
            if (sameSize && previous!=card->stackCount) card->Refresh(window);
            ShowWindow(window,SW_SHOWNOACTIVATE);
        }
        const auto step=Height(bounds)+MulDiv(12,dpi,96);
        edge+=bottom ? -step : step;
        ++index;
    }
}
POINT CardClient(const Card& card,LPARAM value) {
    const int width=card.color ? ColorWidth : CardWidth, height=card.color ? ColorHeight : CaptureHeight;
    // Mouse coordinates name a physical pixel. Map its center into the logical button grid.
    return {((GET_X_LPARAM(value)-card.margin)*2+1)*width/(2*card.size.cx),
        ((GET_Y_LPARAM(value)-card.margin)*2+1)*height/(2*card.size.cy)};
}
struct CardMenuRow {
    UINT id;
    PCWSTR text{};
    PCWSTR shortcut{};
    ui::Icon icon{ui::Icon::Count};
};
constexpr CardMenuRow ImageMenu[]{
    {EditId,L"Open Annotate tool",L"Ctrl+E",ui::Icon::CardEdit},
    {PinId,L"Pin to the screen",L"P",ui::Icon::CardPin},
    {OcrId,L"Extract text",L"O",ui::Icon::ExtractText},
    {BackdropId,L"Add background",L"B",ui::Icon::Background}, {},
    {RotateLeftId,L"Rotate left",nullptr,ui::Icon::Rotate},
    {RotateRightId,L"Rotate right",nullptr,ui::Icon::Rotate},
    {FlipHorizontalId,L"Flip horizontal",nullptr,ui::Icon::FitWidth},
    {FlipVerticalId,L"Flip vertical",nullptr,ui::Icon::FitHeight},
    {ResizeCardId,L"Resize\u2026",nullptr,ui::Icon::FitScreen}, {},
    {PrintId,L"Print\u2026"}, {SaveId,L"Save",L"Ctrl+S"}, {SaveAsId,L"Save as\u2026"}
};
constexpr CardMenuRow MediaMenu[]{ {OpenId,L"Open"}, {EditId,L"Edit video",L"Ctrl+E"}, {},
    {SaveAsId,L"Save a copy\u2026",L"Ctrl+S"} };
constexpr CardMenuRow CommonMenu[]{ {}, {OpenWithId,L"Open with\u2026"},
    {ShowInFolderId,L"Show in folder"}, {RecycleId,L"Move to Recycle Bin"}, {}, {ShareId,L"Share\u2026"}, {},
    {SaveAllId,L"Save all\u2026"}, {CloseAllId,L"Close all"}, {HideAllId,L"Temporarily hide"},
    {CloseId,L"Close",L"Ctrl+W"} };

constexpr unsigned MenuBackground=0x262628, MenuHighlight=0x343438;
constexpr int CardMenuWidth=184;
struct StyledMenuRow {
    const CardMenuRow* row{};
    Image idle, active;
};

BOOL DrawCardMenu(HWND window,const DRAWITEMSTRUCT& item) {
    if (item.CtlType!=ODT_MENU || !item.itemData) return FALSE;
    const auto& entry=*reinterpret_cast<const StyledMenuRow*>(item.itemData);
    const auto& row=*entry.row;
    const auto dpi=GetDpiForWindow(window);
    const auto scale=[&](int value){return MulDiv(value,dpi,96);};
    const bool selected=(item.itemState&ODS_SELECTED)!=0;
    auto box=item.rcItem;
    const auto dc=item.hDC;
    const auto rgb=selected ? MenuHighlight : MenuBackground;
    const auto brush=CreateSolidBrush(RGB(rgb>>16,rgb>>8,rgb));
    FillRect(dc,&box,brush);
    DeleteObject(brush);
    if (!row.id) {
        // #1FFFFFFF composited over the opaque menu background.
        const auto y=box.top+Height(box)/2;
        RECT line{box.left,y,box.right,y+1};
        const auto hairline=CreateSolidBrush(RGB(64,64,66));
        FillRect(dc,&line,hairline);
        DeleteObject(hairline);
        return TRUE;
    }
    const auto& icon=selected ? entry.active : entry.idle;
    if (icon.width) {
        const BITMAPINFO bitmap{{sizeof(BITMAPINFOHEADER),LONG(icon.width),-LONG(icon.height),1,32,BI_RGB}};
        SetDIBitsToDevice(dc,box.left+scale(11),box.top+(Height(box)-int(icon.height))/2,icon.width,
            icon.height,0,0,0,icon.height,icon.pixels.data(),&bitmap,DIB_RGB_COLORS);
    }
    box.left+=scale(icon.width ? 31 : 10);
    box.right-=scale(10);
    const auto font=CreateFontW(-scale(11),0,0,0,FW_NORMAL,FALSE,FALSE,FALSE,
        DEFAULT_CHARSET,0,0,CLEARTYPE_QUALITY,0,L"Segoe UI");
    const auto oldFont=SelectObject(dc,font);
    SetBkMode(dc,TRANSPARENT);
    SetTextColor(dc,RGB(244,244,245));
    DrawTextW(dc,row.text,-1,&box,DT_SINGLELINE|DT_VCENTER|DT_NOPREFIX);
    if (row.shortcut) {
        SetTextColor(dc,RGB(200,200,205));
        DrawTextW(dc,row.shortcut,-1,&box,DT_SINGLELINE|DT_VCENTER|DT_NOPREFIX|DT_RIGHT);
    }
    SelectObject(dc,oldFont);
    DeleteObject(font);
    return TRUE;
}
void ShowCardMenu(HWND window,Card& card) {
    struct Menu {
        HMENU value=CreatePopupMenu();
        HBRUSH background=CreateSolidBrush(RGB(38,38,40));
        std::vector<StyledMenuRow> rows;
        ~Menu() { DestroyMenu(value); DeleteObject(background); }
    } menu;
    if (!menu.value) Check(E_FAIL);
    MENUINFO info{sizeof(info),MIM_BACKGROUND};
    info.hbrBack=menu.background;
    SetMenuInfo(menu.value,&info);
    menu.rows.reserve(std::size(ImageMenu)+std::size(CommonMenu));
    const auto dpi=GetDpiForWindow(window);
    const int iconSize=MulDiv(16,dpi,96);
    const auto add=[&](const CardMenuRow& row) {
        auto label=std::wstring(row.text ? row.text : L"");
        if (row.shortcut) { label+=L"\t"; label+=row.shortcut; }
        StyledMenuRow entry{&row};
        if (row.icon!=ui::Icon::Count) {
            const auto render=[&](unsigned background) {
                return RenderPixels(card.graphics,card.device.Get(),iconSize,iconSize,[&] {
                    auto& g=card.graphics;
                    g.draw->Clear(D2D1::ColorF(background));
                    if (row.id==RotateLeftId) g.draw->SetTransform(D2D1::Matrix3x2F(-1,0,0,1,float(iconSize),0));
                    ui::Glyph(g,row.icon,{0,0,float(iconSize),float(iconSize)},float(iconSize),D2D1::ColorF(0xF4F4F5));
                });
            };
            entry.idle=render(MenuBackground);
            entry.active=render(MenuHighlight);
        }
        menu.rows.push_back(std::move(entry));
        MENUITEMINFOW item{sizeof(item),MIIM_ID|MIIM_FTYPE|MIIM_STRING|MIIM_DATA};
        item.wID=row.id;
        item.fType=MFT_OWNERDRAW|(row.id ? 0 : MFT_SEPARATOR);
        item.dwTypeData=label.data();
        item.dwItemData=ULONG_PTR(&menu.rows.back());
        if (!InsertMenuItemW(menu.value,GetMenuItemCount(menu.value),TRUE,&item)) Check(E_FAIL);
    };
    const auto rows=card.recording.empty() ? std::span<const CardMenuRow>(ImageMenu) : std::span<const CardMenuRow>(MediaMenu);
    for (const auto& row : rows) add(row);
    for (const auto& row : CommonMenu) add(row);
    RECT bounds{};
    GetWindowRect(window,&bounds);
    InflateRect(&bounds,-card.margin,-card.margin);
    MONITORINFO monitor{sizeof(monitor)};
    GetMonitorInfoW(MonitorFromWindow(window,MONITOR_DEFAULTTONEAREST),&monitor);
    constexpr int gap=8;
    const bool left=bounds.left-monitor.rcWork.left >= MulDiv(CardMenuWidth+40,dpi,96)+gap;
    TPMPARAMS exclusion{sizeof(exclusion),bounds};
    SetForegroundWindow(window);
    SetFocus(window);
    card.interacting=true;
    const auto id=TrackPopupMenuEx(menu.value,TPM_RETURNCMD|TPM_RIGHTBUTTON|TPM_BOTTOMALIGN|TPM_WORKAREA|TPM_NOANIMATION|
        (left ? TPM_RIGHTALIGN : TPM_LEFTALIGN),left ? bounds.left-gap : bounds.right+gap,
        bounds.bottom,window,&exclusion);
    if (IsWindow(window)) {
        card.interacting=false;
        if (id==OpenWithId || id==ShareId) PostMessageW(window,CardShellCommand,id,0);
        else card.Invoke(window,id);
    }
}
LRESULT CALLBACK CardProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto card = reinterpret_cast<Card*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!card) return DefWindowProcW(window, message, wp, lp);
    try {
        if ((card->leaving || card->hidden) && ((message>=WM_MOUSEFIRST && message<=WM_MOUSELAST) ||
            message==WM_CONTEXTMENU || message==WM_KEYDOWN || message==WM_MOUSELEAVE)) return 0;
        switch (message) {
        case CardDragComplete:
            if (card->pendingDrag==wp) {
                card->pendingDrag=0;
                const auto result=FileDragResult(lp);
                if (result==FileDragResult::Copied && Settings().quickCloseAfterDrag) card->Invoke(window,CloseId);
                if (result==FileDragResult::Failed) MessageBoxW(window,L"Windows could not start dragging this capture.",
                    L"WinShot X",MB_ICONWARNING);
            }
            return 0;
        case CardShellCommand:
            SetForegroundWindow(window);
            card->Invoke(window,int(wp));
            return 0;
        case WM_MEASUREITEM: {
            auto& item=*reinterpret_cast<MEASUREITEMSTRUCT*>(lp);
            if (item.CtlType!=ODT_MENU || !item.itemData) break;
            const auto dpi=GetDpiForWindow(window);
            const auto& entry=*reinterpret_cast<const StyledMenuRow*>(item.itemData);
            item.itemWidth=MulDiv(CardMenuWidth,dpi,96);
            item.itemHeight=MulDiv(entry.row->id ? 19 : 5,dpi,96);
            return TRUE;
        }
        case WM_DRAWITEM:
            if (DrawCardMenu(window,*reinterpret_cast<const DRAWITEMSTRUCT*>(lp))) return TRUE;
            break;
        case WM_NCHITTEST: {
            POINT p{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
            ScreenToClient(window,&p);
            p.x-=card->margin;
            p.y-=card->margin;
            const auto panel=CardPanel(card->size,card->color);
            return ui::PanelHit(p,std::span(&panel,1)) ? HTCLIENT : HTTRANSPARENT;
        }
        case WM_WINDOWPOSCHANGED:
            card->layer.Follow(window);
            break;
        case WM_MOUSEACTIVATE: {
            if (card->color) return MA_ACTIVATE;
            if (HIWORD(lp)==WM_RBUTTONDOWN) return MA_ACTIVATE;
            if (HIWORD(lp)!=WM_LBUTTONDOWN && HIWORD(lp)!=WM_LBUTTONDBLCLK) return MA_NOACTIVATE;
            POINT point{};
            GetCursorPos(&point);
            ScreenToClient(window,&point);
            return CardHit(CardClient(*card,MAKELPARAM(point.x,point.y)),false,0) ? MA_NOACTIVATE : MA_ACTIVATE;
        }
        case WM_DPICHANGED: {
            const auto dpi=HIWORD(wp);
            if (card->color) {
                MONITORINFO info{sizeof(info)};
                if (GetMonitorInfoW(card->monitor,&info))
                    PlaceCaptureCard(window,*card,ColorCardBounds(info.rcWork,dpi),dpi);
            } else ArrangeCaptures(card->monitor);
            return 0;
        }
        case WM_TIMER:
            if (wp==ShareTimeout) { CheckShare(window,card->share); return 0; }
            if (wp==motion::TimerId) { card->Tick(window); return 0; }
            if (wp==DismissCardTimer && !card->leaving && !card->hidden && !card->hover && !card->dragReady && !card->pendingDrag && !card->interacting &&
                (!card->systemDialog || !*card->systemDialog) &&
                (!card->imageEditor || !IsWindow(card->imageEditor))) {
                KillTimer(window,DismissCardTimer);
                card->AutoDismiss(window);
            }
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            BeginPaint(window, &paint);
            EndPaint(window, &paint);
            if (card->size.cx) card->layer.Present(window,card->frame,nullptr,card->Alpha());
            return 0;
        }
        case WM_LBUTTONUP: {
            if (!card->pressArmed) return 0;
            const auto hit=CardHit(CardClient(*card,lp),card->color,RecentColors().size());
            const auto pressed=card->pressed;
            const bool body=!pressed && !hit;
            const bool edit=body && card->doublePress && card->firstBodyClick;
            const bool button=pressed && pressed==hit && !card->doublePress;
            card->pressArmed=card->dragReady=false;
            card->firstBodyClick=body && !card->doublePress;
            ReleaseCapture();
            if (edit) card->Invoke(window,EditId);
            else if (button) card->Invoke(window,pressed);
            return 0;
        }
        case WM_LBUTTONDOWN:
        case WM_LBUTTONDBLCLK: {
            card->pressed=CardHit(CardClient(*card,lp),card->color,RecentColors().size());
            if (!card->recording.empty() && card->pressed==PinId) card->pressed=0;
            card->dragStart={GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
            card->doublePress=message==WM_LBUTTONDBLCLK;
            card->pressArmed=true;
            card->dragReady=!card->color && !card->pressed && !card->pendingDrag;
            if (!card->color && !card->pressed) {
                SetForegroundWindow(window);
                SetFocus(window);
            }
            SetCapture(window);
            return 0;
        }
        case WM_MOUSELEAVE:
            card->SetHover(window,false,0);
            return 0;
        case WM_RBUTTONUP:
        case WM_CONTEXTMENU:
            if (!card->color) ShowCardMenu(window,*card);
            return 0;
        case WM_MOUSEMOVE: {
            const auto id=CardHit(CardClient(*card,lp),card->color,RecentColors().size());
            if (!card->hover || card->active!=id) {
                card->SetHover(window,true,id);
                TRACKMOUSEEVENT tracking{sizeof(tracking),TME_LEAVE,window,0};
                TrackMouseEvent(&tracking);
            }
            if (card->pressArmed && (wp & MK_LBUTTON) &&
                (abs(GET_X_LPARAM(lp)-card->dragStart.x) >= std::max(1,GetSystemMetrics(SM_CXDRAG)/2) ||
                    abs(GET_Y_LPARAM(lp)-card->dragStart.y) >= std::max(1,GetSystemMetrics(SM_CYDRAG)/2))) {
                const auto drag=card->dragReady;
                card->firstBodyClick=card->pressArmed=card->dragReady=false;
                ReleaseCapture();
                if (!drag) return 0;
                static UINT_PTR nextDrag{};
                const auto file=card->ShellFile();
                const auto dragId=++nextDrag;
                BeginShellFileDrag(file,window,CardDragComplete,dragId);
                card->pendingDrag=dragId;
            }
            return 0;
        }
        case WM_CAPTURECHANGED:
            card->dragReady=card->pressArmed=false;
            return 0;
        case WM_KEYDOWN: {
            const bool ctrl=GetKeyState(VK_CONTROL)<0, shift=GetKeyState(VK_SHIFT)<0, alt=GetKeyState(VK_MENU)<0;
            if (!card->color && GetFocus()==window && !alt) {
                if (wp==VK_APPS || (wp==VK_F10 && shift)) { ShowCardMenu(window,*card); return 0; }
                const bool image=card->recording.empty();
                UINT action{};
                if (!shift) {
                    if (wp=='E') action=EditId;
                    if (wp=='S') action=SaveId;
                    if (wp=='C' && ctrl) action=CopyId;
                    if (wp=='W' && ctrl) action=CloseId;
                    if (wp==VK_ESCAPE && !ctrl) action=CloseId;
                    if (!ctrl && image) {
                        if (wp=='P') action=PinId;
                        if (wp=='O') action=OcrId;
                        if (wp=='B') action=BackdropId;
                    }
                }
                if (action) { card->Invoke(window,action); return 0; }
            }
            if (card->color && wp==VK_ESCAPE) DestroyWindow(window);
            else if (card->color && wp=='C' && GetKeyState(VK_CONTROL)<0 && GetKeyState(VK_SHIFT)<0)
                card->Invoke(window,ColorId+3);
            else if ((wp == VK_RETURN || wp == VK_SPACE) && !ctrl && !shift && !alt && card->active) card->Invoke(window, card->active);
            else if (wp == VK_TAB || wp == VK_LEFT || wp == VK_RIGHT) {
                std::vector<int> ids;
                if (card->color) {
                    ids.push_back(NewColorId); ids.push_back(ColorSettingsId);
#ifdef WINSHOT_USE_RUST_CORE
                    ids.push_back(P3Id);
#endif
                    for (int i = 0; i < 4; ++i) ids.push_back(ColorId+i);
                    for (int i = 0; i < int(RecentColors().size()); ++i) ids.push_back(RecentId+i);
                } else for (const auto& button : CaptureButtons)
                    if (card->recording.empty() || button.id!=PinId) ids.push_back(button.id);
                auto it = std::find(ids.begin(), ids.end(), card->active);
                const bool reverse = wp == VK_LEFT || (wp == VK_TAB && GetKeyState(VK_SHIFT) < 0);
                const int index = it == ids.end() ? (reverse ? int(ids.size())-1 : 0) :
                    (int(it-ids.begin()) + int(ids.size()) + (reverse ? -1 : 1)) % int(ids.size());
                card->SetHover(window,true,ids[index]);
            }
            return 0;
        }
        case WM_NCDESTROY: {
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            const auto monitor=card->monitor;
            const bool arrange=!card->color && std::erase(OpenCaptures(),window);
            delete card;
            if (arrange) ArrangeCaptures(monitor);
            break;
        }
        }
    } catch (...) {
        MessageBoxW(window, L"WinShot X could not finish this action.", L"WinShot X", MB_ICONERROR);
    }
    return DefWindowProcW(window, message, wp, lp);
}

HINSTANCE CardWindowClass() {
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{CS_DBLCLKS, CardProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW), nullptr, nullptr, CardClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    return instance;
}

HMONITOR CardMonitor(bool active,HWND foreground,POINT pointer) {
    if (!active) return MonitorFromPoint({0,0},MONITOR_DEFAULTTOPRIMARY);
    if (foreground) return MonitorFromWindow(foreground,MONITOR_DEFAULTTONEAREST);
    return MonitorFromPoint(pointer,MONITOR_DEFAULTTONEAREST);
}
HWND OpenCard(Image image, bool color = false, HWND owner = nullptr, std::wstring recording = {},
    HWND foreground=nullptr, std::wstring savedFile={}, std::wstring shellFile={}) {
    const auto instance = CardWindowClass();
    auto card = std::make_unique<Card>();
    card->image = std::move(image);
    card->recording=std::move(recording);
    card->savedFile=std::move(savedFile);
    card->shellFile=std::move(shellFile);
    card->color = color;
    card->owner = owner;
    if (!color) {
        card->scale=int(Settings().quickScale);
        card->dismissAction=Settings().quickDismissAction;
        card->fitPreview=card->image.height>2ull*card->image.width;
    }
    if (card->color) {
        const auto& p = card->image.pixels;
        AddColor(RecentColors(), DWORD(p[2])<<16 | DWORD(p[1])<<8 | p[0]);
    }
    auto& cache=UiGraphics();
    card->device=cache.device;
    card->graphics.draw=cache.card.draw;
    card->graphics.brush=cache.card.brush;
    card->graphics.text=cache.card.text;
    card->graphics.label=cache.card.label;
    POINT point{};
    GetCursorPos(&point);
    MONITORINFO monitor{sizeof(monitor)};
    card->monitor=CardMonitor(color || Settings().quickActiveDisplay,foreground,point);
    if (!GetMonitorInfoW(card->monitor,&monitor))
        Check(HRESULT_FROM_WIN32(GetLastError()));
    const DWORD style = WS_POPUP;
    const DWORD extended = WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE;
    RECT size{0,0,card->color ? ColorWidth : CardWidth,card->color ? ColorHeight : CaptureHeight};
    AdjustWindowRectExForDpi(&size, style, FALSE, extended, GetDpiForSystem());
    auto window = CreateWindowExW(extended, CardClass, card->color ? L"Screen color" : L"Quick Access", style,
        monitor.rcWork.right - Width(size) - 16, monitor.rcWork.bottom - Height(size) - 16,
        Width(size), Height(size), nullptr, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(window);
    try {
        if (color) {
            const auto dpi=GetDpiForWindow(window);
            PlaceCaptureCard(window,*card,ColorCardBounds(monitor.rcWork,dpi),dpi);
        } else {
            ArmCardDismiss(window,Settings());
            OpenCaptures().push_back(window);
        }
        const auto display=card->monitor;
        SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(card.release()));
        if (color) ShowWindow(window,SW_SHOWNOACTIVATE);
        else {
            for (const auto capture : OpenCaptures()) {
                auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(capture,GWLP_USERDATA));
                if (state && state->hidden) { state->SetAside(capture,false); ArrangeCaptures(state->monitor); }
            }
            ArrangeCaptures(display);
        }
    }
    catch (...) { DestroyWindow(window); throw; }
    return window;
}
bool WriteFileAtomically(const wchar_t* path, const std::uint8_t* data, size_t size, bool replace=true) {
    GUID id{};
    Check(CoCreateGuid(&id));
    wchar_t nonce[39]{};
    if (!StringFromGUID2(id, nonce, static_cast<int>(std::size(nonce)))) Check(E_FAIL);
    struct TemporaryFile {
        std::wstring path;
        bool owned{};
        ~TemporaryFile() { if (owned) DeleteFileW(path.c_str()); }
    } temporary{std::wstring(path,size_t(PathFindFileNameW(path)-path))+nonce+L".tmp"};
    {
        Handle handle(CreateFileW(temporary.path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
        if (!handle) Check(HRESULT_FROM_WIN32(GetLastError()));
        temporary.owned = true;
        while (size) {
            const DWORD batch = static_cast<DWORD>(std::min(size, size_t(MAXDWORD)));
            DWORD written{};
            if (!WriteFile(handle.value, data, batch, &written, nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
            if (!written) Check(E_FAIL);
            size -= written;
            data += written;
        }
        if (!FlushFileBuffers(handle.value)) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    const DWORD flags=MOVEFILE_WRITE_THROUGH|(replace ? MOVEFILE_REPLACE_EXISTING : 0);
    if (!MoveFileExW(temporary.path.c_str(),path,flags)) {
        const auto error=GetLastError();
        if (!replace && (error==ERROR_ALREADY_EXISTS || error==ERROR_FILE_EXISTS)) return false;
        Check(HRESULT_FROM_WIN32(error));
    }
    temporary.owned = false;
    return true;
}

#ifdef WINSHOT_USE_RUST_CORE
struct ScrollWindow {
    HWND window{};
    unsigned command{};
    winshot_raster preview{};
    void Refresh(const ScrollSession& session) {
        winshot_raster next{};
        if (session.Preview(&next)!=WINSHOT_OK) return;
        winshot_buffer_free(preview.buffer);
        preview=next;
        InvalidateRect(GetDlgItem(window,12),nullptr,FALSE);
    }
    void Draw(const DRAWITEMSTRUCT& item) const {
        const auto& r=item.rcItem;
        FillRect(item.hDC,&r,GetSysColorBrush(COLOR_WINDOW));
        if (!preview.buffer.data) return;
        const double scale=std::min(double(Width(r))/preview.width,double(Height(r))/preview.height);
        const int w=std::max(1,int(preview.width*scale)), h=std::max(1,int(preview.height*scale));
        const BITMAPINFO info{{sizeof(BITMAPINFOHEADER),LONG(preview.width),-LONG(preview.height),1,32,BI_RGB}};
        SetStretchBltMode(item.hDC,HALFTONE);
        SetBrushOrgEx(item.hDC,0,0,nullptr);
        StretchDIBits(item.hDC,(Width(r)-w)/2,(Height(r)-h)/2,w,h,0,0,
            preview.width,preview.height,preview.buffer.data,&info,DIB_RGB_COLORS,SRCCOPY);
    }
    ~ScrollWindow() {
        if (window) DestroyWindow(window);
        winshot_buffer_free(preview.buffer);
    }
};
struct ScrollTarget {
    RECT area;
    POINT center{area.left+Width(area)/2,area.top+Height(area)/2};
    HWND pane=WindowFromPoint(center);
    HWND root=GetAncestor(pane,GA_ROOT);
    bool Clear() const {
        RECT bounds{},intersection{};
        if (!pane || WindowFromPoint(center)!=pane || !GetWindowRect(pane,&bounds) ||
            !IntersectRect(&intersection,&bounds,&area) || !EqualRect(&intersection,&area)) return false;
        // A small overlapping popup may cover none of the usual hit-test points.
        for (auto above=GetWindow(root,GW_HWNDPREV);above;above=GetWindow(above,GW_HWNDPREV)) {
            DWORD cloaked{};
            if (!IsWindowVisible(above) || IsIconic(above) ||
                (SUCCEEDED(DwmGetWindowAttribute(above,DWMWA_CLOAKED,&cloaked,sizeof(cloaked))) && cloaked))
                continue;
            if (FAILED(DwmGetWindowAttribute(above,DWMWA_EXTENDED_FRAME_BOUNDS,&bounds,sizeof(bounds))))
                GetWindowRect(above,&bounds);
            if (IntersectRect(&intersection,&bounds,&area)) return false;
        }
        return true;
    }
    Image Read(Desktop& desktop) const {
        Check(DwmFlush());
        if (!Clear()) return {};
        for (auto& display : desktop.displays) {
            RECT part{};
            if (IntersectRect(&part,&display.bounds,&area)) desktop.Refresh(display,80,true);
        }
        return Clear() ? desktop.Crop(area) : Image{};
    }
};
LRESULT CALLBACK ScrollProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_NCCREATE) {
        const auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto state = reinterpret_cast<ScrollWindow*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (state && message==WM_DRAWITEM && wp==12) {
        state->Draw(*reinterpret_cast<const DRAWITEMSTRUCT*>(lp));
        return TRUE;
    }
    if (state && (message == WM_COMMAND || message == WM_CLOSE || message == WM_TIMER)) {
        state->command = message == WM_CLOSE ? 3 : message == WM_TIMER ? 5 : LOWORD(wp);
        return 0;
    }
    return DefWindowProcW(window, message, wp, lp);
}
#endif
}

void TestPrintFit() {
    const auto landscape=FitPrintedImage(Image{640,360,{}},800,1000);
    const auto portrait=FitPrintedImage(Image{360,640,{}},800,1000);
    const RECT expectedLandscape{0,275,800,725}, expectedPortrait{118,0,681,1000};
    if (!EqualRect(&landscape,&expectedLandscape) || !EqualRect(&portrait,&expectedPortrait)) Check(E_FAIL);
}
void QuickAccess(Image image) { OpenCard(std::move(image)); }
void TestWarmCards() {
    const Image image{320,200,std::vector<BYTE>(320*200*4,255)};
    const auto device=UiGraphics().device;
    const auto context=UiGraphics().card.draw;
    for (int i=0;i<4;++i) {
        auto start=Now();
        auto hwnd=OpenCard(image);
        auto card=reinterpret_cast<Card*>(GetWindowLongPtrW(hwnd,GWLP_USERDATA));
        const bool valid=IsWindowVisible(hwnd) && card && card->device==device &&
            card->graphics.draw==context && (!i || Milliseconds(start)<250);
        DestroyWindow(hwnd);
        if (!valid) Check(E_FAIL);
    }
    ReleaseUiGraphics();
}
void RecordingCard(Image preview,const std::wstring& path) { OpenCard(std::move(preview),false,nullptr,path); }
PCWSTR ScreenshotExtension(unsigned format) {
    constexpr PCWSTR extensions[]{L".png",L".bmp",L".webp",L".jpg"};
    if (format==unsigned(ImageFormat::WebP) && !WebPExportAvailable()) return extensions[0];
    return format<std::size(extensions) ? extensions[format] : extensions[0];
}
bool WebPExportAvailable() {
#ifdef WINSHOT_USE_RUST_CORE
    return true;
#else
    return false;
#endif
}
static ImageFormat EffectiveImageFormat(unsigned value) {
    const auto format=ImageFormat(value);
    return format==ImageFormat::WebP && !WebPExportAvailable() ? ImageFormat::Png : format;
}
static std::vector<BYTE> EncodeScreenshot(const Image& image,ImageFormat format) {
    std::vector<std::uint8_t> bytes;
    if (format==ImageFormat::Bmp) {
        const auto size=image.pixels.size();
        constexpr DWORD offset=sizeof(BITMAPFILEHEADER)+sizeof(BITMAPINFOHEADER);
        if (size>MAXDWORD-offset) Check(E_INVALIDARG);
        const BITMAPFILEHEADER header{0x4d42,DWORD(offset+size),0,0,offset};
        const BITMAPINFOHEADER info{sizeof(BITMAPINFOHEADER),LONG(image.width),-LONG(image.height),
            1,32,BI_RGB,DWORD(size)};
        bytes.resize(offset+size);
        memcpy(bytes.data(),&header,sizeof(header));
        memcpy(bytes.data()+sizeof(header),&info,sizeof(info));
        memcpy(bytes.data()+offset,image.pixels.data(),size);
    } else if (format==ImageFormat::Jpeg) bytes=EncodeJpeg(image);
#ifdef WINSHOT_USE_RUST_CORE
    else if (format==ImageFormat::WebP) {
        CoreBuffer encoded;
        if (winshot_pixels_encode(CoreImage(image),WINSHOT_LOSSLESS_WEBP,&encoded.value)!=WINSHOT_OK) Check(E_FAIL);
        bytes.assign(encoded.value.data,encoded.value.data+encoded.value.len);
    }
#endif
    else bytes=EncodePng(image);
    return bytes;
}
static std::wstring ExportScreenshot(const NativeSettings& settings,const Image& image,SYSTEMTIME time,
    unsigned* counter=nullptr,HWND foreground=nullptr,const std::wstring* preparedName=nullptr) {
    const auto format=EffectiveImageFormat(settings.imageFormat);
    const auto extension=ScreenshotExtension(unsigned(format));
    const auto name=preparedName ? *preparedName : counter ? CaptureFilename(settings.name,L"capture",L"",time,counter) :
        CaptureFilenameForSave(settings.name,L"capture",L"",time,foreground);
    const auto bytes=EncodeScreenshot(image,format);
    for (unsigned suffix=1;suffix<10000;++suffix) {
        const auto path=settings.folder+L"\\"+CaptureCollisionName(name,extension,suffix,false);
        if (WriteFileAtomically(path.c_str(),bytes.data(),bytes.size(),false)) return path;
    }
    Check(HRESULT_FROM_WIN32(ERROR_FILE_EXISTS));
    return {};
}
static std::wstring DefaultExportFolder() {
    wchar_t root[32768]{};
    const auto length=GetEnvironmentVariableW(L"WINSHOT_X_LOCAL_ROOT",root,DWORD(std::size(root)));
    std::wstring folder;
    if (length && length<std::size(root)) folder=std::wstring(root)+L"\\Captures";
    else {
        PWSTR pictures{};
        Check(SHGetKnownFolderPath(FOLDERID_Pictures,KF_FLAG_CREATE,nullptr,&pictures));
        struct Free { PWSTR value; ~Free() { CoTaskMemFree(value); } } free{pictures};
        folder=std::wstring(pictures)+L"\\WinShot X";
    }
    if (!CreateDirectoryW(folder.c_str(),nullptr) && GetLastError()!=ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    return folder;
}
static std::wstring SaveAfterCapture(HWND owner, const NativeSettings& settings, const Image& image, SYSTEMTIME time,HWND foreground=nullptr) {
    if (!settings.screenshot[2]) return {};
    auto chosen=settings;
    if (chosen.folder.empty()) chosen.folder=DefaultExportFolder();
    if (!chosen.askForName) {
        try { return ExportScreenshot(chosen,image,time,nullptr,foreground); }
        catch (HRESULT error) {
            if (error!=HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND) && error!=HRESULT_FROM_WIN32(ERROR_DIRECTORY) &&
                error!=E_ACCESSDENIED && error!=HRESULT_FROM_WIN32(ERROR_WRITE_PROTECT) &&
                error!=HRESULT_FROM_WIN32(ERROR_INVALID_DRIVE)) throw;
            // Let the user pick another destination without changing their preferred folder.
            chosen.folder=DefaultExportFolder();
        }
    }
    const auto attributes=GetFileAttributesW(chosen.folder.c_str());
    if (attributes==INVALID_FILE_ATTRIBUTES || !(attributes&FILE_ATTRIBUTE_DIRECTORY)) chosen.folder=DefaultExportFolder();
    return SaveImageDialog(owner,image,false,nullptr,
        CaptureFilenameForSave(chosen.name,L"capture",L"",time,foreground),&chosen);
}
namespace {
void SaveCaptureStack(const std::wstring& folder) {
    auto settings=Settings();
    settings.folder=folder;
    SYSTEMTIME time{};
    GetLocalTime(&time);
    for (const auto window : OpenCaptures()) {
        const auto card=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        if (!card) continue;
        if (card->recording.empty()) {
            RememberLocalFile(ExportScreenshot(settings,card->image,time));
            continue;
        }
        const auto name=card->recording.substr(card->recording.find_last_of(L"\\/")+1);
        const auto dot=name.find_last_of(L'.');
        const auto stem=name.substr(0,dot);
        const auto extension=dot==name.npos ? std::wstring{} : name.substr(dot);
        for (unsigned index=1;;++index) {
            const auto path=folder+L"\\"+CaptureCollisionName(stem,extension,index,false);
            if (CopyFileW(card->recording.c_str(),path.c_str(),TRUE)) break;
            const auto error=GetLastError();
            if ((error!=ERROR_ALREADY_EXISTS && error!=ERROR_FILE_EXISTS) || index>=9999)
                Check(HRESULT_FROM_WIN32(error));
        }
    }
}
void Card::AutoDismiss(HWND window) {
    if (dismissAction==2) {
        if (recording.empty()) CopyImage(window,image);
        else CopyFileList(window,{recording});
    } else if (dismissAction==1 && recording.empty()) {
        auto settings=Settings();
        if (settings.folder.empty()) settings.folder=DefaultExportFolder();
        SYSTEMTIME time{};
        GetLocalTime(&time);
        RememberLocalFile(ExportScreenshot(settings,image,time));
    }
    Dismiss(window);
}
std::wstring SaveCardImage(HWND owner,const Image& image,LPOFNHOOKPROC hook) {
    const auto& settings=Settings();
    SYSTEMTIME time{};
    GetLocalTime(&time);
    auto path=settings.quickSaveImmediately && !settings.folder.empty() ? ExportScreenshot(settings,image,time) :
        SaveImageDialog(owner,image,false,hook);
    if (!path.empty()) RememberLocalFile(path);
    return path;
}

std::wstring MaterializeCapture(const Image& image) {
    wchar_t folder[MAX_PATH]{};
    const auto length=GetTempPathW(DWORD(std::size(folder)),folder);
    if (!length || length>=std::size(folder)) Check(E_FAIL);
    auto settings=Settings();
    settings.folder=std::wstring(folder)+L"WinShot X";
    if (!CreateDirectoryW(settings.folder.c_str(),nullptr) && GetLastError()!=ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    settings.imageFormat=unsigned(ImageFormat::Png);
    SYSTEMTIME time{};
    GetLocalTime(&time);
    ownedTemporaries.push_back(ExportScreenshot(settings,image,time));
    return ownedTemporaries.back();
}
}
void DeleteOwnedTemporaries() {
    for (const auto& path : ownedTemporaries) DeleteFileW(path.c_str());
    ownedTemporaries.clear();
}
void ShareLocalFile(HWND owner,std::wstring path,std::shared_ptr<FileShare>& session) {
    // Resolve storage on the MTA before asking the shell to open. DataRequested
    // can now supply the complete package synchronously on the foreground window.
    const auto file=ShareFile::GetFileFromPathAsync(path).get();
    SetForegroundWindow(owner);
    const auto interop=winrt::get_activation_factory<FileShare::Manager>().as<IDataTransferManagerInterop>();
    auto next=std::make_shared<FileShare>();
    winrt::check_hresult(interop->GetForWindow(owner,winrt::guid_of<FileShare::Manager>(),
        winrt::put_abi(next->manager)));
    session.reset();
    next->path=std::move(path);
    next->token=next->manager.DataRequested([file,weak=std::weak_ptr(next)](const auto&,const auto& args) {
        const auto active=weak.lock();
        if (!active) return;
        active->requested=true;
        try { SetSharePayload(args.Request().Data(),file); }
        catch (...) { args.Request().FailWithDisplayText(L"WinShot X could not share the capture."); }
    });
    session=std::move(next);
    const auto hr=interop->ShowShareUIForWindow(owner);
    if (FAILED(hr) || !SetTimer(owner,ShareTimeout,5000,nullptr)) CheckShare(owner,session);
}
void CheckShare(HWND owner,std::shared_ptr<FileShare>& session) {
    KillTimer(owner,ShareTimeout);
    if (!session || session->requested) return;
    // ShowShareUIForWindow can return S_OK without the shell ever requesting
    // the file. Revoke the old request before offering another destination.
    const auto path=std::move(session->path);
    session.reset();
    wchar_t local[MAX_PATH]{};
    const auto length=GetEnvironmentVariableW(L"LOCALAPPDATA",local,MAX_PATH);
    const auto blip=std::wstring(local,length<MAX_PATH ? length : 0)+L"\\Microsoft\\WindowsApps\\blip.exe";
    if (!length || length>=MAX_PATH || GetFileAttributesW(blip.c_str())==INVALID_FILE_ATTRIBUTES) {
        MessageBoxW(owner,L"Windows Share did not respond. Try sharing the file again.",L"Share capture",MB_ICONWARNING);
        return;
    }
    const auto prompt=std::wstring(L"Windows Share did not respond. Choose a recipient in Blip for ")+
        PathFindFileNameW(path.c_str())+L"?";
    if (MessageBoxW(owner,prompt.c_str(),L"Share capture",MB_YESNO|MB_DEFBUTTON2|MB_ICONQUESTION)!=IDYES) return;
    const auto args=L"--file \""+path+L"\"";
    if (GetFileAttributesW(path.c_str())==INVALID_FILE_ATTRIBUTES ||
        INT_PTR(ShellExecuteW(owner,L"open",blip.c_str(),args.c_str(),nullptr,SW_SHOWNORMAL))<=32)
        MessageBoxW(owner,L"Could not open the selected capture in Blip.",L"Share capture",MB_ICONERROR);
}

void PrintLocalImage(HWND owner,const Image& image) {
    RunCardDialog(owner,std::make_shared<std::atomic_bool>(false),
        [owner,image] { PrintCapture(owner,image); });
}

void RestoreLocalCapture(HWND owner,PCWSTR path) {
    const auto extension=PathFindExtensionW(path);
    if (!_wcsicmp(extension,L".mp4") || !_wcsicmp(extension,L".mov") ||
        !_wcsicmp(extension,L".m4v"))
        OpenCard(VideoFrame(path,0),false,owner,path);
    else if (!_wcsicmp(extension,L".gif")) OpenCard(DecodeLocalImage(path),false,owner,path);
    else OpenCard(DecodeLocalImage(path),false,owner,{},nullptr,path);
}

bool CanPinLastCapture() { return !lastScreenshot.pixels.empty() || !lastScreenshotPath.empty(); }
void PinLastCapture() {
    if (!lastScreenshot.pixels.empty()) Pin(lastScreenshot);
    else if (!lastScreenshotPath.empty()) Pin(DecodeLocalImage(lastScreenshotPath.c_str()));
}
std::vector<std::uint8_t> EncodeLocalImageLike(PCWSTR path,const Image& image) {
    const auto extension=PathFindExtensionW(path);
    if (!_wcsicmp(extension,L".bmp")) return EncodeScreenshot(image,ImageFormat::Bmp);
    if (!_wcsicmp(extension,L".webp")) return EncodeScreenshot(image,ImageFormat::WebP);
    if (!_wcsicmp(extension,L".png")) return EncodePng(image);
    return EncodeJpeg(image);
}

bool CanRestoreCapture() { return closedCapture.has_value(); }
void RestoreCapture(HWND owner) {
    if (!closedCapture) return;
    const auto& capture=*closedCapture;
    OpenCard(capture.image,false,owner,capture.recording,GetForegroundWindow(),capture.savedFile,capture.shellFile);
    closedCapture.reset();
}
void TestCardRestore() {
    struct Cleanup {
        ~Cleanup() {
            while (!OpenCaptures().empty()) DestroyWindow(OpenCaptures().back());
            closedCapture.reset();
        }
    } cleanup;
    const Image expected{2,1,{1,2,3,255,4,5,6,255}};
    OpenCard(expected,false,nullptr,{},nullptr,L"existing.png");
    const auto card=[](HWND window) { return reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA)); };
    auto first=OpenCaptures().back();
    card(first)->Invoke(first,HideAllId);
    if (!IsWindow(first) || !card(first)->hidden || CanRestoreCapture()) Check(E_FAIL);
    OpenCard(expected);
    auto second=OpenCaptures().back();
    if (card(first)->hidden) Check(E_FAIL);
    card(second)->Invoke(second,CloseId);
    const auto started=Now();
    while (IsWindow(second) && Milliseconds(started)<1000) {
        MSG message{};
        if (PeekMessageW(&message,second,WM_TIMER,WM_TIMER,PM_REMOVE)) DispatchMessageW(&message);
        else Sleep(1);
    }
    if (!IsWindow(first) || IsWindow(second) || !CanRestoreCapture()) Check(E_FAIL);
    OpenCard(expected);
    card(first)->Invoke(first,CloseAllId);
    const auto closing=Now();
    while (IsWindow(first) && Milliseconds(closing)<1000) {
        MSG message{};
        if (PeekMessageW(&message,first,WM_TIMER,WM_TIMER,PM_REMOVE)) DispatchMessageW(&message);
        else Sleep(1);
    }
    if (!OpenCaptures().empty() || !CanRestoreCapture()) Check(E_FAIL);
    RestoreCapture(nullptr);
    if (OpenCaptures().size()!=1 || CanRestoreCapture()) Check(E_FAIL);
    const auto restored=card(OpenCaptures().back());
    if (restored->image.pixels!=expected.pixels || restored->savedFile!=L"existing.png") Check(E_FAIL);
}
void TestSharePayload(PCWSTR base) {
    const auto path=std::wstring(base)+L".share.png";
    struct Cleanup {
        PCWSTR path;
        ~Cleanup() { DeleteFileW(path); }
    } cleanup{path.c_str()};
    const auto png=EncodePng({2,1,{1,2,3,255,4,5,6,255}});
    if (!WriteFileAtomically(path.c_str(),png.data(),png.size())) Check(E_FAIL);
    const auto file=ShareFile::GetFileFromPathAsync(path).get();
    const winrt::Windows::ApplicationModel::DataTransfer::DataPackage data;
    SetSharePayload(data,file);
    const auto items=data.GetView().GetStorageItemsAsync().get();
    if (items.Size()!=1 || items.GetAt(0).Path()!=file.Path() ||
        data.Properties().Title()!=file.Name() ||
        data.RequestedOperation()!=winrt::Windows::ApplicationModel::DataTransfer::DataPackageOperation::Copy)
        Check(E_FAIL);
}
void TestCardOpenWith(PCWSTR base) {
    const auto path=std::wstring(base)+L".open-with.png";
    struct Cleanup {
        PCWSTR path;
        ~Cleanup() { DeleteFileW(path); }
    } cleanup{path.c_str()};
    const auto png=EncodePng({2,1,{1,2,3,255,4,5,6,255}});
    if (!WriteFileAtomically(path.c_str(),png.data(),png.size())) Check(E_FAIL);
    TestOpenWithFile(path.c_str());
}
void PlayShutter(HWND owner) {
    const auto& options=Settings();
    constexpr UINT sounds[]{IDW_SHUTTER_DEFAULT,IDW_SHUTTER_CLASSIC,IDW_SHUTTER_SUBTLE};
    if (owner) RemovePropW(owner,L"WinShotX.LastShutter");
    if (!options.playSounds || options.shutterSound>=std::size(sounds)) return;
    const auto sample=sounds[options.shutterSound];
    if (PlaySoundW(MAKEINTRESOURCEW(sample),GetModuleHandleW(nullptr),SND_RESOURCE|SND_ASYNC|SND_NODEFAULT) && owner)
        SetPropW(owner,L"WinShotX.LastShutter",HANDLE(UINT_PTR(sample)));
}
void FinishRecording(HWND owner,const std::wstring& path,PCWSTR previewSource) {
    // The recorder has stopped loopback audio and finalized the file.
    PlayShutter(owner);
    const auto actions=Settings().recording;
    NotifyCapture(owner,Settings().notifySave,L"Recording saved.");
    if (actions[1]) CopyFileList(owner,{path});
    if (actions[0]) RecordingCard(VideoFrame(previewSource,0),path);
    if (actions[3]) EditMediaFile(path.c_str(),false);
}
void ApplyCaptureOverride(NativeSettings& options,unsigned then) {
    if (!then) return;
    options.screenshot = {bool(then & PostCard), bool(then & PostCopy), bool(then & PostSave), bool(then & PostEdit)};
    options.screenshotPin = bool(then & PostPin);
}
namespace {
// The UI owns the queue and all HWND state. Only the front job runs, so a
// second capture cannot overtake the first clipboard, file or history write.
struct ScreenshotJob {
    NativeSettings options;
    Image image;
    HWND owner{},card{};
    std::weak_ptr<int> original;
    SYSTEMTIME time{};
    std::wstring name,path;
    bool copied{},failed{},chooseFolder{};
    std::future<void> work;

    void Persist() {
        Check(RoInitialize(RO_INIT_MULTITHREADED));
        struct Apartment { ~Apartment() { RoUninitialize(); } } apartment;
        if (options.screenshot[1]) {
            try { CopyImage(owner,image); copied=true; }
            catch (...) { failed=true; }
        }
        if (!options.screenshot[2]) return;
        if (options.folder.empty()) options.folder=DefaultExportFolder();
        try { path=ExportScreenshot(options,image,time,nullptr,nullptr,&name); }
        catch (HRESULT error) {
            if (error!=HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND) && error!=HRESULT_FROM_WIN32(ERROR_DIRECTORY) &&
                error!=E_ACCESSDENIED && error!=HRESULT_FROM_WIN32(ERROR_WRITE_PROTECT) &&
                error!=HRESULT_FROM_WIN32(ERROR_INVALID_DRIVE)) throw;
            chooseFolder=true;
            return;
        }
        RememberSavedCapture(options,path);
    }
    void Complete(bool latest) {
        if (chooseFolder) {
            auto prompt=options;
            prompt.askForName=1;
            prompt.folder=DefaultExportFolder();
            path=SaveImageDialog(owner,image,false,nullptr,name,&prompt);
            if (!path.empty()) RememberSavedCapture(options,path);
        }
        if (!path.empty()) {
            if (!original.expired() && IsWindow(card)) {
                auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(card,GWLP_USERDATA));
                if (state && state->pendingSave==original.lock()) state->savedFile=path;
            }
            if (latest) { lastScreenshotPath=path; lastScreenshot={}; }
        }
        if (copied) NotifyCapture(owner,options.notifyCopy,L"Image copied to the clipboard.");
        if (!path.empty()) NotifyCapture(owner,options.notifySave,L"Screenshot saved.");
        if (failed) ShowToast(L"One or more after-capture actions could not finish.");
    }
};
thread_local std::deque<std::unique_ptr<ScreenshotJob>> saves;
thread_local UINT_PTR saveTimer{};
void CALLBACK PollScreenshotJobs(HWND,UINT,UINT_PTR,DWORD) { DrainScreenshotJobs(false); }
void StartSave(ScreenshotJob& job) {
    try { job.work=std::async(std::launch::async,[&job]{ job.Persist(); }); }
    catch (...) { job.failed=true; }
}
}
void DrainScreenshotJobs(bool wait) {
    while (!saves.empty()) {
        auto& work=saves.front()->work;
        if (!wait && work.valid() && work.wait_for(std::chrono::seconds(0))!=std::future_status::ready) return;
        if (work.valid()) try { work.get(); } catch (...) { saves.front()->failed=true; }
        auto job=std::move(saves.front());
        saves.pop_front();
        if (!saves.empty()) StartSave(*saves.front());
        try { job->Complete(saves.empty()); }
        catch (...) { OutputDebugStringW(L"WinShot X: screenshot completion failed\n"); }
    }
    if (saveTimer) { KillTimer(nullptr,saveTimer); saveTimer=0; }
}
void FinishScreenshot(HWND owner,Image image,unsigned then,HWND foreground) {
    auto options=Settings();
    ApplyCaptureOverride(options,then);
    PlayShutter(owner);
    bool failed{};
    const auto run=[&](auto&& action) { try { action(); } catch (...) { failed=true; } };
    if (options.screenshot[0] && !options.askForName && (options.screenshot[1] || options.screenshot[2])) {
        if (saves.size()>=4) DrainScreenshotJobs(true);
        auto job=std::make_unique<ScreenshotJob>();
        job->owner=owner;
        job->options=options;
        GetLocalTime(&job->time);
        if (options.screenshot[2])
            job->name=CaptureFilenameForSave(options.name,L"capture",L"",job->time,foreground);
        run([&] {
            job->card=OpenCard(image,false,owner,{},foreground);
            auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(job->card,GWLP_USERDATA));
            state->pendingSave=std::make_shared<int>(0);
            job->original=state->pendingSave;
        });
        lastScreenshotPath.clear();
        lastScreenshot=image;
        job->image=std::move(image);
        saves.push_back(std::move(job));
        if (saves.size()==1) StartSave(*saves.front());
        if (!saveTimer) saveTimer=SetTimer(nullptr,0,16,PollScreenshotJobs);
        run([&] { PinScreenshot(lastScreenshot,options.screenshotPin!=0); });
        if (options.screenshot[3]) run([&] { Edit(lastScreenshot); });
        if (!saveTimer) DrainScreenshotJobs(true);
        if (failed) ShowToast(L"One or more after-capture actions could not finish.");
        return;
    }
    DrainScreenshotJobs(true);
    if (options.screenshot[1]) run([&] {
        CopyImage(owner,image);
        NotifyCapture(owner,options.notifyCopy,L"Image copied to the clipboard.");
    });
    std::wstring savedFile;
    run([&] {
        SYSTEMTIME time{};
        GetLocalTime(&time);
        savedFile=SaveAfterCapture(owner,options,image,time,foreground);
        if (!savedFile.empty()) {
            RememberLocalFile(savedFile);
            NotifyCapture(owner,options.notifySave,L"Screenshot saved.");
        }
    });
    run([&] {
        lastScreenshotPath=savedFile;
        lastScreenshot=savedFile.empty() ? image : Image{};
    });
    run([&] { PinScreenshot(image,options.screenshotPin!=0); });
    if (options.screenshot[3]) run([&] { Edit(image); });
    if (options.screenshot[0]) run([&] { OpenCard(std::move(image),false,owner,{},foreground,std::move(savedFile)); });
    if (failed) MessageBoxW(owner,L"One or more after-capture actions could not finish.",L"WinShot X",MB_ICONWARNING);
}
void PresentColor(Image image, HWND owner) { OpenCard(std::move(image),true,owner); }
void WriteLocalFile(const wchar_t* path, const std::uint8_t* data, size_t size) {
    WriteFileAtomically(path, data, size);
}

namespace {
std::wstring WriteDialogImage(HWND owner,const Image& image,ImageFormat format,PCWSTR path) {
    std::wstring chosen(path);
    const auto dot=chosen.find_last_of(L'.'), slash=chosen.find_last_of(L"\\/");
    const auto suffix=ScreenshotExtension(unsigned(format));
    if (dot==chosen.npos || (slash!=chosen.npos && dot<slash)) chosen+=suffix;
    else if (_wcsicmp(chosen.c_str()+dot,suffix) &&
        !(format==ImageFormat::Jpeg && !_wcsicmp(chosen.c_str()+dot,L".jpeg"))) {
        MessageBoxW(owner,L"Choose a filename extension matching the selected image format.",L"Save capture",MB_ICONINFORMATION);
        return {};
    }
    const auto bytes=EncodeScreenshot(image,format);
    if (chosen!=path && GetFileAttributesW(chosen.c_str())!=INVALID_FILE_ATTRIBUTES &&
        MessageBoxW(owner,L"Replace the existing file?",L"Save capture",MB_YESNO|MB_DEFBUTTON2|MB_ICONQUESTION)!=IDYES)
        return {};
    return WriteFileAtomically(chosen.c_str(),bytes.data(),bytes.size()) ? chosen : std::wstring{};
}
std::wstring SaveImageDialog(HWND owner,const Image& image,bool webp,LPOFNHOOKPROC hook, std::wstring_view suggested,const NativeSettings* capture) {
    // Put the requested type first so the existing PNG and WebP commands keep their defaults.
    constexpr PCWSTR png=L"PNG image\0*.png\0JPEG image\0*.jpg;*.jpeg\0Bitmap image\0*.bmp\0Lossless WebP\0*.webp\0\0";
    constexpr PCWSTR standalone=L"PNG image\0*.png\0JPEG image\0*.jpg;*.jpeg\0Bitmap image\0*.bmp\0\0";
    constexpr ImageFormat formats[]{ImageFormat::Png,ImageFormat::Jpeg,ImageFormat::Bmp,ImageFormat::WebP};
    wchar_t path[32768]{};
    SYSTEMTIME time{};
    GetLocalTime(&time);
    const auto& options=capture ? *capture : Settings();
    const auto requested=capture ? EffectiveImageFormat(options.imageFormat) :
        webp && WebPExportAvailable() ? ImageFormat::WebP : ImageFormat::Png;
    const auto extension=ScreenshotExtension(unsigned(requested));
    const auto stem=suggested.empty() ? CaptureFilenameForSave(Settings().name,L"capture",L"",time,GetForegroundWindow()) :
        std::wstring(suggested);
    auto name=SuggestCaptureName(options.folder,stem,extension);
    if (name.ends_with(extension)) name.resize(name.size()-wcslen(extension));
    wcscpy_s(path,name.c_str());
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner=owner;
    dialog.lpstrTitle=L"Save capture";
    dialog.lpstrFilter=WebPExportAvailable() ? png : standalone;
    dialog.nFilterIndex=DWORD(std::find(std::begin(formats),std::end(formats),requested)-formats)+1;
    dialog.lpstrFile=path;
    dialog.lpstrInitialDir=options.folder.empty() ? nullptr : options.folder.c_str();
    dialog.nMaxFile=DWORD(std::size(path));
    dialog.Flags=OFN_OVERWRITEPROMPT|OFN_NOCHANGEDIR|OFN_PATHMUSTEXIST|OFN_EXPLORER;
    if (hook) { dialog.Flags|=OFN_ENABLEHOOK; dialog.lpfnHook=hook; }
    if (!GetSaveFileNameW(&dialog)) return {};
    const auto format=formats[std::clamp(dialog.nFilterIndex,1ul,4ul)-1];
    return WriteDialogImage(owner,image,format,path);

}
void SaveFlatImageDialog(HWND owner,const Image& image,bool webp,LPOFNHOOKPROC hook) {
    auto path=SaveImageDialog(owner,image,webp,hook);
    if (!path.empty()) RememberLocalFile(std::move(path));
}
}
void SaveFlatImage(HWND owner,const Image& image,bool webp,SaveDialogHook hook) {
    SaveFlatImageDialog(owner,image,webp,hook);
}

void CaptureScroll(Desktop& desktop, HWND owner, RECT area) {
#ifdef WINSHOT_USE_RUST_CORE
    const ScrollTarget target{area};
    auto first=target.Read(desktop);
    if (first.pixels.empty()) {
        MessageBoxW(owner,L"Select a rectangle inside one unobstructed scrolling pane.",L"Scrolling capture",MB_ICONINFORMATION);
        return;
    }
    ScrollSession stitcher(std::move(first));
    const auto instance = GetModuleHandleW(nullptr);
    constexpr auto name = L"WinShotX.Native.Scroll";
    const WNDCLASSW cls{0, ScrollProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        reinterpret_cast<HBRUSH>(COLOR_BTNFACE + 1), nullptr, name};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    ScrollWindow state;
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromRect(&area,MONITOR_DEFAULTTONEAREST),&monitor)) Check(E_FAIL);
    const auto work=monitor.rcWork;
    constexpr int width=584,height=182;
    const auto x=std::max(work.left,std::min(area.left,work.right-width));
    const auto y=area.bottom+height+8<=work.bottom ? area.bottom+8 : std::max(work.top,area.top-height-8);
    state.window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, name, L"Scrolling capture", WS_POPUP | WS_CAPTION | WS_SYSMENU,
        x,y,width,height,owner,nullptr,instance,&state);
    if (!state.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(state.window);
    const auto status=Control(state.window,L"STATIC",L"Choose a direction and start, or scroll manually and add a frame.",
        SS_LEFT,12,10,398,42,10);
    Control(state.window,L"STATIC",L"Auto direction",SS_LEFT,12,56,110,22,11);
    const auto selector=Control(state.window,L"COMBOBOX",L"",CBS_DROPDOWNLIST | WS_TABSTOP,128,52,130,136,6);
    for (auto label : {L"Down",L"Up",L"Right",L"Left"})
        SendMessageW(selector,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(label));
    ScrollWay way=ScrollWay::Down;
    SendMessageW(selector,CB_SETCURSEL,0,0);
    const auto start=Control(state.window,L"BUTTON",L"Start",BS_PUSHBUTTON,12,95,90,30,4);
    Control(state.window,L"BUTTON",L"Add frame",BS_PUSHBUTTON,110,95,94,30,1);
    const auto stop=Control(state.window,L"BUTTON",L"Finish",BS_PUSHBUTTON,212,95,106,30,2);
    Control(state.window,L"BUTTON",L"Cancel",BS_PUSHBUTTON,326,95,82,30,3);
    Control(state.window,L"STATIC",L"Scrolling capture preview",SS_OWNERDRAW,420,8,140,120,12);
    state.Refresh(stitcher);
    ShowWindow(state.window, SW_SHOWNOACTIVATE);
    unsigned added=1,still=0,covered=0;
    int step=1;
    bool running=false,partial=false;
    const auto unobstructed=[&](auto read) {
        RECT box{},overlap{};
        const bool hide=GetWindowRect(state.window,&box) && IntersectRect(&overlap,&box,&area);
        if (hide) ShowWindow(state.window,SW_HIDE);
        auto result=read();
        if (hide) ShowWindow(state.window,SW_SHOWNOACTIVATE);
        return result;
    };
    const auto pause=[&](PCWSTR text,bool incomplete) {
        KillTimer(state.window,1);
        running=false;
        EnableWindow(selector,TRUE);
        partial=incomplete;
        SetWindowTextW(start,L"Start");
        SetWindowTextW(stop,partial ? L"Keep partial" : L"Finish");
        SetWindowTextW(status,text);
    };
    // Retry the same operation after a short-lived tooltip. A covered read
    // must not post another wheel message and skip the unseen viewport.
    bool retryInput=false;
    const auto waitForPane=[&](bool sending) {
        if (running && ++covered<=10) {
            retryInput=sending;
            SetWindowTextW(status,L"Waiting for the pane to clear...");
            if (!SetTimer(state.window,1,100,nullptr)) Check(E_FAIL);
        } else pause(L"Pane covered or moved. Restore it and add a frame, or keep the partial capture.",true);
    };
    const auto advance=[&] {
        if (!unobstructed([&]{return target.Clear();})) {
            waitForPane(true);
            return;
        }
        retryInput=false;
        covered=0;
        if (!PostMessageW(target.pane,
                Sideways(way) ? WM_MOUSEHWHEEL : WM_MOUSEWHEEL,MAKEWPARAM(0,ScrollDelta(way,step)),
                MAKELPARAM(target.center.x,target.center.y))) {
            pause(L"Pane covered or moved. Restore it and add a frame, or keep the partial capture.",true);
            return;
        }
        if (!SetTimer(state.window,1,240,nullptr)) Check(E_FAIL);
    };
    MSG message{};
    int received{};
    while ((received = GetMessageW(&message, nullptr, 0, 0)) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
        switch (std::exchange(state.command,0)) {
        case 6: {
            const auto index=SendMessageW(selector,CB_GETCURSEL,0,0);
            if (index==CB_ERR || running) break;
            const auto selected=static_cast<ScrollWay>(index);
            if (stitcher.Locked() && Sideways(selected)!=stitcher.Horizontal()) {
                SendMessageW(selector,CB_SETCURSEL,static_cast<WPARAM>(way),0);
                SetWindowTextW(status,L"Reverse on the same axis, or start a new capture to change axes.");
            } else if (selected!=way) {
                way=selected;
                step=1;
            }
            break;
        }
        case 4:
            if (running) pause(L"Paused. Scroll manually and add a frame, or start again.",partial);
            else {
                running=true;
                EnableWindow(selector,FALSE);
                still=covered=0;
                SetWindowTextW(start,L"Pause");
                SetWindowTextW(status,L"Measuring scroll distance...");
                advance();
            }
            break;
        case 5:
            if (!running) break;
            if (retryInput) {
                KillTimer(state.window,1);
                advance();
                break;
            }
            [[fallthrough]];
        case 1: {
            KillTimer(state.window,1);
            const auto frame=unobstructed([&]{return target.Read(desktop);});
            if (frame.pixels.empty()) {
                waitForPane(false);
                break;
            }
            covered=0;
            int32_t offset{};
            const auto result=stitcher.Feed(CoreImage(frame),way,running,offset);
            if (result!=WINSHOT_OK) {
                pause(result==WINSHOT_LIMIT ? L"Capture limit reached. Keep the partial image or cancel." :
                    L"Tracking lost. Scroll back to overlap the last frame, then click Add frame.",true);
                step=1;
                break;
            }
            if (offset) {
                state.Refresh(stitcher);
                ++added;
                still=0;
                partial=false;
                SetWindowTextW(stop,L"Finish");
                SetWindowTextW(status,(std::to_wstring(added)+L" frames. Last movement: "+std::to_wstring(offset)+L" px.").c_str());
                if (!running) {
                    way=stitcher.Horizontal() ? (offset>0 ? ScrollWay::Right : ScrollWay::Left)
                                             : (offset>0 ? ScrollWay::Down : ScrollWay::Up);
                    SendMessageW(selector,CB_SETCURSEL,static_cast<WPARAM>(way),0);
                    step=1;
                } else {
                    const int length=stitcher.Horizontal() ? Width(area) : Height(area);
                    step=std::clamp(length*step/(2*abs(offset)),1,4);
                }
            } else if (!running) {
                SetWindowTextW(status,L"No movement. Scroll a little further and add a frame.");
            } else if (++still>=3) {
                pause(added>1 ? L"End reached. Finish to use the captured frames." :
                    L"No movement detected. Scroll manually and click Add frame.",partial);
            } else step=1;
            if (running) advance();
            break;
        }
        case 2: {
            struct Raster { winshot_raster value{}; ~Raster() { winshot_buffer_free(value.buffer); } } raster;
            if (stitcher.Finish(partial,&raster.value)!=WINSHOT_OK) Check(E_FAIL);
            const auto& out=raster.value;
            if (out.stride!=out.width*4ull) Check(E_FAIL);
            ShowWindow(state.window,SW_HIDE);
            FinishScreenshot(owner,{out.width,out.height,{out.buffer.data,out.buffer.data+out.buffer.len}});
            return;
        }
        case 3: return;
        }
    }
    if (received == 0) PostQuitMessage(static_cast<int>(message.wParam));
#else
    (void)desktop;
    (void)area;
    MessageBoxW(owner, L"Scrolling capture requires the WinShot core build.", L"WinShot X", MB_ICONINFORMATION);
#endif
}

void TestConfiguredExport(PCWSTR base, unsigned control) {
    const std::wstring folder=std::wstring(base)+L".export";
    if (!CreateDirectoryW(folder.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto ini=folder+L"\\settings.ini";
    const auto png=folder+L"\\capture 03.04.05.png";
    const auto collision=folder+L"\\capture 03.04.05 2.png";
    const auto bmp=folder+L"\\capture 03.04.05.bmp";
    const auto jpg=folder+L"\\capture 03.04.05.jpg";
    const auto webp=folder+L"\\capture 03.04.05.webp";
    struct Cleanup {
        const std::wstring &dir,&config,&first,&second,&third,&fourth,&fifth;
        ~Cleanup() {
            for (const auto* file : {&config,&first,&second,&third,&fourth,&fifth}) DeleteFileW(file->c_str());
            RemoveDirectoryW(dir.c_str());
        }
    } cleanup{folder,ini,png,collision,bmp,jpg,webp};
    auto settings=DefaultSettings();
    settings.folder=folder;
    settings.name=L"{KIND} {TIME}";
    const auto format=control==2 ? ImageFormat::Bmp : control==3 ? ImageFormat::Jpeg :
        control==4 ? ImageFormat::WebP : ImageFormat::Png;
    settings.imageFormat=unsigned(format);
    WriteSettingsFile(ini,settings);
    const auto reopened=ReadSettingsFile(ini);
    const SYSTEMTIME time{2026,12,0,19,3,4,5,0};
    const Image scene{2,1,{70,80,90,255,1,2,3,255}};
    const auto expected=format==ImageFormat::Bmp ? bmp : format==ImageFormat::Jpeg ? jpg :
        format==ImageFormat::WebP ? webp : png;
    const auto path=ExportScreenshot(reopened,scene,time);
    if (path!=expected || reopened.folder!=folder || reopened.name!=settings.name ||
        reopened.imageFormat!=settings.imageFormat) Check(E_FAIL);
    if (format==ImageFormat::Jpeg || format==ImageFormat::WebP) {
        Handle file(CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ,nullptr,OPEN_EXISTING,0,nullptr));
        LARGE_INTEGER size{};
        if (!file || !GetFileSizeEx(file.value,&size) || size.QuadPart<12 || size.QuadPart>65536) Check(E_FAIL);
        std::vector<BYTE> bytes(size.LowPart);
        DWORD read{};
        if (!ReadFile(file.value,bytes.data(),size.LowPart,&read,nullptr) || read!=size.LowPart) Check(E_FAIL);
        if (format==ImageFormat::Jpeg) {
            const auto decoded=DecodeLocalImage(path.c_str());
            if (bytes[0]!=0xFF || bytes[1]!=0xD8 || decoded.width!=scene.width || decoded.height!=scene.height)
                Check(E_FAIL);
        }
#ifdef WINSHOT_USE_RUST_CORE
        else {
            winshot_raster decoded{};
            if (winshot_pixels_decode(bytes.data(),bytes.size(),WINSHOT_LOSSLESS_WEBP,&decoded)!=WINSHOT_OK) Check(E_FAIL);
            CoreBuffer pixels;
            pixels.value=decoded.buffer;
            if (memcmp(bytes.data()+8,"WEBP",4) || decoded.width!=scene.width || decoded.height!=scene.height ||
                decoded.buffer.len!=scene.pixels.size() || memcmp(decoded.buffer.data,scene.pixels.data(),scene.pixels.size()))
                Check(E_FAIL);
        }
#endif
        return;
    }
    if (DecodeLocalImage(path.c_str()).pixels!=scene.pixels) Check(E_FAIL);
    if (control==2) {
        Handle file(CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ,nullptr,OPEN_EXISTING,0,nullptr));
        char magic[2]{};
        DWORD read{};
        if (!file || !ReadFile(file.value,magic,sizeof(magic),&read,nullptr) || read!=2 ||
            magic[0]!='B' || magic[1]!='M') Check(E_FAIL);
    } else {
        const Image second{2,1,{2,4,8,255,1,2,3,255}};
        if (ExportScreenshot(reopened,second,time)!=collision ||
            DecodeLocalImage(path.c_str()).pixels!=scene.pixels ||
            DecodeLocalImage(collision.c_str()).pixels!=second.pixels) Check(E_FAIL);
    }
}
#ifdef WINSHOT_USE_RUST_CORE
void TestDisplayP3() {
    struct Case { PCWSTR source; std::array<double,4> input, srgb; PCWSTR hex; };
    for (const auto& item : {
        Case{L"color(display-p3 1 0 0)",{1,0,0,1},{1,0,0,1},L"#FF0000"},
        Case{L"color(display-p3 1 0.5 0)",{1,.5,0,1},{1,.4625329111,0,1},L"#FF7600"},
        Case{L"color(display-p3 0.65 0.4 0.25)",{.65,.4,.25,1},{.6912714934,.3848132499,.2149760838,1},L"#B06237"},
        Case{L"color(display-p3 0.5 0.5 0.5)",{.5,.5,.5,1},{.5,.5,.5,1},L"#808080"}}) {
        const auto sample=ConvertP3(item.source);
        if (sample.components!=item.input || ColorRows(sample.Preview())[0]!=item.hex) Check(E_FAIL);
        for (unsigned i=0;i<3;++i) if (std::abs(sample.srgb[i]-item.srgb[i])>1e-8) Check(E_FAIL);
    }
    for (auto invalid : {L"color(srgb 1 0 0)",L"color(display-p3 .1 nan .3)",L"color(display-p3 1 .5 .2) extra"}) {
        try { ConvertP3(invalid); }
        catch (HRESULT error) { if (error==E_INVALIDARG) continue; throw; }
        Check(E_FAIL);
    }
}
#endif
void TestFilenameTemplate(PCWSTR base) {
    const SYSTEMTIME time{2026,12,0,19,14,3,22,0};
    unsigned counter=7;
    const auto name=[&](PCWSTR pattern,PCWSTR extension,PCWSTR app=L"",PCWSTR title=L"") {
        return CaptureFilename(pattern,L"capture",extension,time,&counter,app,title);
    };
    if (name(L"",L".png")!=L"WinShot 2026-12-19 at 14.03.22.png" || counter!=7 ||
        name(L"{DATE} {time} [{n}-{N}] {app} - {title}",L"jpg",L"Browser",L"Report: East/West?")!=
            L"2026-12-19 14.03.22 [7-7] Browser - Report- East-West-.jpg" || counter!=8 ||
        name(L"...  ",L"png")!=L"WinShot 2026-12-19 at 14.03.22.png" ||
        name(L"Shot-{other}",L"png")!=L"Shot-{other}.png" ||
        name(L"{app} - {title}",L"webp")!=L"Desktop - Desktop.webp" ||
        name(L"{title}",L"png",L"Viewer",(std::wstring(59,L'A')+L". tail").c_str())!=std::wstring(59,L'A')+L".png" ||
        name(L" A<>:\"/\\|?*\tB... ",L"png")!=L"A----------B.png" ||
        CaptureCollisionName(L"Shot",L".png",3,true)!=L"Shot (3).png" ||
        CaptureCollisionName(L"Shot",L"png",1,true)!=L"Shot.png") Check(E_FAIL);
    const auto folder=std::wstring(base)+L".names";
    if (!CreateDirectoryW(folder.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    static constexpr PCWSTR names[]{L"Shot 2.png",L"Shot 2 2.png",L"Shot 2 3.png",L"Shot 2 4.png",L"Shot.png",L"Shot (2).png"};
    struct Cleanup {
        const std::wstring& folder;
        ~Cleanup() { for (auto name : names) DeleteFileW((folder+L"\\"+name).c_str()); RemoveDirectoryW(folder.c_str()); }
    } cleanup{folder};
    const Image prior{1,1,{1,2,3,255}},capture{1,1,{4,5,6,255}};
    const auto png=EncodePng(prior);
    for (UINT i=0;i<3;++i) WriteLocalFile((folder+L"\\"+names[i]).c_str(),png.data(),png.size());
    if (SuggestCaptureName(folder,L"Shot",L"png")!=L"Shot.png") Check(E_FAIL);
    for (UINT i=4;i<std::size(names);++i) WriteLocalFile((folder+L"\\"+names[i]).c_str(),png.data(),png.size());
    if (SuggestCaptureName(folder,L"Shot",L".png")!=L"Shot (3).png") Check(E_FAIL);
    auto options=DefaultSettings();
    options.name=L"Shot {n}";
    options.folder=folder;
    counter=2;
    const auto saved=ExportScreenshot(options,capture,time,&counter);
    if (saved!=folder+L"\\"+names[3] || counter!=3 || DecodeLocalImage(saved.c_str()).pixels!=capture.pixels) Check(E_FAIL);
    for (UINT i=0;i<3;++i)
        if (DecodeLocalImage((folder+L"\\"+names[i]).c_str()).pixels!=prior.pixels) Check(E_FAIL);
}
void TestCaptureActions() {
    const auto rows = ColorRows({1, 1, {0, 0, 255, 255}});
    if (rows[0] != L"#FF0000" || rows[1] != L"rgb(255, 0, 0)" ||
        rows[2] != L"hsl(0, 100%, 50%)" || rows[3] != L"cmyk(0%, 100%, 100%, 0%)") Check(E_FAIL);
}
void TestCardEditing(PCWSTR base,PCWSTR recording,unsigned control) {
    const Image image{3,2,{1,0,0,255,2,0,0,255,3,0,0,255,4,0,0,255,5,0,0,255,6,0,0,255}};
    struct Windows {
        ~Windows() { while (!OpenCaptures().empty()) DestroyWindow(OpenCaptures().back()); }
    } windows;
    QuickAccess(image);
    const auto window=OpenCaptures().back();
    const auto card=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    if (control==1) {
        QuickAccess(image);
        const auto top=OpenCaptures().back();
        const auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(top,GWLP_USERDATA));
        if (state->stackCount!=2 || card->stackCount!=0 || !IsWindowVisible(top)) Check(E_FAIL);
        SendMessageW(top,WM_KEYDOWN,VK_TAB,0);
        if (!state->active || !state->hover) Check(E_FAIL);
        for (const auto scale : {75,100,150}) {
            const SIZE size{MulDiv(CardWidth,scale,100),MulDiv(CaptureHeight,scale,100)};
            const auto pixels=[&](int active,bool hover,unsigned stack) {
                return PaintCardPixels(state->graphics,state->device.Get(),state->image,false,{},active,hover,
                    false,size,false,stack);
            };
            const auto value=[&](const Image& pixels,int x,int y) {
                return pixels.pixels[(size_t(MulDiv(y,scale,100))*pixels.width+MulDiv(x,scale,100))*4];
            };
            const auto thumbnail=pixels(0,false,1);
            const auto stacked=pixels(0,false,2);
            const auto focus=pixels(state->active,true,2);
            const auto unfocused=pixels(0,true,2);
            if (thumbnail.width!=UINT(size.cx) || value(thumbnail,10,19)==value(stacked,10,19) ||
                focus.pixels==unfocused.pixels || focus.pixels==stacked.pixels) Check(E_FAIL);
        }
    } else if (control==8) {
        const auto verify=[&](std::initializer_list<BYTE> expected,UINT width) {
            if (card->image.width!=width || card->image.height!=6/width) Check(E_FAIL);
            size_t i{};
            for (const auto value : expected) {
                if (card->image.pixels[i]!=value) Check(E_FAIL);
                i+=4;
            }
        };
        card->Invoke(window,RotateRightId); verify({4,1,5,2,6,3},2);
        card->Invoke(window,RotateRightId); verify({6,5,4,3,2,1},3);
        card->Invoke(window,RotateRightId); verify({3,6,2,5,1,4},2);
        card->Invoke(window,RotateRightId); verify({1,2,3,4,5,6},3);
        card->Invoke(window,RotateLeftId); verify({3,6,2,5,1,4},2);
        card->Invoke(window,RotateRightId);
        card->Invoke(window,FlipHorizontalId); verify({3,2,1,6,5,4},3);
        card->Invoke(window,FlipVerticalId); verify({6,5,4,3,2,1},3);
    } else if (control==21) {
        Image tall{32,320,std::vector<BYTE>(32*320*4,255)};
        for (unsigned y=0;y<tall.height;++y) for (unsigned x=0;x<tall.width;++x)
            tall.pixels[(size_t(y)*tall.width+x)*4]=y<60 ? 15 : y>260 ? 240 : 130;
        QuickAccess(tall);
        const auto newest=OpenCaptures().back();
        const auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(newest,GWLP_USERDATA));
        const auto sample=[&](unsigned y) {
            const auto pixels=PaintCardPixels(state->graphics,state->device.Get(),state->image,false,{},0,false,
                false,{},state->fitPreview);
            return pixels.pixels[(size_t(y)*pixels.width+96)*4];
        };
        if (!state->fitPreview || sample(5)!=15 || sample(114)!=240) Check(E_FAIL);
        state->Invoke(newest,FitPreviewId);
        if (state->fitPreview || sample(5)!=130 || sample(114)!=130 || state->image.pixels!=tall.pixels) Check(E_FAIL);
    } else {
        const auto folder=std::wstring(base)+L".save-stack";
        if (!CreateDirectoryW(folder.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
        const auto config=folder+L"\\settings.ini";
        const auto first=folder+L"\\stack.png",second=folder+L"\\stack 2.png";
        const auto media=folder+L"\\"+std::wstring(recording).substr(std::wstring(recording).find_last_of(L"\\/")+1);
        struct Restore {
            NativeSettings previous=Settings();
            const std::wstring &folder,&config,&first,&second,&media;
            ~Restore() {
                Settings()=std::move(previous);
                for (const auto* path : {&config,&first,&second,&media}) DeleteFileW(path->c_str());
                RemoveDirectoryW(folder.c_str());
            }
        } restore{Settings(),folder,config,first,second,media};
        auto options=DefaultSettings();
        options.historyEnabled=0;
        options.name=L"stack";
        WriteSettingsFile(config,options);
        Settings()=ReadSettingsFile(config);
        auto secondImage=image;
        secondImage.pixels[0]=201;
        QuickAccess(secondImage);
        RecordingCard(secondImage,recording);
        SaveCaptureStack(folder);
        if (DecodeLocalImage(first.c_str()).pixels!=image.pixels ||
            DecodeLocalImage(second.c_str()).pixels!=secondImage.pixels ||
            InspectVideo(media.c_str()).width!=3840) Check(E_FAIL);
    }
}
void TestCardSaveAs(PCWSTR base) {
    const auto path=std::wstring(base)+L".card-save-as.bmp";
    struct Restore {
        const std::wstring& path;
        NativeSettings settings=Settings();
        ~Restore() { Settings()=std::move(settings); DeleteFileW(path.c_str()); }
    } restore{path};
    Settings().historyEnabled=0;
    static thread_local bool shown;
    const auto hook=[](HWND dialog,UINT message,WPARAM,LPARAM data)->UINT_PTR {
        if (message==WM_NOTIFY && reinterpret_cast<const NMHDR*>(data)->code==CDN_INITDONE) {
            const auto notify=reinterpret_cast<const OFNOTIFYW*>(data);
            const auto* filters=notify->lpOFN->lpstrFilter;
            bool bmp{},jpeg{};
            for (auto entry=filters;*entry;entry+=wcslen(entry)+1) {
                bmp|=wcscmp(entry,L"*.bmp")==0;
                jpeg|=wcscmp(entry,L"*.jpg;*.jpeg")==0;
            }
            shown=bmp && jpeg;
            PostMessageW(GetParent(dialog),WM_COMMAND,IDCANCEL,0);
        }
        return 0;
    };
    struct Owner {
        HWND window=CreateWindowExW(0,L"STATIC",L"",WS_POPUP,0,0,0,0,nullptr,nullptr,nullptr,nullptr);
        ~Owner() { if (window) DestroyWindow(window); }
    } owner;
    if (!owner.window) Check(E_FAIL);
    Card card;
    card.image={2,1,{10,50,180,255,20,60,140,255}};
    const auto original=card.image.pixels;
    if (WriteDialogImage(owner.window,card.image,ImageFormat::Bmp,path.c_str())!=path ||
        DecodeLocalImage(path.c_str()).pixels!=original) Check(E_FAIL);
    card.image.pixels[0]=240;
    shown=false;
    card.Invoke(owner.window,SaveAsId,hook);
    if (!shown || DecodeLocalImage(path.c_str()).pixels!=original) Check(E_FAIL);
}
void TestCardPin() {
    const Image image{3,2,std::vector<BYTE>(24,0xff)};
    QuickAccess(image);
    const auto window=OpenCaptures().back();
    auto card=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    card->Invoke(window,PinId);
    if (IsWindow(window)) Check(E_FAIL);
    TestPinnedImage(image);
}
void TestCardEditorReturn(QuickEdit mode) {
    const Image source{60,40,std::vector<BYTE>(60*40*4,255)};
    QuickAccess(source);
    if (OpenCaptures().empty()) Check(E_FAIL);
    const auto window=OpenCaptures().back();
    struct Close { HWND card,editor{}; ~Close(){ if (IsWindow(editor)) DestroyWindow(editor); DestroyWindow(card); } } close{window};
    const auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    state->Invoke(window,mode==QuickEdit::Backdrop ? BackdropId : ResizeCardId);
    close.editor=state->imageEditor;
    if (!IsWindow(close.editor) || !IsWindow(window)) Check(E_FAIL);
    TestApplyCardEditor(close.editor,mode);
    if (state->imageEditor || IsWindow(close.editor) || !IsWindow(window)) Check(E_FAIL);
    const auto& image=state->image;
    if (mode==QuickEdit::Backdrop) {
        if (image.width!=108 || image.height!=88 || image.pixels.front()==255 ||
            image.pixels[4*(size_t(24)*image.width+24)]!=255) Check(E_FAIL);
    } else if (image.width!=120 || image.height!=80 || image.pixels.front()!=255) Check(E_FAIL);
}
void TestCardFocusedKeys() {
    const Image source{36,24,std::vector<BYTE>(36*24*4,255)};
    QuickAccess(source);
    if (OpenCaptures().empty()) Check(E_FAIL);
    const auto window=OpenCaptures().back();
    const auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    struct Close {
        HWND card,editor{};
        ~Close(){ if (IsWindow(editor)) DestroyWindow(editor); if (IsWindow(card)) DestroyWindow(card); }
    } close{window};
    const auto other=CreateWindowExW(0,L"STATIC",L"",WS_POPUP,0,0,40,40,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr);
    if (!other) Check(E_FAIL);
    struct Other { HWND window; ~Other(){ DestroyWindow(window); } } cleanup{other};
    std::array<BYTE,256> prior{},ctrl{};
    Check(GetKeyboardState(prior.data()) ? S_OK : E_FAIL);
    struct Keys { const std::array<BYTE,256>& prior; ~Keys(){ SetKeyboardState(const_cast<BYTE*>(prior.data())); } } keys{prior};
    ctrl[VK_CONTROL]=128;
    Check(SetKeyboardState(ctrl.data()) ? S_OK : E_FAIL);
    SetFocus(other);
    SendMessageW(window,WM_KEYDOWN,'E',0);
    if (state->imageEditor) Check(E_FAIL);
    SetFocus(window);
    SendMessageW(window,WM_KEYDOWN,'A',0);
    if (state->imageEditor || !IsWindow(window)) Check(E_FAIL);
    SendMessageW(window,WM_KEYDOWN,'E',0);
    close.editor=state->imageEditor;
    if (!IsWindow(close.editor) || !IsWindow(window)) Check(E_FAIL);
    DestroyWindow(close.editor);
    close.editor=nullptr;
    SetFocus(window);
    SendMessageW(window,WM_KEYDOWN,'C',0);
    if (IsWindow(window) || ReadClipboardImage(other).pixels!=source.pixels) Check(E_FAIL);
}
void TestCardSave(PCWSTR base) {
    const auto folder=std::wstring(base)+L".card-save";
    const auto ini=folder+L"\\settings.ini",first=folder+L"\\fixture.bmp",second=folder+L"\\fixture 2.bmp";
    if (!CreateDirectoryW(folder.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Cleanup {
        const std::wstring &folder,&ini,&first,&second;
        NativeSettings prior=Settings();
        ~Cleanup() {
            Settings()=std::move(prior);
            for (const auto* path : {&ini,&first,&second}) DeleteFileW(path->c_str());
            RemoveDirectoryW(folder.c_str());
        }
    } cleanup{folder,ini,first,second};
    auto settings=DefaultSettings();
    settings.folder=folder;
    settings.name=L"fixture";
    settings.imageFormat=unsigned(ImageFormat::Bmp);
    settings.historyEnabled=0;
    const Image image{2,1,{1,2,3,255,4,5,6,255}}, replacement{2,1,{9,8,7,255,4,5,6,255}};
    struct Window {
        HWND value=CreateWindowExW(0,L"STATIC",L"",WS_POPUP,0,0,0,0,nullptr,nullptr,nullptr,nullptr);
        ~Window() { if (value) DestroyWindow(value); }
    } owner;
    if (!owner.value) Check(E_FAIL);
    static thread_local bool prompted;
    prompted=false;
    const auto cancel=[](HWND hook,UINT message,WPARAM,LPARAM arg)->UINT_PTR {
        if (message==WM_NOTIFY && reinterpret_cast<const NMHDR*>(arg)->code==CDN_INITDONE) {
            prompted=true;
            PostMessageW(GetParent(hook),WM_COMMAND,IDCANCEL,0);
        }
        return 0;
    };
    WriteSettingsFile(ini,settings);
    Settings()=ReadSettingsFile(ini);
    SaveCardImage(owner.value,image,cancel);
    if (!prompted || Settings().quickSaveImmediately || GetFileAttributesW(first.c_str())!=INVALID_FILE_ATTRIBUTES)
        Check(E_FAIL);
    settings.quickSaveImmediately=1;
    WriteSettingsFile(ini,settings);
    Settings()=ReadSettingsFile(ini);
    SaveCardImage(owner.value,image);
    if (!Settings().quickSaveImmediately || DecodeLocalImage(first.c_str()).pixels!=image.pixels ||
        GetFileAttributesW(second.c_str())!=INVALID_FILE_ATTRIBUTES) Check(E_FAIL);
    SaveCardImage(owner.value,replacement);
    if (DecodeLocalImage(first.c_str()).pixels!=image.pixels ||
        DecodeLocalImage(second.c_str()).pixels!=replacement.pixels) Check(E_FAIL);

    // Two cards must be usable before the save completions are pumped. Closing
    // the first must neither cancel its save nor bind its path to the next card.
    if (!DeleteFileW(first.c_str()) || !DeleteFileW(second.c_str())) Check(E_FAIL);
    Settings().playSounds=false;
    Settings().notifySave=0;
    FinishScreenshot(owner.value,image,PostCard|PostSave);
    FinishScreenshot(owner.value,replacement,PostCard|PostSave);
    if (saves.size()!=2 || !IsWindowVisible(saves.front()->card) || !IsWindowVisible(saves.back()->card)) Check(E_FAIL);
    DestroyWindow(saves.front()->card);
    const auto remaining=saves.back()->card;
    DrainScreenshotJobs(true);
    auto state=reinterpret_cast<Card*>(GetWindowLongPtrW(remaining,GWLP_USERDATA));
    const bool linked=state && state->savedFile==second && lastScreenshotPath==second;
    DestroyWindow(remaining);
    if (!linked || DecodeLocalImage(first.c_str()).pixels!=image.pixels ||
        DecodeLocalImage(second.c_str()).pixels!=replacement.pixels) Check(E_FAIL);
}
void TestCombinedCaptureWindows(PCWSTR base,PCWSTR recording,bool still) {
    const auto folder=std::wstring(base)+L".combined";
    const auto ini=folder+L"\\settings.ini",output=folder+L"\\fixture.png";
    if (!CreateDirectoryW(folder.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Restore {
        const std::wstring &folder,&ini,&output;
        NativeSettings prior=Settings();
        ~Restore() {
            Settings()=std::move(prior);
            DeleteFileW(output.c_str());
            DeleteFileW(ini.c_str());
            RemoveDirectoryW(folder.c_str());
        }
    } restore{folder,ini,output};
    auto options=DefaultSettings();
    options.folder=folder;
    options.name=L"fixture";
    options.historyEnabled=0;
    options.screenshot={true,false,true,true};
    options.screenshotPin=1;
    options.recording={true,false,true,true};
    WriteSettingsFile(ini,options);
    Settings()=ReadSettingsFile(ini);
    const Image image{2,1,{1,2,3,255,4,5,6,255}};
    if (still) { FinishScreenshot(nullptr,image); DrainScreenshotJobs(true); }
    else FinishRecording(nullptr,recording,recording);
    struct Windows {
        unsigned card{}, editor{}, pin{};
        std::array<HWND,8> handles{};
        unsigned count{};
        ~Windows() { for (const auto window : handles) if (IsWindow(window)) DestroyWindow(window); }
    } windows;
    EnumThreadWindows(GetCurrentThreadId(),[](HWND window,LPARAM context)->BOOL {
        if (!IsWindowVisible(window)) return TRUE;
        wchar_t title[100]{};
        GetWindowTextW(window,title,int(std::size(title)));
        auto& count=*reinterpret_cast<Windows*>(context);
        if (!wcscmp(title,L"Quick Access")) ++count.card;
        else if (!wcscmp(title,L"WinShot X Editor") || !wcscmp(title,L"WinShot X Video Trimmer")) ++count.editor;
        else if (!wcscmp(title,L"Pinned capture")) ++count.pin;
        else return TRUE;
        if (count.count<count.handles.size()) count.handles[count.count++]=window;
        return TRUE;
    },reinterpret_cast<LPARAM>(&windows));
    if (windows.card!=1 || windows.editor!=1 || windows.pin!=unsigned(still)) Check(E_FAIL);
    if (still) {
        TestPinnedImage(image);
        if (DecodeLocalImage(output.c_str()).pixels!=image.pixels) Check(E_FAIL);
    } else if (GetFileAttributesW(output.c_str())!=INVALID_FILE_ATTRIBUTES) Check(E_FAIL);
}
void TestPostCaptureWindows(PCWSTR base,PCWSTR recording,unsigned control) {
    const auto ini=std::wstring(base)+L".post-capture.ini";
    struct Cleanup {
        PCWSTR path;
        NativeSettings prior=Settings();
        ~Cleanup() { Settings()=std::move(prior); DeleteFileW(path); }
    } cleanup{ini.c_str()};
    const bool video=control==67 || control==73;
    const bool edit=control==71 || control==73;
    PCWSTR title=edit ? (video ? L"WinShot X Video Trimmer" : L"WinShot X Editor") : L"Quick Access";
    const Image image{4,3,std::vector<BYTE>(48,0xff)};
    for (const bool enabled : {false,true}) {
        auto settings=DefaultSettings();
        settings.historyEnabled=0;
        settings.screenshot={};
        settings.recording={false,false,true,false};
        (video ? settings.recording : settings.screenshot)[edit ? 3 : 0]=enabled;
        WriteSettingsFile(ini,settings);
        Settings()=ReadSettingsFile(ini);
        if ((video ? Settings().recording : Settings().screenshot)[edit ? 3 : 0]!=enabled) Check(E_FAIL);
        if (video) FinishRecording(nullptr,recording,recording);
        else FinishScreenshot(nullptr,image);
        struct Search { PCWSTR title; HWND window{}; } search{title};
        EnumThreadWindows(GetCurrentThreadId(),[](HWND window,LPARAM arg)->BOOL {
            auto& search=*reinterpret_cast<Search*>(arg);
            wchar_t title[64]{};
            if (GetWindowTextW(window,title,int(std::size(title))) && wcscmp(title,search.title)==0) {
                search.window=window;
                return FALSE;
            }
            return TRUE;
        },reinterpret_cast<LPARAM>(&search));
        const auto window=search.window;
        const bool visible=window && IsWindowVisible(window);
        if (window) DestroyWindow(window);
        if (visible!=enabled) Check(E_FAIL);
    }
}
int TestCaptureClipboard(PCWSTR base,PCWSTR recording,unsigned control) {
    // A window station owns its clipboard. Switch only this short-lived child
    // before it creates any windows, and never open the interactive clipboard.
    const auto original=GetProcessWindowStation();
    const auto station=CreateWindowStationW(nullptr,0,WINSTA_ALL_ACCESS,nullptr);
    if (!station || station==original || !SetProcessWindowStation(station)) return 2;
    const auto desktop=CreateDesktopW(L"Clipboard",nullptr,nullptr,0,GENERIC_ALL,nullptr);
    if (!desktop || !SetThreadDesktop(desktop)) return 3;
    if (FAILED(RoInitialize(RO_INIT_SINGLETHREADED))) return 4;
    struct Apartment { ~Apartment() { DrainScreenshotJobs(true); ReleaseUiGraphics(); RoUninitialize(); } } apartment;
    const auto owner=CreateWindowExW(0,L"STATIC",L"",WS_POPUP,0,0,0,0,nullptr,nullptr,nullptr,nullptr);
    if (!owner) return 5;
    const auto ini=std::wstring(base)+L".clipboard.ini";
    struct Cleanup {
        HWND owner;
        PCWSTR path;
        ~Cleanup() { if (IsWindow(owner)) DestroyWindow(owner); DeleteFileW(path); }
    } cleanup{owner,ini.c_str()};
    const Image image{2,1,{1,2,3,255,4,5,6,255}};
    const auto verify=[&](bool file) {
        if (!OpenClipboard(nullptr)) Check(E_FAIL);
        struct Close { ~Close() { CloseClipboard(); } } close;
        const auto data=GetClipboardData(file ? CF_HDROP : CF_DIBV5);
        if (!data) Check(E_FAIL);
        if (file) {
            const auto drop=static_cast<HDROP>(data);
            wchar_t path[32768]{};
            if (DragQueryFileW(drop,UINT_MAX,nullptr,0)!=1 ||
                !DragQueryFileW(drop,0,path,DWORD(std::size(path))) || wcscmp(path,recording)) Check(E_FAIL);
            return;
        }
        if (GlobalSize(data)<sizeof(BITMAPV5HEADER)+image.pixels.size()) Check(E_FAIL);
        const auto header=static_cast<const BITMAPV5HEADER*>(GlobalLock(data));
        if (!header) Check(E_FAIL);
        const bool valid=header->bV5Size==sizeof(*header) && header->bV5Width==2 &&
            header->bV5Height==-1 && !memcmp(header+1,image.pixels.data(),image.pixels.size());
        GlobalUnlock(data);
        if (!valid || !IsClipboardFormatAvailable(RegisterClipboardFormatW(L"PNG"))) Check(E_FAIL);
    };
    if (control==102) { TestEditorPaste(owner); return 0; }
    if (control==105) { TestMeasurementCopy(owner); return 0; }
    if (control==106) {
        const auto pixels=OcrFixture();
        Card card;
        card.image=pixels;
        auto prefs=DefaultSettings();
        for (unsigned join=0;join<2;++join) {
            prefs.ocrJoin=join;
            WriteSettingsFile(ini,prefs);
            Settings()=ReadSettingsFile(ini);
            const auto clipboard=GetClipboardSequenceNumber();
            card.Invoke(owner,OcrId);
            const auto expected=join ? L"WINSHOT NATIVE TEST READ THE SECOND LINE" :
                L"WINSHOT NATIVE TEST\nREAD THE SECOND LINE";
            if (GetClipboardSequenceNumber()==clipboard || ReadClipboardText(owner)!=expected || !IsWindow(owner)) Check(E_FAIL);
        }
        return 0;
    }
    if (control==14) {
        const Image alpha{2,1,{64,128,192,128,4,5,6,255}};
        CopyImage(owner,alpha);
        const auto sequence=GetClipboardSequenceNumber();
        const auto decoded=ReadClipboardImage(owner);
        if (decoded.pixels!=std::vector<BYTE>{32,64,96,128,4,5,6,255} ||
            GetClipboardSequenceNumber()!=sequence) Check(E_FAIL);
        CopyFileList(owner,{recording});
        verify(true);
        return 0;
    }
    if (control==13) {
        CopyText(owner,L"Plain text");
        if (!ReadClipboardImage(owner).pixels.empty()) Check(E_FAIL);
        CopyImage(owner,image);
        const auto actual=ReadClipboardImage(owner);
        if (actual.width!=image.width || actual.height!=image.height || actual.pixels!=image.pixels) Check(E_FAIL);
        return 0;
    }
    if (control==79) {
        const auto directory=std::wstring(base)+L".auto-dismiss";
        const auto output=directory+L"\\fixture.png";
        if (!CreateDirectoryW(directory.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
        struct Delete {
            const std::wstring &directory,&output;
            ~Delete() { DeleteFileW(output.c_str()); RemoveDirectoryW(directory.c_str()); }
        } remove{directory,output};
        auto options=DefaultSettings();
        options.folder=directory;
        options.name=L"fixture";
        options.historyEnabled=0;
        for (unsigned action=0;action<3;++action) {
            options.quickDismissAction=action;
            WriteSettingsFile(ini,options);
            Settings()=ReadSettingsFile(ini);
            if (Settings().quickDismissAction!=action) Check(E_FAIL);
            auto card=std::make_unique<Card>();
            card->image=image;
            card->dismissAction=Settings().quickDismissAction;
            const auto instance=CardWindowClass();
            const auto window=CreateWindowExW(0,CardClass,L"",WS_POPUP,0,0,1,1,nullptr,nullptr,instance,nullptr);
            if (!window) Check(E_FAIL);
            const auto state=card.release();
            SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(state));
            const auto sequence=GetClipboardSequenceNumber();
            state->interacting=true;
            SendMessageW(window,WM_TIMER,DismissCardTimer,0);
            if (!IsWindow(window) || GetClipboardSequenceNumber()!=sequence ||
                GetFileAttributesW(output.c_str())!=INVALID_FILE_ATTRIBUTES) Check(E_FAIL);
            state->interacting=false;
            SendMessageW(window,WM_TIMER,DismissCardTimer,0);
            if (IsWindow(window) || (GetClipboardSequenceNumber()!=sequence)!=(action==2)) Check(E_FAIL);
            if (action==2) verify(false);
            if (action==1) {
                if (DecodeLocalImage(output.c_str()).pixels!=image.pixels) Check(E_FAIL);
                DeleteFileW(output.c_str());
            } else if (GetFileAttributesW(output.c_str())!=INVALID_FILE_ATTRIBUTES) Check(E_FAIL);
        }
        return 0;
    }
    if (control==2) {
        for (const bool file : {false,true}) {
            const auto window=CreateWindowExW(0,L"STATIC",L"",WS_POPUP,0,0,0,0,nullptr,nullptr,nullptr,nullptr);
            if (!window) Check(E_FAIL);
            Card card;
            card.image=image;
            if (file) card.recording=recording;
            card.Invoke(window,CopyId);
            verify(file);
        }
        return 0;
    }
    const bool file=control==69;
    for (const bool enabled : {false,true}) {
        auto settings=DefaultSettings();
        settings.historyEnabled=0;
        settings.screenshot={false,enabled && !file,false,false};
        settings.recording={false,enabled && file,true,false};
        WriteSettingsFile(ini,settings);
        Settings()=ReadSettingsFile(ini);
        if ((file ? Settings().recording : Settings().screenshot)[1]!=enabled) return 6;
        const auto sequence=GetClipboardSequenceNumber();
        if (file) FinishRecording(owner,recording,recording);
        else FinishScreenshot(owner,image);
        if (enabled) verify(file);
        else if (GetClipboardSequenceNumber()!=sequence) return 7;
    }
    return 0;
}
void TestScreenshotSave(PCWSTR base) {
    const auto directory=std::wstring(base)+L".after-capture";
    const auto ini=directory+L"\\settings.ini", expected=directory+L"\\fixture.png";
    if (!CreateDirectoryW(directory.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Cleanup {
        const std::wstring& directory;
        PCWSTR ini, image;
        ~Cleanup() { DeleteFileW(ini); DeleteFileW(image); RemoveDirectoryW(directory.c_str()); }
    } cleanup{directory,ini.c_str(),expected.c_str()};
    const Image image{2,1,{1,2,3,255,4,5,6,255}};
    auto settings=DefaultSettings();
    settings.folder=directory;
    settings.name=L"fixture";
    for (bool enabled : {false,true}) {
        settings.screenshot[2]=enabled;
        WriteSettingsFile(ini,settings);
        const auto reopened=ReadSettingsFile(ini);
        const auto result=SaveAfterCapture(nullptr,reopened,image,{2026,12,0,20,14,32,8,0});
        if (reopened.screenshot[2]!=enabled || result!=(enabled ? expected : L"") ||
            (GetFileAttributesW(expected.c_str())!=INVALID_FILE_ATTRIBUTES)!=enabled) Check(E_FAIL);
    }
    if (DecodeLocalImage(expected.c_str()).pixels!=image.pixels) Check(E_FAIL);
}
void TestCardLayout() {
    if (CardHit({96,60},false,0)!=CopyId || CardHit({172,21},false,0)!=CloseId ||
        CardHit({412,103},true,0)!=ColorId+1 || CardHit({136,21},true,1) ||
        CardHit({136,21},true,2)!=RecentId+1) Check(E_FAIL);
    std::vector<DWORD> colors;
    for (DWORD i = 0; i < 10; ++i) AddColor(colors, i);
    AddColor(colors, 5);
    if (colors.size() != 8 || colors.front() != 5 || std::count(colors.begin(), colors.end(), DWORD(5)) != 1) Check(E_FAIL);
}
void TestCardPlacement(ID3D11Device* device, PCWSTR base, bool scale) {
    const auto path=std::wstring(base)+L".card-placement.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    const auto instance=CardWindowClass();
    struct Window { HWND handle; ~Window() { if (handle) DestroyWindow(handle); } } window{
        CreateWindowExW(WS_EX_LAYERED|WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE,CardClass,L"",WS_POPUP,
            0,0,1,1,nullptr,nullptr,instance,nullptr)};
    if (!window.handle) Check(E_FAIL);
    auto state=std::make_unique<Card>();
    state->device=device;
    state->graphics.Open(device);
    state->graphics.Text();
    state->image={1,1,{0x44,0x3A,0x08,255}};
    const auto card=state.release();
    SetWindowLongPtrW(window.handle,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(card));
    auto settings=DefaultSettings();
    constexpr RECT work{-1300,-580,-120,348};
    constexpr UINT dpi=144;
    constexpr int margin=24;
    const auto verify=[&](unsigned corner, unsigned percent, int w, int h) {
        settings.quickCorner=corner;
        settings.quickScale=percent;
        WriteSettingsFile(path,settings);
        const auto v=ReadSettingsFile(path);
        if (v.quickCorner!=corner || v.quickScale!=percent) Check(E_FAIL);
        const auto edge=corner&2 ? work.bottom-margin : work.top+margin;
        PlaceCaptureCard(window.handle,*card,CaptureCardBounds(work,dpi,v.quickCorner,int(v.quickScale),edge),dpi);
        RECT actual{};
        if (!GetWindowRect(window.handle,&actual)) Check(E_FAIL);
        const auto hit=[&](int x,int y) {
            return SendMessageW(window.handle,WM_NCHITTEST,0,MAKELPARAM(actual.left+x,actual.top+y));
        };
        if (hit(1,1)!=HTTRANSPARENT || hit(card->margin,card->margin)!=HTTRANSPARENT ||
            hit(card->margin+w/2,card->margin+h/2)!=HTCLIENT ||
            CardHit(CardClient(*card,MAKELPARAM(card->margin+w/2,card->margin+h/2)),false,0)!=CopyId) Check(E_FAIL);
        InflateRect(&actual,-card->margin,-card->margin);
        if (Width(actual)!=w || Height(actual)!=h ||
            (corner&1 ? actual.right!=work.right-margin : actual.left!=work.left+margin) ||
            (corner&2 ? actual.bottom!=work.bottom-margin : actual.top!=work.top+margin) ||
            IsWindowVisible(window.handle)) Check(E_FAIL);
    };
    if (scale) {
        verify(3,75,216,135);
        verify(3,150,432,270);
    } else for (unsigned corner=0;corner<4;++corner) verify(corner,100,288,180);
}
void TestCardDismiss(PCWSTR base, bool varyingDelay) {
    const auto path=std::wstring(base)+L".card-dismiss.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    const auto instance=CardWindowClass();
    struct Window {
        HWND handle{};
        ~Window() { if (IsWindow(handle)) DestroyWindow(handle); }
    } first, second;
    const auto start=[&](Window& window, bool enabled, unsigned seconds) {
        auto options=DefaultSettings();
        options.quickDismiss=enabled;
        options.quickDismissSeconds=seconds;
        WriteSettingsFile(path,options);
        const auto v=ReadSettingsFile(path);
        if (bool(v.quickDismiss)!=enabled || v.quickDismissSeconds!=seconds) Check(E_FAIL);
        auto state=std::make_unique<Card>();
        window.handle=CreateWindowExW(WS_EX_TOOLWINDOW,CardClass,L"",WS_POPUP,
            0,0,192,120,nullptr,nullptr,instance,nullptr);
        if (!window.handle) Check(E_FAIL);
        SetWindowLongPtrW(window.handle,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(state.release()));
        ArmCardDismiss(window.handle,v);
        return Now();
    };
    const auto fast=start(first,true,3);
    const unsigned slowSeconds=varyingDelay ? 5 : 3;
    const auto slow=start(second,varyingDelay,slowSeconds);
    const auto pump=[](HWND window) {
        MSG event{};
        if (IsWindow(window) && PeekMessageW(&event,window,WM_TIMER,WM_TIMER,PM_REMOVE))
            DispatchMessageW(&event);
    };
    while (IsWindow(first.handle) && Milliseconds(fast)<4500) {
        pump(first.handle);
        pump(second.handle);
        Sleep(10);
    }
    if (IsWindow(first.handle) || Milliseconds(fast)<2900 || !IsWindow(second.handle)) Check(E_FAIL);
    if (varyingDelay) {
        while (IsWindow(second.handle) && Milliseconds(slow)<6500) {
            pump(second.handle);
            Sleep(10);
        }
        if (IsWindow(second.handle) || Milliseconds(slow)<4900) Check(E_FAIL);
    } else {
        while (IsWindow(second.handle) && Milliseconds(slow)<3300) {
            pump(second.handle);
            Sleep(10);
        }
        if (!IsWindow(second.handle)) Check(E_FAIL);
    }
}
Image CardSample(Graphics& g, ID3D11Device* device) {
    return RenderPixels(g,device,192,120,[&] {
        g.draw->SetTransform(D2D1::Matrix3x2F::Identity());
        g.draw->Clear(D2D1::ColorF(0x083A44));
        g.Round({16,13,170,105},5,D2D1::ColorF(0xE7ECF2));
        g.Round({27,27,52,48},4,ui::Accent);
        g.Fill({61,65,150,73},D2D1::ColorF(0xC7CED8));
    });
}
Image CardVisual(ID3D11Device* device, bool color) {
    Graphics g;
    g.Open(device);
    g.Text();
    if (color) return PaintCardPixels(g,device,{1,1,{32,160,255,255}},true,
        {0xFFFFFF,0x3C83B1,0xFFA020},0,false);
    return PaintCardPixels(g,device,CardSample(g,device),false,{},0,true);
}
Image QuickAccessPlacementProof(ID3D11Device* device) {
    Graphics card, canvas;
    card.Open(device);
    card.Text();
    canvas.Open(device);
    canvas.Text();
    const auto sample=CardSample(card,device);
    const RECT left{0,0,480,320}, right{480,0,800,250}, tight{800,0,930,130};
    const std::array work{left,right,tight};
    const auto display=MonitorFromPoint({0,0},MONITOR_DEFAULTTOPRIMARY);
    POINT cursor{};
    GetCursorPos(&cursor);
    if (CardMonitor(false,nullptr,cursor)!=display ||
        CardMonitor(true,nullptr,cursor)!=MonitorFromPoint(cursor,MONITOR_DEFAULTTONEAREST)) Check(E_FAIL);
    const unsigned dpis[]{96,144,192}, corners[]{0,3,1};
    const int scales[]{85,110,140};
    return RenderPixels(canvas,device,930,320,[&] {
        canvas.draw->Clear(D2D1::ColorF(0x3E4653));
        for (unsigned i=0;i<work.size();++i) {
            const auto monitor=work[i];
            canvas.Fill(FloatBox(monitor),D2D1::ColorF(i==1 ? 0x646F7D : 0x535E6B));
            const auto margin=MulDiv(16,dpis[i],96);
            const auto edge=corners[i]&2 ? monitor.bottom-margin : monitor.top+margin;
            const auto bounds=CaptureCardBounds(monitor,dpis[i],corners[i],scales[i],edge);
            if (bounds.left<monitor.left || bounds.top<monitor.top || bounds.right>monitor.right ||
                bounds.bottom>monitor.bottom || Width(bounds)<1 || Height(bounds)<1 ||
                (i==0 && (bounds.left!=margin || Width(bounds)!=MulDiv(CardWidth,96*85,9600))) ||
                (i==1 && (bounds.right!=monitor.right-margin || bounds.bottom!=edge)) ||
                (i==2 && Width(bounds)>=MulDiv(CardWidth,192*140,9600))) Check(E_FAIL);
            const auto image=PaintCardPixels(card,device,sample,false,{},0,true,false,
                {Width(bounds),Height(bounds)});
            canvas.draw->DrawBitmap(ImageBitmap(canvas,image).Get(),FloatBox(bounds));
        }
    });
}
void ui::TestCardCorners(ID3D11Device* device, PCWSTR report) {
    Graphics g;
    g.Open(device);
    g.Text();
    const auto sample=CardSample(g,device);
    constexpr UINT dpi=144;
    const auto margin=ShadowMargin(dpi);
    for (const bool color : {false,true}) {
        const SIZE size{MulDiv(color ? ColorWidth : CardWidth,dpi,96),
            MulDiv(color ? ColorHeight : CaptureHeight,dpi,96)};
        const auto panel=CardPanel(size,color);
        const auto content=PaintCardPixels(g,device,color ? Image{1,1,{32,160,255,255}} : sample,
            color,{},0,false,false,size);
        const auto panels=std::span(&panel,1);
        const DWORD expected[]{color ? 0x1C1C1Eu : 0x083A44u};
        CheckCornerFrame(RoundFrame(content,panels,margin),panels,expected,margin,report,
            color ? L"color-picker" : L"quick-access");
    }
    const SIZE size{CardWidth,CaptureHeight};
    const auto panel=CardPanel(size,false);
    const auto panels=std::span(&panel,1);
    const DWORD expected[]{0x093039};
    const auto content=PaintCardPixels(g,device,sample,false,{},CopyId,true);
    CheckCornerFrame(RoundFrame(content,panels,ShadowMargin(96)),panels,expected,ShadowMargin(96),
        report,L"quick-access-hover");
}
}
