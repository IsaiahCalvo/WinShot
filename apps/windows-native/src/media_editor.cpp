#include "media_files.hpp"
#include "chrome.hpp"
#include <windowsx.h>
#include <commdlg.h>
#include <algorithm>
#include <climits>
#include <cwchar>
#include <cmath>

namespace ws {
namespace {
enum : UINT { Start = 1, End, Save, FramePng, Audio, PingPong, WidthInput, HeightInput, FpsInput, LoopsInput, PlayId, CancelId, GifAspect, GifScale, GifQuality };
constexpr auto MediaClass = L"WinShotX.Native.MediaEditor";
struct MediaWindow {
    std::wstring path;
    std::unique_ptr<GifFile> gif;
    VideoInfo video;
    HWND window{}, status{};
    struct ControlSlot { HWND child; int x, y, width, height; bool trailing; };
    std::vector<ControlSlot> controls;
    bool playing{};
    int trimDrag{};
    Image preview;
    int cursor{}, first{}, last{}, max{};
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
        const auto bytesPerSecond = VideoExportBitrate(w, h, fps) / 8.0 +
            (video.audio && audio ? VideoAudioBytesPerSecond : 0);
        return {seconds, uint64_t(std::ceil(seconds * bytesPerSecond))};
    }
    void UpdateStatus() {
        if (!status) return;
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
    if (image.width && image.height) {
        for (int x=bar.left+8; x+72<bar.right; x+=74)
            ui::Blit(dc,image,{x,bar.top+3,x+72,bar.bottom-3});
    }
    const auto shade=CreateSolidBrush(RGB(34,34,34));
    for (const RECT box : {RECT{bar.left,bar.top,left,bar.bottom},RECT{right,bar.top,bar.right,bar.bottom}})
        FillRect(dc,&box,shade);
    for (const RECT box : {RECT{left-3,bar.top,left+3,bar.bottom},RECT{right-3,bar.top,right+3,bar.bottom},
        RECT{cursor-1,bar.top+3,cursor+1,bar.bottom-3}}) FillRect(dc,&box,blue);
    DeleteObject(shade); DeleteObject(blue); DeleteObject(range);
}
void Layout(MediaWindow& editor) {
    RECT client{};
    GetClientRect(editor.window,&client);
    for (const auto& slot : editor.controls) {
        const auto x=slot.trailing ? client.right-slot.x : slot.x;
        MoveWindow(slot.child,x,client.bottom-slot.y,slot.width,slot.height,TRUE);
    }
}
void Export(MediaWindow& editor) {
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
        const auto selected=[&](UINT id) {
            const auto index=SendDlgItemMessageW(window,id,CB_GETCURSEL,0,0);
            return index==CB_ERR ? 0u : UINT(index);
        };
        constexpr double aspects[]{0,1,4.0/3,16.0/9,9.0/16}, scales[]{1,.75,.5,.25};
        constexpr UINT palettes[]{256,128,64,32};
        gifOutput={aspects[selected(GifAspect)],scales[selected(GifScale)],palettes[selected(GifQuality)]};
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
    dialog.Flags = OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
    file.resize(wcslen(file.c_str()));
    SetWindowTextW(editor.status, L"Exporting…");
    UpdateWindow(editor.status);
    const auto old = SetCursor(LoadCursorW(nullptr, IDC_WAIT));
    struct Cursor { HCURSOR value; ~Cursor() { SetCursor(value); } } cursor{old};
    if (editor.gif) editor.gif->Save(file.c_str(), editor.first, editor.last, fps,
        IsDlgButtonChecked(window, PingPong) == BST_CHECKED, repeats,gifOutput);
    else SaveVideo(editor.path.c_str(), file.c_str(), editor.Time(editor.first), editor.Time(editor.last), w, h, fps,
        IsDlgButtonChecked(window, Audio) == BST_CHECKED);
    RememberLocalFile(file);
    SetWindowTextW(editor.status, L"Export saved.");
}

LRESULT CALLBACK MediaProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto editor = reinterpret_cast<MediaWindow*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!editor) return DefWindowProcW(window, message, wp, lp);
    try {
        switch (message) {
        case WM_COMMAND:
            switch (LOWORD(wp)) {
            case Start: editor->SetTrim(editor->cursor, editor->last); editor->Read(); break;
            case End:
                if (editor->gif) editor->SetTrim(std::min(editor->first, editor->cursor),editor->cursor);
                else editor->SetTrim(editor->first,editor->cursor,true);
                editor->Read(); break;
            case WidthInput: case HeightInput: case FpsInput:
                if (HIWORD(wp) == EN_CHANGE) editor->UpdateStatus();
                break;
            case Audio: editor->UpdateStatus(); break;
            case Save: Export(*editor); break;
            case FramePng: SaveFlatImage(window,editor->preview); break;
            case CancelId: DestroyWindow(window); break;
            case PlayId: editor->SetPlaying(!editor->playing); break;
            }
            return 0;
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLORBTN:
        case WM_CTLCOLOREDIT:
            return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp),message==WM_CTLCOLOREDIT));
        case WM_DRAWITEM: {
            const auto& item=*reinterpret_cast<const DRAWITEMSTRUCT*>(lp);
            ui::DarkButton(item,item.CtlID==Save);
            return TRUE;
        }
        case WM_TIMER:
            if (wp==1 && editor->playing) {
                const auto next=editor->cursor>=editor->last ? editor->first :
                    std::min(editor->last,editor->cursor+(editor->gif ? 1 : 100));
                editor->Seek(next);
            }
            return 0;
        case WM_KEYDOWN: {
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
            reinterpret_cast<MINMAXINFO*>(lp)->ptMinTrackSize = {700, 480};
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            auto dc = BeginPaint(window, &paint);
            Paint(*editor, dc);
            EndPaint(window, &paint);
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
        child(L"STATIC",label,0,x,77,labelWidth,22);
        child(L"EDIT",std::to_wstring(value).c_str(),WS_TABSTOP|ES_NUMBER,x+labelWidth,80,49,24,id);
    };
    button(L"Play",16,190,62,PlayId);
    if (!editor.gif) button(L"Save frame",86,190,92,FramePng);
    button(L"Set in",editor.gif ? 86 : 186,190,58,Start);
    button(L"Set out",editor.gif ? 152 : 252,190,64,End);
    button(editor.gif ? L"Save GIF" : L"Trim & convert",128,41,112,Save,true);
    button(L"Cancel",202,41,66,CancelId,true);
    if (editor.gif) {
        number(L"FPS",16,34,12,FpsInput);
        number(L"Plays (0 = forever)",119,112,0,LoopsInput);
        child(L"BUTTON",L"Ping-pong",WS_TABSTOP|BS_AUTOCHECKBOX,318,80,100,26,PingPong);
        const auto choices=[&](UINT id,int x,int width,std::initializer_list<PCWSTR> items) {
            const auto list=child(L"COMBOBOX",L"",WS_TABSTOP|CBS_DROPDOWNLIST,x,80,width,160,id);
            for (auto item : items) SendMessageW(list,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(item));
            SendMessageW(list,CB_SETCURSEL,0,0);
        };
        choices(GifAspect,418,93,{L"Source aspect",L"1:1",L"4:3",L"16:9",L"9:16"});
        choices(GifScale,515,62,{L"100%",L"75%",L"50%",L"25%"});
        choices(GifQuality,581,94,{L"256 colors",L"128 colors",L"64 colors",L"32 colors"});
    } else {
        number(L"Width",16,40,std::min(editor.video.width,3840u)&~1u,WidthInput);
        number(L"Height",119,44,std::min(editor.video.height,2160u)&~1u,HeightInput);
        number(L"FPS",235,34,std::clamp(UINT(double(editor.video.fps)/editor.video.denominator+.5),1u,60u),FpsInput);
        const auto audio=child(L"BUTTON",L"Keep audio",WS_TABSTOP|BS_AUTOCHECKBOX,344,80,106,26,Audio);
        CheckDlgButton(editor.window,Audio,editor.video.audio ? BST_CHECKED : BST_UNCHECKED);
        EnableWindow(audio,editor.video.audio);
    }
    editor.status=child(L"STATIC",L"",SS_NOPREFIX,16,35,402,25);
    Layout(editor);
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

bool EditMediaFile(const wchar_t* path, bool standalone) {
    const auto extension = wcsrchr(path, L'.');
    if (!extension) return false;
    const auto gif = _wcsicmp(extension, L".gif") == 0;
    if (!gif && _wcsicmp(extension, L".mp4") && _wcsicmp(extension, L".mov") && _wcsicmp(extension, L".m4v"))
        return false;
    auto editor = std::make_unique<MediaWindow>();
    editor->path = path;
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
        WS_OVERLAPPEDWINDOW|WS_CLIPCHILDREN, CW_USEDEFAULT, CW_USEDEFAULT, gif ? 700 : 760, gif ? 560 : 600, nullptr, nullptr, instance, nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(window);
    editor->window = window;
    ui::DarkTitle(window);
    try { AddControls(*editor); editor->Read(); }
    catch (...) { DestroyWindow(window); throw; }
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(editor.release()));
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
