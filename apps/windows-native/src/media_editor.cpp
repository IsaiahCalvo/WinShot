#include "media_files.hpp"
#include "chrome.hpp"
#include <windowsx.h>
#include <commdlg.h>
#include <commctrl.h>
#include <algorithm>
#include <climits>
#include <cwchar>
#include <cmath>
#include <atomic>
#include <thread>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <shlwapi.h>

#pragma comment(lib, "comctl32.lib")

namespace ws {
namespace {
enum : UINT { Start = 1, End, Save, FramePng, Audio, PingPong, WidthInput, HeightInput, FpsInput, LoopsInput,
    PlayId, CancelId, GifAspect, GifScale, GifQuality, VideoQuality, AudioChannels, AudioQuality, OpenOutput, RevealOutput };
constexpr UINT ThumbnailReady=WM_APP+1, ExportTimer=2;
constexpr UINT VideoDivisors[]{12,20,8}, AudioRates[]{16000,12000,24000};
constexpr auto MediaClass = L"WinShotX.Native.MediaEditor";
constexpr PCWSTR AspectOptions[]{L"Source aspect",L"1:1",L"4:3",L"16:9",L"9:16"};
constexpr PCWSTR ScaleOptions[]{L"100%",L"75%",L"50%",L"25%"};
constexpr PCWSTR QualityOptions[]{L"256 colors",L"128 colors",L"64 colors",L"32 colors"};
constexpr int FieldHeight=28, FieldFromBottom=82;

struct MediaApartment {
    MediaApartment() { Check(CoInitializeEx(nullptr,COINIT_MULTITHREADED)); }
    ~MediaApartment() { CoUninitialize(); }
};

struct MediaPainter {
    ComPtr<ID2D1DCRenderTarget> draw;
    ComPtr<ID2D1SolidColorBrush> brush;
    ComPtr<IDWriteTextFormat> text;

    MediaPainter() {
        ComPtr<ID2D1Factory> factory;
        Check(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED,factory.GetAddressOf()));
        const auto props=D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_DEFAULT,
            D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,D2D1_ALPHA_MODE_IGNORE),96,96);
        Check(factory->CreateDCRenderTarget(&props,&draw));
        Check(draw->CreateSolidColorBrush(ui::Ink,&brush));
        Graphics fonts;
        fonts.Text();
        text=ui::Format(fonts,13);
    }
    void Begin(HDC dc, const RECT& rect) {
        Check(draw->BindDC(dc,&rect));
        draw->BeginDraw();
    }
    void Round(D2D1_RECT_F box,float radius,D2D1_COLOR_F color) {
        brush->SetColor(color);
        draw->FillRoundedRectangle({box,radius,radius},brush.Get());
    }
    void Outline(D2D1_RECT_F box,float radius,D2D1_COLOR_F color) {
        brush->SetColor(color);
        draw->DrawRoundedRectangle({box,radius,radius},brush.Get());
    }
    void Label(PCWSTR label,D2D1_RECT_F box,D2D1_COLOR_F color=ui::Ink,bool center=false) {
        text->SetTextAlignment(center ? DWRITE_TEXT_ALIGNMENT_CENTER : DWRITE_TEXT_ALIGNMENT_LEADING);
        brush->SetColor(color);
        draw->DrawTextW(label,UINT32(wcslen(label)),text.Get(),box,brush.Get(),D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }
};

struct MediaWindow {
    std::wstring path;
    std::unique_ptr<GifFile> gif;
    VideoInfo video;
    HWND window{}, status{};
    MediaPainter painter;
    struct ControlSlot { HWND child; int x, y, width, height; bool trailing; };
    std::vector<ControlSlot> controls;
    struct NumberField { int x; UINT id; };
    std::vector<NumberField> numberFields;
    std::array<unsigned,3> choices{};
    bool playing{};
    int trimDrag{};
    Image preview;
    int cursor{}, first{}, last{}, max{};
    std::array<LONGLONG,5> thumbnailTimes{};
    std::vector<Image> thumbnails;
    std::atomic_bool thumbnailsReady{};
    std::atomic<HRESULT> exportResult{E_PENDING};
    std::wstring target, output;
    MediaExported exported;
    std::jthread thumbnailWorker, exportWorker;
    LONGLONG Time(int position) const {
        if (position == max) return video.duration;
        return LONGLONG(position) * MediaSecond / 1000;
    }
    void SetTrim(int start, int end, bool moveEnd = false) {
        if (gif) {
            first = std::clamp(start, 0, max);
            last = std::clamp(end, first, max);
        } else {
            const int minimum = std::min(100, max);
            if (moveEnd) {
                last = std::clamp(end, minimum, max);
                first = std::clamp(start, 0, last - minimum);
            } else {
                first = std::clamp(start, 0, max - minimum);
                last = std::clamp(end, first + minimum, max);
            }
        }
    }
    std::pair<double, uint64_t> Estimate(UINT w, UINT h, UINT fps, bool audio) const {
        const auto seconds = (Time(last) - Time(first)) / double(MediaSecond);
        const auto bytesPerSecond = VideoExportBitrate(w,h,fps,VideoDivisors[Option(VideoQuality)]) / 8.0 +
            (video.audio && audio ? AudioRates[Option(AudioQuality)] : 0);
        return {seconds, uint64_t(std::ceil(seconds * bytesPerSecond))};
    }
    UINT Option(UINT id) const {
        const auto index=SendDlgItemMessageW(window,id,CB_GETCURSEL,0,0);
        return index>0 ? UINT(index) : 0;
    }
    void UpdateStatus() {
        if (!status || exportWorker.joinable()) return;
        wchar_t text[256]{};
        if (gif) swprintf_s(text,L"Frame %d of %d    Trim %d-%d",cursor+1,max+1,first+1,last+1);
        else {
            const auto w = GetDlgItemInt(window, WidthInput, nullptr, FALSE);
            const auto h = GetDlgItemInt(window, HeightInput, nullptr, FALSE);
            const auto fps = GetDlgItemInt(window, FpsInput, nullptr, FALSE);
            const bool valid = w >= 16 && w <= 3840 && h >= 16 && h <= 2160 &&
                !(w & 1) && !(h & 1) && fps && fps <= 60;
            if (valid) {
                const auto [seconds, bytes] = Estimate(w,h,fps,IsDlgButtonChecked(window, Audio) == BST_CHECKED);
                swprintf_s(text,L"%.3f s    Trim %.3f-%.3f s    Estimated %.2f MiB (%.3f s)",
                    Time(cursor)/double(MediaSecond),Time(first)/double(MediaSecond),Time(last)/double(MediaSecond),
                    bytes / 1048576.0, seconds);
            } else swprintf_s(text,L"%.3f s    Trim %.3f-%.3f s",
                Time(cursor)/double(MediaSecond),Time(first)/double(MediaSecond),Time(last)/double(MediaSecond));
        }
        SetWindowTextW(status, text);
    }
    void Read() {
        preview = gif ? gif->Frame(cursor) : VideoFrame(path.c_str(), Time(cursor));
        UpdateStatus();
        InvalidateRect(window, nullptr, FALSE);
    }
    UINT PlaybackDelay() const {
        return gif ? std::max(20u,gif->Delay(UINT(cursor))*10) : 100u;
    }
    void SetPlaying(bool enabled) {
        playing=enabled;
        SetWindowTextW(GetDlgItem(window,PlayId),playing ? L"Pause" : L"Play");
        if (playing) SetTimer(window,1,PlaybackDelay(),nullptr);
        else KillTimer(window,1);
    }
    void Seek(int value) {
        cursor=std::clamp(value,0,max);
        Read();
        if (playing) SetTimer(window,1,PlaybackDelay(),nullptr);
    }
};

void PaintToggle(MediaPainter& painter,HWND button,HDC dc) {
    RECT rect{};
    GetClientRect(button,&rect);
    if (!Width(rect) || !Height(rect)) return;
    painter.Begin(dc,rect);
    painter.draw->Clear(ui::Canvas);
    const bool enabled=IsWindowEnabled(button)!=FALSE;
    const auto on=SendMessageW(button,BM_GETCHECK,0,0)==BST_CHECKED;
    const auto mid=Height(rect)*.5f;
    const auto track=D2D1::RectF(1,mid-8,30,mid+8);
    painter.Round(track,8,on && enabled ? ui::Accent : ui::Chrome);
    painter.Outline(track,8,GetFocus()==button ? ui::Accent : ui::Hairline);
    const auto thumb=on ? 22.0f : 9.0f;
    painter.Round({thumb-5,mid-5,thumb+5,mid+5},5,enabled ? ui::Ink : ui::Disabled);
    wchar_t label[32]{};
    GetWindowTextW(button,label,int(std::size(label)));
    painter.Label(label,{38,0,float(rect.right),float(rect.bottom)},enabled ? ui::Ink : ui::Disabled);
    Check(painter.draw->EndDraw());
}

LRESULT CALLBACK ToggleProc(HWND button,UINT msg,WPARAM wp,LPARAM lp,UINT_PTR id,DWORD_PTR data) {
    auto& painter=*reinterpret_cast<MediaPainter*>(data);
    if (msg==WM_PAINT || msg==WM_PRINTCLIENT) {
        PAINTSTRUCT paint{};
        const auto dc=msg==WM_PAINT ? BeginPaint(button,&paint) : reinterpret_cast<HDC>(wp);
        try { PaintToggle(painter,button,dc); } catch (...) {}
        if (msg==WM_PAINT) EndPaint(button,&paint);
        return 0;
    }
    if (msg==WM_NCDESTROY) RemoveWindowSubclass(button,ToggleProc,id);
    const auto result=DefSubclassProc(button,msg,wp,lp);
    if (msg==BM_SETCHECK || msg==WM_SETFOCUS || msg==WM_KILLFOCUS || msg==WM_ENABLE)
        InvalidateRect(button,nullptr,FALSE);
    return result;
}

void PaintButton(MediaPainter& painter,const DRAWITEMSTRUCT& item) {
    const auto width=float(Width(item.rcItem)), height=float(Height(item.rcItem));
    const bool menu=item.CtlType==ODT_MENU;
    const bool dropdown=item.CtlID>=GifAspect && item.CtlID<=GifQuality;
    const bool pressed=(item.itemState&ODS_SELECTED)!=0;
    const auto box=D2D1::RectF(0,0,width,height);
    painter.Begin(item.hDC,item.rcItem);
    if (menu) {
        painter.draw->Clear(pressed ? ui::Selected : ui::Chrome);
        painter.Label(reinterpret_cast<PCWSTR>(item.itemData),{10,0,width-22,height});
        if (item.itemState&ODS_CHECKED) {
            const auto x=width-13, y=height*.5f;
            painter.brush->SetColor(ui::Accent);
            painter.draw->DrawLine({x-4,y},{x-1,y+3},painter.brush.Get(),1.4f);
            painter.draw->DrawLine({x-1,y+3},{x+4,y-3},painter.brush.Get(),1.4f);
        }
    } else {
        painter.draw->Clear(ui::Canvas);
        const auto face=D2D1::RectF(.5f,.5f,width-.5f,height-.5f);
        painter.Round(face,8,item.CtlID==Save ? (pressed ? ui::Primary : ui::Accent) :
            (pressed ? ui::Selected : dropdown ? ui::Chrome : ui::Field));
        if (dropdown || (item.itemState&ODS_FOCUS))
            painter.Outline(face,8,item.itemState&ODS_FOCUS ? ui::Accent : ui::Hairline);
        wchar_t label[100]{};
        GetWindowTextW(item.hwndItem,label,int(std::size(label)));
        painter.Label(label,dropdown ? D2D1::RectF(10,0,width-19,height) : box,ui::Ink,!dropdown);
        if (dropdown) {
            const auto x=width-13, y=height*.5f;
            painter.brush->SetColor(ui::Muted);
            painter.draw->DrawLine({x-3,y-1},{x,y+2},painter.brush.Get(),1.4f);
            painter.draw->DrawLine({x,y+2},{x+3,y-1},painter.brush.Get(),1.4f);
        }
    }
    Check(painter.draw->EndDraw());
}

void ChooseGifOption(MediaWindow& editor,UINT id) {
    const std::span<const PCWSTR> options=id==GifAspect ? std::span<const PCWSTR>(AspectOptions) :
        id==GifScale ? std::span<const PCWSTR>(ScaleOptions) : std::span<const PCWSTR>(QualityOptions);
    auto& selected=editor.choices[id-GifAspect];
    struct Menu {
        HMENU handle=CreatePopupMenu();
        HBRUSH background=CreateSolidBrush(RGB(38,38,40));
        ~Menu() { DestroyMenu(handle); DeleteObject(background); }
    } menu;
    if (!menu.handle) Check(HRESULT_FROM_WIN32(GetLastError()));
    MENUINFO info{sizeof(info),MIM_BACKGROUND};
    info.hbrBack=menu.background;
    SetMenuInfo(menu.handle,&info);
    for (UINT i=0;i<options.size();++i) {
        MENUITEMINFOW row{sizeof(row),MIIM_ID|MIIM_FTYPE|MIIM_DATA|MIIM_STRING|MIIM_STATE};
        row.wID=i+1;
        row.fType=MFT_OWNERDRAW;
        row.fState=i==selected ? MFS_CHECKED : MFS_UNCHECKED;
        row.dwItemData=ULONG_PTR(options[i]);
        row.dwTypeData=const_cast<PWSTR>(options[i]);
        if (!InsertMenuItemW(menu.handle,i,TRUE,&row)) Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    const auto button=GetDlgItem(editor.window,id);
    RECT bounds{};
    GetWindowRect(button,&bounds);
    TPMPARAMS placement{sizeof(placement),bounds};
    const auto choice=TrackPopupMenuEx(menu.handle,TPM_RETURNCMD|TPM_NOANIMATION|TPM_WORKAREA,
        bounds.left,bounds.bottom,editor.window,&placement);
    if (choice && IsWindow(button)) {
        selected=choice-1;
        SetWindowTextW(button,options[selected]);
        InvalidateRect(button,nullptr,FALSE);
    }
}

HWND Control(HWND owner, const wchar_t* kind, const wchar_t* text, DWORD style,
    int x, int y, int w, int h, UINT id = 0) {
    const auto child = CreateWindowExW(0, kind, text, WS_CHILD | WS_VISIBLE | style, x, y, w, h, owner,
        reinterpret_cast<HMENU>(UINT_PTR(id)), GetModuleHandleW(nullptr), nullptr);
    if (!child) Check(HRESULT_FROM_WIN32(GetLastError()));
    SendMessageW(child, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
    return child;
}

RECT Timeline(const RECT& client) { return {16,client.bottom-157,client.right-16,client.bottom-101}; }
int PositionX(RECT bar,int value,int limit) {
    return bar.left+8+int(double(Width(bar)-16)*value/std::max(1,limit));
}
int PositionAt(RECT bar,int x,int limit) {
    return int(double(std::clamp(x-int(bar.left)-8,0,Width(bar)-16))*limit/std::max(1,Width(bar)-16));
}
void LoadThumbnails(MediaWindow& editor) {
    for (size_t i=0; i<editor.thumbnailTimes.size(); ++i)
        editor.thumbnailTimes[i]=editor.video.duration/10*LONGLONG(2*i+1);
    editor.thumbnailWorker=std::jthread([&editor](std::stop_token stop) {
        try {
            MediaApartment apartment;
            editor.thumbnails=VideoThumbnails(editor.path.c_str(),editor.thumbnailTimes,stop);
        } catch (...) {}
        editor.thumbnailsReady.store(true);
        PostMessageW(editor.window,ThumbnailReady,0,0);
    });
}
void Paint(MediaWindow& editor,HDC dc) {
    RECT client{};
    GetClientRect(editor.window,&client);
    FillRect(dc,&client,ui::DarkBrush(dc));
    const auto bar=Timeline(client);
    RECT area{0,0,client.right,bar.top-38};
    if (Height(area)<=0) return;
    const auto stage=CreateSolidBrush(RGB(23,23,23));
    FillRect(dc,&area,stage);
    DeleteObject(stage);
    const auto& image=editor.preview;
    if (image.width && image.height) {
        const auto scale=std::min(double(Width(area))/image.width,double(Height(area))/image.height);
        const auto w=int(scale*image.width), h=int(scale*image.height);
        const auto x=(Width(area)-w)/2, y=(Height(area)-h)/2;
        SetStretchBltMode(dc,HALFTONE);
        ui::Blit(dc,image,{x,y,x+w,y+h});
    }
    const auto range=CreateSolidBrush(RGB(42,42,42));
    const auto blue=CreateSolidBrush(RGB(10,132,255));
    FillRect(dc,&bar,range);
    const int left=PositionX(bar,editor.first,editor.max), right=PositionX(bar,editor.last,editor.max);
    const int cursor=PositionX(bar,editor.cursor,editor.max);
    if (!editor.gif) {
        const auto ready=editor.thumbnailsReady.load();
        const int count=int(editor.thumbnailTimes.size());
        for (int i=0; i<count; ++i) {
            const int x=bar.left+8+i*(Width(bar)-16)/count;
            const int end=bar.left+8+(i+1)*(Width(bar)-16)/count;
            if (ready && size_t(i)<editor.thumbnails.size())
                ui::Blit(dc,editor.thumbnails[i],{x,bar.top+2,end-2,bar.bottom-19});
            wchar_t time[32]{};
            swprintf_s(time,L"%.2f s",editor.thumbnailTimes[i]/double(MediaSecond));
            RECT label{x,bar.bottom-18,end-2,bar.bottom};
            SetBkMode(dc,TRANSPARENT);
            SetTextColor(dc,RGB(242,242,244));
            DrawTextW(dc,time,-1,&label,DT_CENTER|DT_VCENTER|DT_SINGLELINE|DT_NOPREFIX);
        }
    } else if (image.width && image.height) {
        for (int x=bar.left+8; x+72<bar.right; x+=74)
            ui::Blit(dc,image,{x,bar.top+3,x+72,bar.bottom-3});
    }
    const auto shade=CreateSolidBrush(RGB(34,34,34));
    const auto shadeBottom=editor.gif ? bar.bottom : bar.bottom-19;
    for (const RECT box : {RECT{bar.left,bar.top,left,shadeBottom},RECT{right,bar.top,bar.right,shadeBottom}})
        FillRect(dc,&box,shade);
    for (const RECT box : {RECT{left-3,bar.top,left+3,bar.bottom},RECT{right-3,bar.top,right+3,bar.bottom},
        RECT{cursor-1,bar.top+3,cursor+1,bar.bottom-3}}) FillRect(dc,&box,blue);
    DeleteObject(shade); DeleteObject(blue); DeleteObject(range);
    for (const auto& field : editor.numberFields) {
        const auto top=client.bottom-FieldFromBottom;
        editor.painter.Begin(dc,{field.x,top,field.x+49,top+FieldHeight});
        editor.painter.draw->Clear(ui::Canvas);
        const auto box=D2D1::RectF(.5f,.5f,48.5f,FieldHeight-.5f);
        editor.painter.Round(box,8,ui::Chrome);
        editor.painter.Outline(box,8,GetFocus()==GetDlgItem(editor.window,int(field.id)) ?
            ui::Accent : ui::Hairline);
        Check(editor.painter.draw->EndDraw());
    }
}
void Layout(MediaWindow& editor) {
    RECT client{};
    GetClientRect(editor.window,&client);
    for (const auto& slot : editor.controls) {
        const auto x=slot.trailing ? client.right-slot.x : slot.x;
        MoveWindow(slot.child,x,client.bottom-slot.y,slot.width,slot.height,TRUE);
    }
}
bool OpenExport(HWND owner,PCWSTR path) {
    wchar_t appId[256]{};
    DWORD length=DWORD(std::size(appId));
    // Packaged file handlers can accept the shell verb without opening a window.
    // Resolve the user's default handler and activate its file contract directly.
    if (AssocQueryStringW(ASSOCF_NONE,ASSOCSTR_APPID,PathFindExtensionW(path),nullptr,appId,&length)==S_OK &&
        wcschr(appId,L'!')) {
        ComPtr<IShellItem> file;
        ComPtr<IShellItemArray> files;
        ComPtr<IApplicationActivationManager> activation;
        DWORD process{};
        if (SUCCEEDED(SHCreateItemFromParsingName(path,nullptr,IID_PPV_ARGS(&file))) &&
            SUCCEEDED(SHCreateShellItemArrayFromShellItem(file.Get(),IID_PPV_ARGS(&files))) &&
            SUCCEEDED(CoCreateInstance(CLSID_ApplicationActivationManager,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&activation))) &&
            SUCCEEDED(activation->ActivateForFile(appId,files.Get(),L"open",&process))) return true;
    }
    return INT_PTR(ShellExecuteW(owner,L"open",path,nullptr,nullptr,SW_SHOWNORMAL))>32;
}
void ExportControls(MediaWindow& editor,bool running) {
    for (const auto& slot : editor.controls) {
        const auto id=GetDlgCtrlID(slot.child);
        if (id==CancelId || id==OpenOutput || id==RevealOutput || slot.child==editor.status) continue;
        if (id==Audio && !editor.video.audio) continue;
        EnableWindow(slot.child,!running);
    }
    const bool audio=IsDlgButtonChecked(editor.window,Audio)==BST_CHECKED;
    for (const auto id : {AudioChannels,AudioQuality}) EnableWindow(GetDlgItem(editor.window,id),!running && audio);
    for (const auto id : {OpenOutput,RevealOutput}) EnableWindow(GetDlgItem(editor.window,id),!running && !editor.output.empty());
    SetDlgItemTextW(editor.window,CancelId,running ? L"Stop export" : L"Close");
}
void CompleteExport(MediaWindow& editor) {
    const auto result=editor.exportResult.load();
    if (result==E_PENDING) return;
    KillTimer(editor.window,ExportTimer);
    editor.exportWorker.join();
    if (SUCCEEDED(result)) editor.output=std::move(editor.target);
    ExportControls(editor,false);
    const auto message=SUCCEEDED(result) ? L"Export saved." :
        result==HRESULT_FROM_WIN32(ERROR_CANCELLED) ? L"Export canceled." :
        result==HRESULT_FROM_WIN32(ERROR_FILE_EXISTS) || result==HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS) ?
        L"The destination exists. Choose a new file." : L"Could not export the media.";
    SetWindowTextW(editor.status,message);
    if (SUCCEEDED(result)) {
        RememberLocalFile(editor.output);
        if (editor.exported) {
            auto frame=editor.gif ? GifFile(editor.output.c_str()).Frame(0) : VideoFrame(editor.output.c_str(),0);
            editor.exported(editor.output,std::move(frame));
        }
    }
}
void Export(MediaWindow& editor) {
    if (editor.exportWorker.joinable()) return;
    const auto window = editor.window;
    BOOL valid{};
    const auto fps = GetDlgItemInt(window, FpsInput, &valid, FALSE);
    if (!valid || !fps || fps > (editor.gif ? 100u : 60u)) {
        MessageBoxW(window, L"Enter a valid output frame rate.", L"WinShot X", MB_ICONINFORMATION);
        return;
    }
    UINT w{}, h{}, repeats{};
    GifOutput gifOutput;
    if (editor.gif) {
        repeats = GetDlgItemInt(window, LoopsInput, &valid, FALSE);
        if (!valid || repeats > USHRT_MAX || editor.first > editor.last) Check(E_INVALIDARG);
        constexpr double aspects[]{0,1,4.0/3,16.0/9,9.0/16}, scales[]{1,.75,.5,.25};
        constexpr UINT palettes[]{256,128,64,32};
        gifOutput={aspects[editor.choices[0]],scales[editor.choices[1]],palettes[editor.choices[2]]};
    } else {
        w = GetDlgItemInt(window, WidthInput, &valid, FALSE);
        if (!valid) Check(E_INVALIDARG);
        h = GetDlgItemInt(window, HeightInput, &valid, FALSE);
        if (!valid || w < 16 || h < 16 || w > 3840 || h > 2160 || (w & 1) || (h & 1) ||
            editor.first >= editor.last) {
            MessageBoxW(window, L"Choose a trim range and even dimensions from 16 × 16 through 3840 × 2160.",
                L"WinShot X", MB_ICONINFORMATION);
            return;
        }
    }
    std::wstring file(32768, L'\0');
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = window;
    dialog.lpstrFilter = editor.gif ? L"Animated GIF\0*.gif\0\0" : L"MP4 video\0*.mp4\0\0";
    dialog.lpstrDefExt = editor.gif ? L"gif" : L"mp4";
    dialog.lpstrFile = file.data();
    dialog.nMaxFile = static_cast<DWORD>(file.size());
    dialog.Flags = OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
    file.resize(wcslen(file.c_str()));
    if (GetFileAttributesW(file.c_str())!=INVALID_FILE_ATTRIBUTES) {
        SetWindowTextW(editor.status,L"The destination exists. Choose a new file.");
        return;
    }
    editor.SetPlaying(false);
    const auto first=editor.first, last=editor.last;
    const auto from=editor.Time(first), to=editor.Time(last);
    const bool pingPong=IsDlgButtonChecked(window,PingPong)==BST_CHECKED;
    const bool audio=IsDlgButtonChecked(window,Audio)==BST_CHECKED;
    const VideoOutput options{VideoDivisors[editor.Option(VideoQuality)],editor.Option(AudioChannels),
        AudioRates[editor.Option(AudioQuality)]};
    GUID token{};
    Check(CoCreateGuid(&token));
    wchar_t suffix[39]{};
    if (!StringFromGUID2(token,suffix,int(std::size(suffix)))) Check(E_FAIL);
    auto staging=file.substr(0,file.find_last_of(L"\\/")+1)+suffix+
        (editor.gif ? L".partial.gif" : L".partial.mp4");
    editor.target=std::move(file);
    editor.exportResult.store(E_PENDING);
    if (!SetTimer(window,ExportTimer,40,nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    try {
        editor.exportWorker=std::jthread([&editor,staging=std::move(staging),first,last,from,to,w,h,fps,
            pingPong,audio,repeats,gifOutput,options](std::stop_token stop) {
            HRESULT result=S_OK;
            try {
                MediaApartment apartment;
                if (editor.gif) editor.gif->Save(staging.c_str(),first,last,fps,pingPong,repeats,gifOutput,stop);
                else SaveVideo(editor.path.c_str(),staging.c_str(),from,to,w,h,fps,audio,options,stop);
                CheckMediaCancellation(stop);
                if (!MoveFileExW(staging.c_str(),editor.target.c_str(),MOVEFILE_WRITE_THROUGH))
                    Check(HRESULT_FROM_WIN32(GetLastError()));
            } catch (HRESULT error) { result=error; }
            catch (...) { result=E_FAIL; }
            if (FAILED(result)) DeleteFileW(staging.c_str());
            editor.exportResult.store(result);
        });
    } catch (...) {
        KillTimer(window,ExportTimer);
        throw;
    }
    ExportControls(editor,true);
    SetWindowTextW(editor.status,L"Exporting…");
}

LRESULT CALLBACK MediaProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto editor = reinterpret_cast<MediaWindow*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!editor) return DefWindowProcW(window, message, wp, lp);
    try {
        switch (message) {
        case ThumbnailReady: InvalidateRect(window,nullptr,FALSE); return 0;
        case WM_CLOSE:
            if (!editor->exportWorker.joinable()) break;
            editor->exportWorker.request_stop();
            SetWindowTextW(editor->status,L"Canceling export…");
            return 0;
        case WM_COMMAND:
            if (editor->exportWorker.joinable() && LOWORD(wp)!=CancelId) return 0;
            switch (LOWORD(wp)) {
            case Start: editor->SetTrim(editor->cursor, editor->last); editor->Read(); break;
            case End:
                if (editor->gif) editor->SetTrim(std::min(editor->first, editor->cursor),editor->cursor);
                else editor->SetTrim(editor->first,editor->cursor,true);
                editor->Read(); break;
            case WidthInput: case HeightInput: case FpsInput:
                if (HIWORD(wp) == EN_CHANGE) editor->UpdateStatus();
                [[fallthrough]];
            case LoopsInput:
                if (HIWORD(wp)==EN_SETFOCUS || HIWORD(wp)==EN_KILLFOCUS) InvalidateRect(window,nullptr,FALSE);
                break;
            case GifAspect: case GifScale: case GifQuality: ChooseGifOption(*editor,LOWORD(wp)); break;
            case VideoQuality: case AudioChannels: case AudioQuality:
                if (HIWORD(wp)==CBN_SELCHANGE) editor->UpdateStatus();
                break;
            case Audio: ExportControls(*editor,false); editor->UpdateStatus(); break;
            case Save: Export(*editor); break;
            case FramePng: SaveFlatImage(window,editor->preview); break;
            case CancelId: SendMessageW(window,WM_CLOSE,0,0); break;
            case PlayId: editor->SetPlaying(!editor->playing); break;
            case OpenOutput: case RevealOutput:
                if (editor->output.empty()) break;
                if (GetFileAttributesW(editor->output.c_str())==INVALID_FILE_ATTRIBUTES) {
                    SetWindowTextW(editor->status,L"The exported file is missing. Export again to create it.");
                    break;
                }
                if (LOWORD(wp)==RevealOutput) RevealLocalFile(editor->output.c_str());
                else if (!OpenExport(window,editor->output.c_str()))
                    SetWindowTextW(editor->status,L"Windows could not open the exported file.");
                break;
            }
            return 0;
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLORBTN:
            return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp)));
        case WM_CTLCOLOREDIT: {
            static const auto field=CreateSolidBrush(RGB(38,38,40));
            const auto dc=reinterpret_cast<HDC>(wp);
            SetTextColor(dc,RGB(242,242,244));
            SetBkColor(dc,RGB(38,38,40));
            return reinterpret_cast<LRESULT>(field);
        }
        case WM_MEASUREITEM: {
            auto& item=*reinterpret_cast<MEASUREITEMSTRUCT*>(lp);
            if (item.CtlType!=ODT_MENU || !item.itemData) break;
            item.itemWidth=104;
            item.itemHeight=24;
            return TRUE;
        }
        case WM_DRAWITEM: {
            const auto& item=*reinterpret_cast<const DRAWITEMSTRUCT*>(lp);
            PaintButton(editor->painter,item);
            return TRUE;
        }
        case WM_TIMER:
            if (wp==ExportTimer) { CompleteExport(*editor); return 0; }
            if (wp==1 && editor->playing) {
                const auto next=editor->cursor>=editor->last ? editor->first :
                    std::min(editor->last,editor->cursor+(editor->gif ? 1 : 100));
                editor->Seek(next);
            }
            return 0;
        case WM_KEYDOWN: {
            if (editor->exportWorker.joinable()) {
                if (wp==VK_ESCAPE) SendMessageW(window,WM_CLOSE,0,0);
                return 0;
            }
            const auto ctrl=GetKeyState(VK_CONTROL)<0, shift=GetKeyState(VK_SHIFT)<0;
            const auto step=(editor->gif ? 1 : std::max(1,int(1000.0*editor->video.denominator/editor->video.fps)))*
                (shift ? 10 : 1);
            UINT action{};
            switch (wp) {
            case VK_SPACE: action=PlayId; break;
            case VK_ESCAPE: action=CancelId; break;
            case 'I': action=Start; break;
            case 'O': action=End; break;
            case 'S': if (ctrl && editor->gif) action=Save; break;
            case 'E': if (ctrl && !editor->gif) action=shift ? FramePng : Save; break;
            case VK_LEFT: editor->Seek(editor->cursor-step); return 0;
            case VK_RIGHT: editor->Seek(editor->cursor+step); return 0;
            case VK_HOME: editor->Seek(0); return 0;
            case VK_END: editor->Seek(editor->max); return 0;
            }
            if (action) SendMessageW(window,WM_COMMAND,action,0);
            return 0;
        }
        case WM_LBUTTONDOWN: {
            if (editor->exportWorker.joinable()) return 0;
            RECT client{}; GetClientRect(window,&client);
            const auto bar=Timeline(client);
            const POINT p{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
            if (!PtInRect(&bar,p)) break;
            SetFocus(window);
            if (editor->playing) editor->SetPlaying(false);
            editor->trimDrag=3;
            if (abs(p.x-PositionX(bar,editor->first,editor->max))<=8) editor->trimDrag=1;
            else if (abs(p.x-PositionX(bar,editor->last,editor->max))<=8) editor->trimDrag=2;
            SetCapture(window);
            if (editor->trimDrag==3) {
                editor->Seek(PositionAt(bar,p.x,editor->max));
            }
            return 0;
        }
        case WM_MOUSEMOVE:
        case WM_LBUTTONUP:
            if (editor->trimDrag) {
                RECT client{}; GetClientRect(window,&client);
                const int value=PositionAt(Timeline(client),GET_X_LPARAM(lp),editor->max);
                if (editor->trimDrag==1) editor->SetTrim(editor->gif ? std::min(value,editor->last) : value,editor->last);
                else if (editor->trimDrag==2) editor->SetTrim(editor->first,value,true);
                else editor->cursor=value;
                editor->UpdateStatus();
                if (message==WM_LBUTTONUP) {
                    if (editor->trimDrag!=3) editor->cursor=std::clamp(editor->cursor,editor->first,editor->last);
                    editor->trimDrag=0; ReleaseCapture(); editor->Read();
                } else InvalidateRect(window,nullptr,FALSE);
            }
            return 0;
        case WM_CAPTURECHANGED: editor->trimDrag=0; return 0;
        case WM_SIZE: Layout(*editor); InvalidateRect(window,nullptr,FALSE); return 0;
        case WM_GETMINMAXINFO:
            reinterpret_cast<MINMAXINFO*>(lp)->ptMinTrackSize = {editor->gif ? 730 : 700, 480};
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            auto dc = BeginPaint(window, &paint);
            struct FinishPaint {
                HWND window;
                const PAINTSTRUCT& paint;
                ~FinishPaint() { EndPaint(window,&paint); }
            } finish{window,paint};
            Paint(*editor, dc);
            return 0;
        }
        case WM_NCDESTROY:
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            delete editor;
            break;
        }
    } catch (...) {
        SetWindowTextW(editor->status, L"The media action could not finish.");
        MessageBoxW(window, L"WinShot X could not finish the media action.", L"WinShot X", MB_ICONERROR);
    }
    return DefWindowProcW(window, message, wp, lp);
}

void AddControls(MediaWindow& editor) {
    const auto child=[&](PCWSTR kind,PCWSTR text,DWORD style,int x,int fromBottom,int w,int h,UINT id=0,bool right=false) {
        const auto control=Control(editor.window,kind,text,style,x,0,w,h,id);
        editor.controls.push_back({control,x,fromBottom,w,h,right});
        return control;
    };
    const auto button=[&](PCWSTR label,int x,int fromBottom,int w,UINT id,bool right=false) {
        child(L"BUTTON",label,WS_TABSTOP|BS_OWNERDRAW,x,fromBottom,w,26,id,right);
    };
    const auto number=[&](PCWSTR label,int x,int labelWidth,UINT value,UINT id) {
        const auto field=x+labelWidth;
        child(L"STATIC",label,SS_CENTERIMAGE,x,FieldFromBottom,labelWidth,FieldHeight);
        child(L"EDIT",std::to_wstring(value).c_str(),WS_TABSTOP|ES_NUMBER|ES_CENTER,
            field+6,FieldFromBottom-6,37,16,id);
        editor.numberFields.push_back({field,id});
    };
    const auto toggle=[&](PCWSTR label,int x,int width,UINT id) {
        const auto button=child(L"BUTTON",label,WS_TABSTOP|BS_AUTOCHECKBOX,x,FieldFromBottom,width,FieldHeight,id);
        if (!SetWindowSubclass(button,ToggleProc,id,reinterpret_cast<DWORD_PTR>(&editor.painter))) Check(E_FAIL);
        return button;
    };
    const auto combo=[&](int x,int width,UINT id,std::initializer_list<PCWSTR> labels) {
        const auto control=child(L"COMBOBOX",L"",WS_TABSTOP|CBS_DROPDOWNLIST|WS_VSCROLL,x,FieldFromBottom-1,width,26,id);
        for (const auto label : labels) SendMessageW(control,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(label));
        SendMessageW(control,CB_SETCURSEL,0,0);
    };
    button(L"Play",16,190,62,PlayId);
    if (!editor.gif) button(L"Save frame",86,190,92,FramePng);
    button(L"Set in",editor.gif ? 86 : 186,190,58,Start);
    button(L"Set out",editor.gif ? 152 : 252,190,64,End);
    button(editor.gif ? L"Save GIF" : L"Trim & convert",128,41,112,Save,true);
    button(L"Close",230,41,94,CancelId,true);
    button(L"Show in folder",239,190,108,RevealOutput,true);
    button(L"Open export",123,190,107,OpenOutput,true);
    if (editor.gif) {
        number(L"FPS",16,34,12,FpsInput);
        number(L"Plays (0 = forever)",116,109,0,LoopsInput);
        toggle(L"Ping-pong",291,104,PingPong);
        button(AspectOptions[0],405,FieldFromBottom-1,116,GifAspect);
        button(ScaleOptions[0],529,FieldFromBottom-1,66,GifScale);
        button(QualityOptions[0],603,FieldFromBottom-1,93,GifQuality);
    } else {
        number(L"Width",16,37,std::min(editor.video.width,3840u)&~1u,WidthInput);
        number(L"Height",110,40,std::min(editor.video.height,2160u)&~1u,HeightInput);
        number(L"FPS",207,28,std::clamp(UINT(double(editor.video.fps)/editor.video.denominator+.5),1u,60u),FpsInput);
        combo(293,92,VideoQuality,{L"H.264 Std",L"H.264 Low",L"H.264 High"});
        const auto audio=toggle(L"Keep audio",391,100,Audio);
        CheckDlgButton(editor.window,Audio,editor.video.audio ? BST_CHECKED : BST_UNCHECKED);
        EnableWindow(audio,editor.video.audio);
        combo(496,85,AudioChannels,{L"Source",L"Mono",L"Stereo"});
        combo(589,85,AudioQuality,{L"AAC 128k",L"AAC 96k",L"AAC 192k"});
    }
    editor.status=child(L"STATIC",L"",SS_NOPREFIX,16,35,421,25);
    Layout(editor);
    ExportControls(editor,false);
}
}

void TestVideoRange(bool estimate) {
    MediaWindow editor;
    editor.video = {1920, 1080, 30, 1, 9 * MediaSecond, true};
    editor.max = 9000;
    if (estimate) {
        editor.SetTrim(3000,8000);
        if (editor.Estimate(1920,1080,30,true) != std::pair{5.0,uint64_t(3320000)} ||
            editor.Estimate(1920,1080,30,false) != std::pair{5.0,uint64_t(3240000)}) Check(E_FAIL);
        editor.SetTrim(3000,5500);
        if (editor.Estimate(960,540,30,false) != std::pair{2.5,uint64_t(405000)}) Check(E_FAIL);
        return;
    }
    const auto check = [&](int start, int end) {
        if (editor.first != start || editor.last != end || editor.Time(end) > editor.video.duration) Check(E_FAIL);
    };
    editor.SetTrim(-1000,20000); check(0,9000);
    editor.SetTrim(5000,4000); check(5000,5100);
    editor.SetTrim(10000,0); check(8900,9000);
    editor.SetTrim(6000,0,true); check(0,100);
    editor.max = 50;
    editor.video.duration = MediaSecond / 20;
    editor.SetTrim(10000,0); check(0,50);
}

bool EditMediaFile(const wchar_t* path, bool standalone, MediaExported exported, HWND* opened) {
    const auto extension = wcsrchr(path, L'.');
    if (!extension) return false;
    const auto gif = _wcsicmp(extension, L".gif") == 0;
    if (!gif && _wcsicmp(extension, L".mp4") && _wcsicmp(extension, L".mov") && _wcsicmp(extension, L".m4v"))
        return false;
    auto editor = std::make_unique<MediaWindow>();
    editor->path = path;
    editor->exported=std::move(exported);
    if (gif) {
        editor->gif = std::make_unique<GifFile>(path);
        editor->max = int(editor->gif->Count()) - 1;
    } else {
        editor->video = InspectVideo(path);
        editor->max = int(std::clamp(editor->video.duration / 10000, 1LL, LONGLONG(INT_MAX)));
    }
    editor->last = editor->max;
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{0, MediaProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW),
        nullptr, nullptr, MediaClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto window = CreateWindowExW(WS_EX_CONTROLPARENT, MediaClass, gif ? L"WinShot X GIF Editor" : L"WinShot X Video Trimmer",
        WS_OVERLAPPEDWINDOW|WS_CLIPCHILDREN, CW_USEDEFAULT, CW_USEDEFAULT, gif ? 730 : 760, gif ? 560 : 600, nullptr, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(window);
    editor->window = window;
    ui::DarkTitle(window);
    try { AddControls(*editor); editor->Read(); if (!gif) LoadThumbnails(*editor); }
    catch (...) { DestroyWindow(window); throw; }
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(editor.release()));
    if (opened) *opened=window;
    RememberLocalFile(path);
    ShowWindow(window, SW_SHOW);
    if (standalone) {
        MSG message{};
        while (IsWindow(window) && GetMessageW(&message, nullptr, 0, 0) > 0) {
            if (!IsDialogMessageW(window, &message)) {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
    }
    return true;
}
void TestMediaPlayback(PCWSTR name,bool gif) {
    const std::wstring file=gif ? std::wstring(name)+L".playback.gif" : name;
    struct Cleanup { PCWSTR path; ~Cleanup(){ if (path) DeleteFileW(path); } } cleanup{gif ? file.c_str() : nullptr};
    if (gif) {
        std::array<Image,3> frames;
        for (unsigned i=0;i<frames.size();++i) {
            frames[i]={20,16,std::vector<BYTE>(20*16*4,255)};
            for (size_t p=0;p<frames[i].pixels.size();p+=4)
                for (unsigned c=0;c<3;++c) frames[i].pixels[p+c]=i==c ? 252 : 6;
        }
        SaveGifFrames(file.c_str(),3,12,[&](UINT i)->const Image& { return frames.at(i); });
    }
    if (!EditMediaFile(file.c_str(),false)) Check(E_FAIL);
    HWND window{};
    EnumThreadWindows(GetCurrentThreadId(),[](HWND hwnd,LPARAM data)->BOOL {
        wchar_t name[64]{};
        if (GetClassNameW(hwnd,name,DWORD(std::size(name))) && std::wstring_view(name)==MediaClass) {
            *reinterpret_cast<HWND*>(data)=hwnd;
            return FALSE;
        }
        return TRUE;
    },LPARAM(&window));
    if (!window) Check(E_FAIL);
    struct CloseWindow { HWND window; ~CloseWindow(){ DestroyWindow(window); } } close{window};
    const auto editor=reinterpret_cast<MediaWindow*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    const auto first=editor->preview.pixels;
    const auto delay=editor->PlaybackDelay();
    SendMessageW(window,WM_COMMAND,PlayId,0);
    if (!editor->playing) Check(E_FAIL);
    MSG msg{};
    const auto limit=GetTickCount64()+1500;
    while (GetTickCount64()<limit && !editor->cursor) {
        MsgWaitForMultipleObjects(0,nullptr,FALSE,40,QS_TIMER);
        while (PeekMessageW(&msg,window,WM_TIMER,WM_TIMER,PM_REMOVE)) DispatchMessageW(&msg);
    }
    if (!editor->cursor || editor->preview.pixels==first) Check(E_FAIL);
    if (gif) {
        const auto durations=std::array{editor->gif->Delay(0),editor->gif->Delay(1),editor->gif->Delay(2)};
        if (std::ranges::min(durations)==std::ranges::max(durations) || delay!=10*durations[0] ||
            editor->PlaybackDelay()!=10*durations[size_t(editor->cursor)]) Check(E_INVALIDARG);
    }
    SendMessageW(window,WM_COMMAND,PlayId,0);
    const auto paused=editor->cursor;
    SendMessageW(window,WM_TIMER,1,0);
    if (editor->playing || editor->cursor!=paused) Check(E_FAIL);
    RECT client{};
    GetClientRect(window,&client);
    const auto bar=Timeline(client);
    const int mid=(bar.left+bar.right)/2;
    SendMessageW(window,WM_LBUTTONDOWN,MK_LBUTTON,MAKELPARAM(mid,bar.top+15));
    SendMessageW(window,WM_LBUTTONUP,0,MAKELPARAM(mid,bar.top+15));
    const int position=PositionAt(bar,mid,editor->max);
    if (editor->cursor!=position || !position || position>=editor->max) Check(E_BOUNDS);
    const auto sought=gif ? editor->gif->Frame(position) : VideoFrame(file.c_str(),editor->Time(position));
    if (editor->preview.pixels!=sought.pixels) Check(E_FAIL);
    SendMessageW(window,WM_KEYDOWN,VK_END,0);
    if (editor->cursor!=editor->max || editor->preview.pixels==first) Check(E_FAIL);
    SendMessageW(window,WM_KEYDOWN,VK_HOME,0);
    if (editor->cursor || editor->preview.pixels!=first) Check(E_FAIL);
}
}
