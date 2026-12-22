#include "native.hpp"
#include <dwmapi.h>
#include <algorithm>

// Feedback card and self-timer badge. Both are click-through and never take focus.
// Windows can record a tray notification without showing it, so the app draws its own.
namespace ws {
namespace {
constexpr wchar_t ToastClass[]=L"WinShotX.Native.Toast";
constexpr wchar_t CountdownClass[]=L"WinShotX.Native.Countdown";
HWND toast{}, countdown{};

void Paint(HWND window,bool badge) {
    PAINTSTRUCT paint{};
    const auto dc=BeginPaint(window,&paint);
    RECT box{};
    GetClientRect(window,&box);
    const auto dpi=GetDpiForWindow(window);
    const auto brush=CreateSolidBrush(RGB(38,38,40));
    FillRect(dc,&box,brush);
    DeleteObject(brush);
    SetBkMode(dc,TRANSPARENT);
    wchar_t text[256]{};
    GetWindowTextW(window,text,int(std::size(text)));
    const auto font=[&](int size,int weight) {
        return CreateFontW(-MulDiv(size,dpi,96),0,0,0,weight,FALSE,FALSE,FALSE,DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS,CLIP_DEFAULT_PRECIS,CLEARTYPE_QUALITY,DEFAULT_PITCH,L"Segoe UI");
    };
    const auto draw=[&](PCWSTR value,RECT area,int size,int weight,COLORREF color,UINT flags) {
        const auto face=font(size,weight);
        const auto previous=SelectObject(dc,face);
        SetTextColor(dc,color);
        DrawTextW(dc,value,-1,&area,flags|DT_NOPREFIX);
        SelectObject(dc,previous);
        DeleteObject(face);
    };
    if (badge) draw(text,box,64,FW_BOLD,RGB(242,242,244),DT_CENTER|DT_VCENTER|DT_SINGLELINE);
    else {
        const int pad=MulDiv(14,dpi,96);
        const RECT bar{0,0,MulDiv(4,dpi,96),box.bottom};
        const auto accent=CreateSolidBrush(RGB(10,132,255));
        FillRect(dc,&bar,accent);
        DeleteObject(accent);
        draw(L"WinShot X",{pad,pad/2,box.right-pad,pad*2+pad/2},13,FW_SEMIBOLD,RGB(242,242,244),DT_SINGLELINE);
        draw(text,{pad,pad*2+pad/2,box.right-pad,box.bottom-pad/2},13,FW_NORMAL,RGB(200,200,202),DT_WORDBREAK);
    }
    EndPaint(window,&paint);
}
LRESULT CALLBACK FeedbackProc(HWND window,UINT message,WPARAM wp,LPARAM lp) {
    if (message==WM_PAINT) { Paint(window,window==countdown); return 0; }
    if (message==WM_NCHITTEST) return HTTRANSPARENT;
    if (message==WM_TIMER) { DestroyWindow(window); return 0; }
    if (message==WM_NCDESTROY) {
        if (window==toast) toast=nullptr;
        if (window==countdown) countdown=nullptr;
    }
    return DefWindowProcW(window,message,wp,lp);
}
HWND Create(PCWSTR type,PCWSTR text) {
    const WNDCLASSW cls{0,FeedbackProc,0,0,GetModuleHandleW(nullptr),nullptr,
        LoadCursorW(nullptr,IDC_ARROW),nullptr,nullptr,type};
    RegisterClassW(&cls);
    const auto window=CreateWindowExW(WS_EX_TOPMOST|WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE|WS_EX_LAYERED|WS_EX_TRANSPARENT,
        type,text,WS_POPUP,0,0,0,0,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr);
    return window;
}
void Show(HWND window,int x,int y,int width,int height,BYTE opacity,int corner) {
    SetLayeredWindowAttributes(window,0,opacity,LWA_ALPHA);
    SetWindowPos(window,HWND_TOPMOST,x,y,width,height,SWP_NOACTIVATE);
    if (corner) SetWindowRgn(window,CreateRoundRectRgn(0,0,width+1,height+1,corner,corner),FALSE);
    ShowWindow(window,SW_SHOWNOACTIVATE);
    InvalidateRect(window,nullptr,TRUE);
    UpdateWindow(window);
}
MONITORINFO Monitor(POINT point,UINT& dpi) {
    const auto monitor=MonitorFromPoint(point,MONITOR_DEFAULTTOPRIMARY);
    dpi=MonitorDpi(monitor);
    MONITORINFO info{sizeof(info)};
    GetMonitorInfoW(monitor,&info);
    return info;
}
}

void ShowToast(PCWSTR message) {
    if (toast) DestroyWindow(toast);
    toast=Create(ToastClass,message);
    if (!toast) return;
    POINT cursor{};
    GetCursorPos(&cursor);
    UINT dpi{};
    const auto work=Monitor(cursor,dpi).rcWork;
    const int width=MulDiv(340,dpi,96),height=MulDiv(92,dpi,96),gap=MulDiv(16,dpi,96);
    Show(toast,work.right-width-gap,work.bottom-height-gap,width,height,255,MulDiv(12,dpi,96));
    SetTimer(toast,1,4500,nullptr);
}
void CloseFeedback() {
    if (!toast && !countdown) return;
    if (toast) DestroyWindow(toast);
    if (countdown) DestroyWindow(countdown);
    // The next frame must not contain either card.
    DwmFlush();
    DwmFlush();
}
void ShowCountdown(unsigned seconds,RECT area) {
    const auto text=std::to_wstring(seconds);
    if (countdown) {
        SetWindowTextW(countdown,text.c_str());
        InvalidateRect(countdown,nullptr,TRUE);
        UpdateWindow(countdown);
        return;
    }
    countdown=Create(CountdownClass,text.c_str());
    if (!countdown) return;
    POINT center{area.left+Width(area)/2,area.top+Height(area)/2};
    if (IsRectEmpty(&area)) GetCursorPos(&center);
    UINT dpi{};
    const auto monitor=Monitor(center,dpi).rcMonitor;
    if (IsRectEmpty(&area)) center={monitor.left+Width(monitor)/2,monitor.top+Height(monitor)/2};
    const int size=MulDiv(150,dpi,96);
    Show(countdown,std::clamp(int(center.x)-size/2,int(monitor.left),int(monitor.right)-size),
        std::clamp(int(center.y)-size/2,int(monitor.top),int(monitor.bottom)-size),size,size,230,size);
}
}
