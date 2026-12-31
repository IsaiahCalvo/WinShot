#include "motion.hpp"
#include "settings.hpp"
#include "chrome.hpp"
#include <dcomp.h>
#include <dwmapi.h>
#include <windowsx.h>
#include <UIAutomationClient.h>
#include <algorithm>
#include <cmath>

namespace ws {
namespace {
constexpr wchar_t ClassName[] = L"WinShotX.Native.Selector";
struct Pane {
    HWND window{};
    RECT bounds{};
    UINT dpi{96};
    Graphics graphics;
    ComPtr<IDXGISwapChain1> swap;
    ComPtr<IDCompositionDevice> compositor;
    ComPtr<IDCompositionTarget> target;
    ComPtr<IDCompositionVisual> visual;
    ComPtr<IDCompositionEffectGroup> fade;
    ComPtr<IDWriteTextFormat> pillText;
    ComPtr<ID2D1Bitmap1> frozen;
    ComPtr<ID3D11Texture2D> frozenTexture;
    ComPtr<ID2D1Bitmap1> backing;
    ~Pane() { if (window) DestroyWindow(window); }
};
}
struct CompositionCache {
    std::vector<std::unique_ptr<Pane>> panes;
};
namespace {

RECT PixelRect(POINT a, POINT b) {
    return {std::min(a.x, b.x), std::min(a.y, b.y), std::max(a.x, b.x) + 1, std::max(a.y, b.y) + 1};
}
bool HasArea(RECT rect) { return Width(rect) > 0 && Height(rect) > 0; }
const auto Panel=ui::Canvas, Accent=ui::Accent, Border=ui::Ink;
constexpr const wchar_t* Labels[]{L"Copy", L"Edit", L"Save", L"Pin", L"OCR", L"Scroll", L"Record"};
constexpr Action Actions[]{Action::Copy, Action::Edit, Action::Save, Action::Pin, Action::Ocr,
    Action::Scroll, Action::Record};
constexpr LONG ButtonWidth = 61, ToolbarWidth = ButtonWidth * std::size(Actions);
enum Edge { Left = 1, Top = 2, Right = 4, Bottom = 8, Inside = 16 };

std::array<std::pair<POINT, int>, 8> Handles(RECT r) {
    const auto x = r.left + Width(r) / 2, y = r.top + Height(r) / 2;
    return {{{{r.left,r.top},Left|Top},{{x,r.top},Top},{{r.right,r.top},Right|Top},
        {{r.right,y},Right},{{r.right,r.bottom},Right|Bottom},{{x,r.bottom},Bottom},
        {{r.left,r.bottom},Left|Bottom},{{r.left,y},Left}}};
}
int DragTarget(RECT r, POINT point) {
    for (const auto& [p, edge] : Handles(r))
        if (abs(p.x - point.x) <= 9 && abs(p.y - point.y) <= 9) return edge;
    return PtInRect(&r, point) ? Inside : 0;
}
RECT DragRect(RECT r, RECT bounds, POINT delta, int edge) {
    if (edge == Inside) {
        OffsetRect(&r, std::clamp(delta.x, bounds.left-r.left, bounds.right-r.right),
            std::clamp(delta.y, bounds.top-r.top, bounds.bottom-r.bottom));
        return r;
    }
    if (edge & Left) r.left = std::clamp(r.left + delta.x, bounds.left, r.right - 1);
    if (edge & Right) r.right = std::clamp(r.right + delta.x, r.left + 1, bounds.right);
    if (edge & Top) r.top = std::clamp(r.top + delta.y, bounds.top, r.bottom - 1);
    if (edge & Bottom) r.bottom = std::clamp(r.bottom + delta.y, r.top + 1, bounds.bottom);
    return r;
}
// A pointer drag can cross the fixed edge, while a keyboard resize stops at one pixel.
RECT DragHandles(RECT r, RECT bounds, POINT delta, int edge) {
    if (edge == Inside) return DragRect(r, bounds, delta, edge);
    if (edge & Left) r.left = std::clamp(r.left+delta.x,bounds.left,bounds.right);
    if (edge & Right) r.right = std::clamp(r.right+delta.x,bounds.left,bounds.right);
    if (edge & Top) r.top = std::clamp(r.top+delta.y,bounds.top,bounds.bottom);
    if (edge & Bottom) r.bottom = std::clamp(r.bottom+delta.y,bounds.top,bounds.bottom);
    if (r.left > r.right) std::swap(r.left,r.right);
    if (r.top > r.bottom) std::swap(r.top,r.bottom);
    if (r.left == r.right) { if (r.right < bounds.right) ++r.right; else --r.left; }
    if (r.top == r.bottom) { if (r.bottom < bounds.bottom) ++r.bottom; else --r.top; }
    return r;
}
RECT MonitorPixels(RECT bounds,UINT dpi,D2D1_RECT_F logical) {
    const auto edge=[dpi](float value) { return LONG(std::nearbyint(double(value)*dpi/96)); };
    return {bounds.left+edge(logical.left),bounds.top+edge(logical.top),
        bounds.left+edge(logical.right),bounds.top+edge(logical.bottom)};
}
RECT Toolbar(RECT selected,const Pane& pane) {
    const auto monitor=pane.bounds;
    const auto pixel=MonitorPixels({0,0,0,0},pane.dpi,{8,10,float(ToolbarWidth),36});
    const auto margin=pixel.left, gap=pixel.top, width=pixel.right, height=pixel.bottom;
    const LONG right=std::clamp(selected.right,monitor.left+width+margin,monitor.right-margin);
    LONG top=selected.bottom+gap;
    if (top+height>monitor.bottom-margin) top=selected.top-gap-height;
    top=std::clamp(top,monitor.top+margin,monitor.bottom-margin-height);
    return {right-width,top,right,top+height};
}
int ToolbarHit(RECT bar, POINT p) {
    return PtInRect(&bar,p) ? int((p.x-bar.left)*std::size(Actions)/Width(bar)) : -1;
}

struct WindowTarget { RECT bounds; HWND window{}; std::wstring name; bool transient{}; };

std::vector<WindowTarget> EnumerateWindowTargets(RECT desktop, DWORD excludedProcess) {
    struct Scan { RECT desktop; DWORD excludedProcess; std::vector<WindowTarget> targets; };
    Scan scan{desktop,excludedProcess,{}};
    EnumWindows([](HWND window, LPARAM data) -> BOOL {
        auto& context = *reinterpret_cast<Scan*>(data);
        if (!IsWindowVisible(window) || IsIconic(window) || window == GetShellWindow()) return TRUE;
        DWORD process{};
        GetWindowThreadProcessId(window,&process);
        if (context.excludedProcess && process == context.excludedProcess) return TRUE;
        constexpr LONG_PTR clickThrough = WS_EX_TRANSPARENT | WS_EX_LAYERED;
        const auto exStyle = GetWindowLongPtrW(window,GWL_EXSTYLE);
        if ((exStyle & clickThrough) == clickThrough) return TRUE;
        BYTE alpha{};
        DWORD flags{};
        if ((exStyle & WS_EX_LAYERED) && GetLayeredWindowAttributes(window,nullptr,&alpha,&flags) &&
            (flags & LWA_ALPHA) && !alpha) return TRUE;
        DWORD cloaked{};
        if (SUCCEEDED(DwmGetWindowAttribute(window,DWMWA_CLOAKED,&cloaked,sizeof(cloaked))) && cloaked) return TRUE;

        wchar_t name[256]{};
        GetClassNameW(window,name,int(std::size(name)));
        if (!_wcsicmp(name,L"Progman") || !_wcsicmp(name,L"WorkerW") || !_wcsicmp(name,L"CEF-OSC-WIDGET"))
            return TRUE;
        wchar_t caption[std::size(L"Program Manager")+1]{};
        const int length = GetWindowTextW(window,caption,int(std::size(caption)));
        if (!wcscmp(caption,L"Program Manager")) return TRUE;

        RECT raw{}, frame{}, region{}, clipped{};
        if (!GetWindowRect(window,&raw)) return TRUE;
        if (FAILED(DwmGetWindowAttribute(window,DWMWA_EXTENDED_FRAME_BOUNDS,&frame,sizeof(frame))) ||
            !HasArea(frame)) frame = raw;
        else if (!IntersectRect(&frame,&frame,&raw)) return TRUE;
        const int shape = GetWindowRgnBox(window,&region);
        if (shape == NULLREGION) return TRUE;
        if (shape == SIMPLEREGION || shape == COMPLEXREGION) {
            OffsetRect(&region,raw.left,raw.top);
            if (!IntersectRect(&frame,&frame,&region)) return TRUE;
        }
        if (Width(frame) < 20 || Height(frame) < 16 || !IntersectRect(&clipped,&frame,&context.desktop))
            return TRUE;

        // Keep the HWND in enumeration order, including owned dialogs and flyouts.
        const bool transient = GetWindow(window,GW_OWNER) || (exStyle & (WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW)) ||
            (!length && (GetWindowLongPtrW(window,GWL_STYLE) & WS_POPUP));
        context.targets.push_back({clipped,window,{},transient});
        return TRUE;
    },reinterpret_cast<LPARAM>(&scan));
    return std::move(scan.targets);
}

// The selector covers the screen. Walk the chosen app's subtree instead of
// hit-testing the overlay, and retain the window bounds if UIA is unavailable.
RECT AccessibleBounds(const WindowTarget& target,POINT point) {
    RECT result=target.bounds;
    ComPtr<IUIAutomation> automation;
    ComPtr<IUIAutomationElement> parent;
    ComPtr<IUIAutomationTreeWalker> walker;
    if (FAILED(CoCreateInstance(__uuidof(CUIAutomation),nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&automation))) ||
        FAILED(automation->ElementFromHandle(target.window,&parent)) ||
        FAILED(automation->get_ControlViewWalker(&walker))) return result;
    for (int remaining=128;remaining>0;) {
        ComPtr<IUIAutomationElement> child;
        if (FAILED(walker->GetFirstChildElement(parent.Get(),&child))) break;
        while (child && remaining>0) {
            --remaining;
            RECT bounds{},visible{};
            if (SUCCEEDED(child->get_CurrentBoundingRectangle(&bounds)) && PtInRect(&bounds,point) &&
                IntersectRect(&visible,&bounds,&result)) {
                result=visible;
                parent=child;
                break;
            }
            ComPtr<IUIAutomationElement> sibling;
            if (FAILED(walker->GetNextSiblingElement(child.Get(),&sibling))) return result;
            child=std::move(sibling);
        }
        if (!child) break;
    }
    return result;
}

D2D1_RECT_F Local(RECT r,const Pane& pane) {
    return {float(r.left-pane.bounds.left),float(r.top-pane.bounds.top),
        float(r.right-pane.bounds.left),float(r.bottom-pane.bounds.top)};
}
float Px(float value,float scale) { return std::max(1.f,std::nearbyint(value*scale)); }
D2D1_RECT_F Inset(D2D1_RECT_F rect,float n) {
    return {rect.left+n,rect.top+n,rect.right-n,rect.bottom-n};
}
void Outline(Graphics& g,D2D1_RECT_F rect,float radius,D2D1_COLOR_F color,float weight=1) {
    g.brush->SetColor(color);
    if (radius>0) g.draw->DrawRoundedRectangle({rect,radius,radius},g.brush.Get(),weight);
    else g.draw->DrawRectangle(rect,g.brush.Get(),weight);
}
IDWriteTextFormat* PillFormat(Pane& pane) {
    if (!pane.pillText) pane.pillText=ui::Format(pane.graphics,12*pane.dpi/96.f,true);
    return pane.pillText.Get();
}
D2D1_SIZE_F PillSize(Pane& pane,std::wstring_view text) {
    const float scale=pane.dpi/96.f;
    ComPtr<IDWriteTextLayout> layout;
    Check(pane.graphics.text->CreateTextLayout(text.data(),UINT(text.size()),PillFormat(pane),
        16384.f,256.f,&layout));
    DWRITE_TEXT_METRICS metrics{};
    Check(layout->GetMetrics(&metrics));
    return {std::ceil(metrics.widthIncludingTrailingWhitespace)+Px(16,scale),
        std::ceil(metrics.height)+Px(8,scale)};
}
float Place(float start,float extent,float available) {
    return std::clamp(start,0.f,std::max(0.f,available-extent));
}
void Pill(Pane& pane,std::wstring_view text,float x,float y,float opacity=1) {
    auto& g=pane.graphics;
    const float scale=pane.dpi/96.f;
    const auto size=PillSize(pane,text);
    x=Place(x,size.width,float(Width(pane.bounds)));
    y=Place(y,size.height,float(Height(pane.bounds)));
    const D2D1_RECT_F rect{x,y,x+size.width,y+size.height};
    g.Round(rect,Px(6,scale),ui::Color(0x1C1C1E,opacity*235/255));
    ui::Text(g,text,rect,PillFormat(pane),ui::Color(0xF2F2F4,opacity));
}
constexpr PCWSTR AdjustLabels[]{L"Pad edges",L"Cancel",L"Done",L"W 00000",L"H 00000",L"Ratio 16:9"};
struct AdjustBar { RECT bounds{}; std::array<RECT,std::size(AdjustLabels)> buttons{}; };
AdjustBar RegionBar(RECT selected,Pane& pane) {
    const auto monitor=pane.bounds;
    const float scale=pane.dpi/96.f;
    const LONG pad=LONG(Px(6,scale)),gap=LONG(Px(8,scale)),height=LONG(Px(30,scale)),margin=8;
    std::array<LONG,std::size(AdjustLabels)> sizes{};
    for (size_t i=0;i<sizes.size();++i)
        sizes[i]=LONG(PillSize(pane,AdjustLabels[i]).width+Px(12,scale));
    sizes[2]=std::max(sizes[1],sizes[2]);
    LONG width=2*pad-gap;
    for (const auto size : sizes) width+=size+gap;
    const auto totalH=height+2*pad;
    if (Width(monitor)<width+2*margin || Height(monitor)<totalH+2*margin) return {};
    const auto left=std::clamp(selected.left+(Width(selected)-width)/2,monitor.left+margin,monitor.right-width-margin);
    auto top=selected.bottom+8;
    if (top+totalH>monitor.bottom-margin)
        top=selected.top-totalH-8>=monitor.top+margin ? selected.top-totalH-8 : selected.bottom-totalH-8;
    top=std::clamp(top,monitor.top+margin,monitor.bottom-totalH-margin);
    AdjustBar bar{{left,top,left+width,top+totalH}};
    auto x=left+pad;
    for (size_t i=0;i<sizes.size();++i) {
        bar.buttons[i]={x,top+pad,x+sizes[i],top+pad+height};
        x+=sizes[i]+gap;
    }
    return bar;
}
std::pair<RECT,RECT> CombinedBar(RECT last,const Pane& pane) {
    const float scale=pane.dpi/96.f;
    const LONG w=std::min<LONG>(LONG(Px(570,scale)),Width(pane.bounds)-16);
    const LONG h=LONG(Px(42,scale)),gap=LONG(Px(20,scale));
    if (w<=LONG(Px(86,scale)) || Height(pane.bounds)<h+gap) return {};
    const LONG x=pane.bounds.left+(Width(pane.bounds)-w)/2;
    LONG y=pane.bounds.bottom-h-gap;
    RECT bar{x,y,x+w,y+h}, overlap{};
    if (IntersectRect(&overlap,&bar,&last) && last.top>pane.bounds.top+h+gap) {
        y=pane.bounds.top+gap;
        bar={x,y,x+w,y+h};
    }
    const LONG pad=LONG(Px(6,scale));
    return {bar,{bar.right-pad-LONG(Px(80,scale)),y+pad,bar.right-pad,y+h-pad}};
}
std::wstring AppName(HWND window) {
    DWORD pid{};
    GetWindowThreadProcessId(window,&pid);
    Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,FALSE,pid));
    wchar_t path[4096]{};
    DWORD length=DWORD(std::size(path));
    if (process && QueryFullProcessImageNameW(process.value,0,path,&length)) {
        DWORD ignored{};
        const auto size=GetFileVersionInfoSizeW(path,&ignored);
        std::vector<BYTE> version(size);
        if (size && GetFileVersionInfoW(path,0,size,version.data())) {
            struct Translation { WORD language,codepage; };
            void* data{};
            UINT bytes{};
            if (VerQueryValueW(version.data(),L"\\VarFileInfo\\Translation",&data,&bytes)) {
                const auto languages=static_cast<const Translation*>(data);
                for (size_t i=0;i<bytes/sizeof(Translation);++i) {
                    wchar_t key[64]{};
                    swprintf_s(key,L"\\StringFileInfo\\%04x%04x\\FileDescription",
                        unsigned(languages[i].language),unsigned(languages[i].codepage));
                    void* description{};
                    UINT characters{};
                    if (VerQueryValueW(version.data(),key,&description,&characters) && characters>1) {
                        std::wstring name(static_cast<PCWSTR>(description),characters-1);
                        const auto first=name.find_first_not_of(L" \t\r\n");
                        if (first!=name.npos) return name.substr(first,name.find_last_not_of(L" \t\r\n")-first+1);
                    }
                }
            }
        }
        const auto slash=wcsrchr(path,L'\\');
        std::wstring name=slash ? slash+1 : path;
        if (const auto dot=name.rfind(L'.'); dot!=name.npos) name.resize(dot);
        if (!name.empty()) return name;
    }
    wchar_t title[256]{};
    GetWindowTextW(window,title,int(std::size(title)));
    return title;
}
struct Lens { D2D1_RECT_F box, source; float cell, radius, targetX, targetY; };
Lens LoupeLayout(const Pane& pane,RECT desktop,POINT point) {
    const float scale=pane.dpi/96.f, cell=Px(8,scale), edge=15*cell;
    const float w=float(Width(pane.bounds)),h=float(Height(pane.bounds));
    const float x=float(point.x-pane.bounds.left),y=float(point.y-pane.bounds.top);
    float left=x+Px(24,scale),top=y+Px(52,scale);
    if (left+edge>w) left=x-Px(24,scale)-edge;
    if (top+edge+Px(58,scale)>h) top=y-Px(56,scale)-edge;
    left=Place(left,edge,w);
    top=Place(top,edge,h);
    const auto sx=std::clamp(point.x-7,desktop.left,std::max(desktop.left,desktop.right-15));
    const auto sy=std::clamp(point.y-7,desktop.top,std::max(desktop.top,desktop.bottom-15));
    return {{left,top,left+edge,top+edge},{float(sx),float(sy),float(sx+15),float(sy+15)},cell,
        std::clamp(std::nearbyint(edge*.075f),6.f,14.f),left+(point.x-sx)*cell,top+(point.y-sy)*cell};
}
void DrawLiveColorLoupe(Pane& pane,POINT point,std::wstring_view hex) {
    auto& g=pane.graphics;
    const float w=float(Width(pane.bounds)),h=float(Height(pane.bounds));
    if (w<156 || h<220) return;
    const float x=float(point.x-pane.bounds.left),y=float(point.y-pane.bounds.top);
    const float left=std::clamp(x+144<w ? x+24 : x-144,6.f,w-126);
    const float top=std::clamp(y+230<h ? y+52 : y-178,6.f,h-153);
    const float sx=std::clamp(x-7,0.f,w-15),sy=std::clamp(y-7,0.f,h-15);
    const D2D1_RECT_F box{left,top,left+120,top+120},source{sx,sy,sx+15,sy+15};
    g.Round({left-2,top-2,left+122,top+148},9,Panel);
    g.draw->DrawBitmap(pane.frozen.Get(),box,1,D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR,&source);
    g.brush->SetColor(ui::Color(0,.25f));
    for (int i=1;i<15;++i) {
        const float step=8.f*i;
        g.draw->DrawLine({left+step,top},{left+step,top+120},g.brush.Get());
        g.draw->DrawLine({left,top+step},{left+120,top+step},g.brush.Get());
    }
    const float cellX=left+(x-sx)*8,cellY=top+(y-sy)*8;
    Outline(g,{cellX,cellY,cellX+8,cellY+8},0,Accent);
    Outline(g,box,8,Border);
    if (hex.size()==7) {
        const std::wstring rgb(hex.substr(1));
        const D2D1_RECT_F swatch{left+8,top+127,left+23,top+142};
        g.Fill(swatch,D2D1::ColorF(UINT32(wcstoul(rgb.c_str(),nullptr,16))));
        Outline(g,swatch,1,Border);
    }
    g.Label(hex,{left+30,top+120,left+117,top+146});
}
void DrawLoupe(Pane& pane,const Lens& lens,ID2D1Bitmap1* stitched,
    std::wstring_view hex,std::wstring_view readout) {
    auto& g=pane.graphics;
    const auto [box,source,cell,radius,tx,ty]=lens;
    const float scale=pane.dpi/96.f;
    for (int i=5;i>=1;--i) {
        const float ring=Px(float(i),scale), drop=Px(1,scale);
        auto shadow=Inset(box,-ring);
        shadow.top+=drop;
        shadow.bottom+=drop;
        Outline(g,shadow,radius+ring,ui::Color(0,(14-2*i)/255.f),2*scale);
    }
    ComPtr<ID2D1Factory> factory;
    g.draw->GetFactory(&factory);
    ComPtr<ID2D1RoundedRectangleGeometry> clip;
    Check(factory->CreateRoundedRectangleGeometry({box,radius,radius},&clip));
    g.draw->PushLayer(D2D1::LayerParameters1(box,clip.Get()),nullptr);
    g.Fill(box,Panel);
    const RECT sample{LONG(source.left),LONG(source.top),LONG(source.right),LONG(source.bottom)};
    const auto tile=[&](const Pane& from) {
        RECT part{};
        if (!IntersectRect(&part,&sample,&from.bounds)) return;
        const auto src=Local(part,from);
        const D2D1_RECT_F dest{box.left+(part.left-source.left)*cell,box.top+(part.top-source.top)*cell,
            box.left+(part.right-source.left)*cell,box.top+(part.bottom-source.top)*cell};
        g.draw->DrawBitmap(from.frozen.Get(),dest,1,D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR,&src);
    };
    if (stitched) g.draw->DrawBitmap(stitched,box,1,D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
    else tile(pane);
    g.brush->SetColor(ui::Color(0,28.f/255));
    for (int i=1;i<15;++i) {
        const float step=cell*i+.5f;
        g.draw->DrawLine({box.left+step,box.top},{box.left+step,box.bottom},g.brush.Get());
        g.draw->DrawLine({box.left,box.top+step},{box.right,box.top+step},g.brush.Get());
    }
    const float cx=tx+cell/2,cy=ty+cell/2, thickness=std::max(2.f,cell*.5f);
    g.brush->SetColor(ui::Color(0x45454A,150.f/255));
    if (cy-cell>box.top) g.draw->DrawLine({cx,box.top},{cx,cy-cell},g.brush.Get(),thickness);
    if (cy+cell<box.bottom) g.draw->DrawLine({cx,cy+cell},{cx,box.bottom},g.brush.Get(),thickness);
    if (cx-cell>box.left) g.draw->DrawLine({box.left,cy},{cx-cell,cy},g.brush.Get(),thickness);
    if (cx+cell<box.right) g.draw->DrawLine({cx+cell,cy},{box.right,cy},g.brush.Get(),thickness);
    Outline(g,{tx,ty,tx+cell,ty+cell},0,ui::Color(0x0A84FF,235.f/255),1.5f*scale);
    g.draw->PopLayer();
    Outline(g,box,radius,ui::Color(0x1C1C1E,190.f/255),1.5f*scale);
    const auto inner=Px(1,scale);
    Outline(g,Inset(box,inner),std::max(2.f,radius-inner),ui::Color(0xFFFFFF,60.f/255),scale);
    const float w=float(Width(pane.bounds)),h=float(Height(pane.bounds));
    const float labelW=std::min(w,Px(119,scale)),labelH=std::min(h,Px(52,scale));
    const float gap=Px(6,scale),left=Place(box.left,labelW,w);
    const float below=box.bottom+gap;
    const float top=Place(below+labelH<=h ? below : box.top-gap-labelH,labelH,h);
    const auto label=D2D1::RectF(left,top,left+labelW-1,top+labelH-1);
    const auto border=ui::Color(0x45454A);
    g.Round(label,Px(8,scale),Panel);
    Outline(g,Inset(label,.5f),Px(8,scale),border);
    const float size=Px(22,scale),pad=Px(6,scale),row=top+Px(19,scale);
    const float swatchY=std::nearbyint((row+label.bottom-size)/2);
    const D2D1_RECT_F swatch{left+pad,swatchY,left+pad+size,swatchY+size};
    if (hex.size()==7) {
        const std::wstring rgb(hex.substr(1));
        g.Round(swatch,Px(5,scale),D2D1::ColorF(UINT32(wcstoul(rgb.c_str(),nullptr,16))));
        Outline(g,Inset(swatch,.5f),Px(5,scale),border);
    }
    ui::Text(g,readout,{left+pad,top+2,label.right-pad,row},ui::Format(g,11*scale).Get(),ui::Color(0xBEBEBF));
    ui::Text(g,hex,{swatch.right+pad,row,label.right,label.bottom},ui::Format(g,40.f/3*scale,false,true).Get());

}

POINT SnapMeasurement(const Desktop& desktop,POINT point,unsigned tolerance) {
    if (!tolerance) return point;
    constexpr LONG radius=6;
    RECT clip{};
    const RECT search{point.x-radius-1,point.y-radius-1,point.x+radius+1,point.y+radius+1};
    if (!IntersectRect(&clip,&search,&desktop.bounds)) return point;
    const auto image=desktop.Crop(clip);
    if (image.pixels.empty()) return point;
    constexpr int thresholds[]{0,120,60,20};
    const auto delta=[&](LONG x,LONG y,LONG px,LONG py) {
        const auto a=image.pixels.data()+4*(size_t(y-clip.top)*image.width+x-clip.left);
        const auto b=image.pixels.data()+4*(size_t(py-clip.top)*image.width+px-clip.left);
        return std::max({std::abs(int(a[0])-b[0]),std::abs(int(a[1])-b[1]),std::abs(int(a[2])-b[2])});
    };
    POINT result=point;
    bool xFound{},yFound{};
    for (LONG distance=0;distance<=radius && (!xFound || !yFound);++distance) {
        for (auto sign : {1,-1}) {
            const LONG x=point.x+distance*sign,y=point.y+distance*sign;
            if (!xFound && x>clip.left && x<clip.right && delta(x,point.y,x-1,point.y)>=thresholds[tolerance]) {
                result.x=x;
                xFound=true;
            }
            if (!yFound && y>clip.top && y<clip.bottom && delta(point.x,y,point.x,y-1)>=thresholds[tolerance]) {
                result.y=y;
                yFound=true;
            }
        }
    }
    return result;
}
struct Selector {
    explicit Selector(Action action,const NativeSettings& options=DefaultSettings(),RECT prior={})
        : mode(action), crosshairMode(options.crosshairMode), magnifierMode(options.showMagnifier),
          measureTolerance(options.measureTolerance),showCrosshair(options.showCrosshair!=0), adjust(options.adjustSelection!=0),
          showHint(options.selectorHintSessions<5),livePreview(!options.freezeScreen &&
              (action==Action::Region || action==Action::All || action==Action::Window || action==Action::Ocr)) {
        if (((mode==Action::All && options.rememberAllInOne) ||
             (mode==Action::Record && options.rememberRecording)) && HasArea(prior)) {
            selected=prior;
            placed=true;
        }
    }
    Action mode;
    unsigned crosshairMode{}, magnifierMode{}, measureTolerance{};
    bool showCrosshair{}, adjust{}, controlHeld{}, showHint{}, hintDismissed{}, livePreview{};
    Selection result;
    POINT point{}, start{};
    POINT samplePoint{LONG_MIN, LONG_MIN}, measureInput{LONG_MIN,LONG_MIN}, measurePoint{};
    RECT selected{}, bounds{}, original{}, bar{}, combinedBar{}, captureButton{};
    AdjustBar regionBar;
    unsigned dimension{}, typed{};
    std::wstring RatioLabel() const {
        const auto w=Width(selected),h=Height(selected);
        if (w==h) return L"1:1";
        if (3*w==4*h) return L"4:3";
        if (9*w==16*h) return L"16:9";
        return L"Ratio";
    }
    void SetSize(LONG w,LONG h) {
        w=std::clamp(w,1L,LONG(Width(bounds)));
        h=std::clamp(h,1L,LONG(Height(bounds)));
        const auto x=std::min(selected.left,bounds.right-w);
        const auto y=std::min(selected.top,bounds.bottom-h);
        selected={x,y,x+w,y+h};
        Move(point);
    }
    void ApplyRatio(int x,int y) {
        const auto units=std::min({std::max(1,Width(selected)/x),Width(bounds)/x,Height(bounds)/y});
        if (units) SetSize(units*x,units*y);
    }
    std::vector<RECT> combined;
    bool appendRegion{};
    bool dragging{}, done{}, placed{}, showLoupe{}, altHeld{};
    int dragEdge{}, pressed{-1};
    Desktop* desktop{};
    std::array<std::wstring, 4> color;
    HRESULT failure{S_OK};
    std::vector<WindowTarget> windows;
    std::wstring hoverName;
    RECT lensSample{};
    Pane* lensPane{};
    ComPtr<ID2D1Bitmap1> lensTile;
    std::vector<Pane*> panes;
    motion::FrameTimer timer;
    motion::RectangleTween hoverRect, modeChip;
    motion::Tween frozen{1}, instruction{1}, hoverWash, edgeGlow;
    int glowingEdge{};
    std::array<motion::Tween,std::size(Actions)> fills;
    RECT hoverTarget{};
    bool liveMotion{};

    void SyncMotion() {
        if (!panes.empty()) timer.Sync(panes.front()->window,frozen.active || instruction.active ||
            hoverWash.active || hoverRect.amount.active || modeChip.amount.active || edgeGlow.active ||
            std::any_of(fills.begin(),fills.end(),[](const auto& fill){ return fill.active; }));
    }
    void StepMotion() {
        const auto now=motion::Time();
        frozen.Tick(now);
        instruction.Tick(now);
        hoverWash.Tick(now);
        edgeGlow.Tick(now);
        hoverRect.Tick(now);
        modeChip.Tick(now);
        for (auto& fill : fills) fill.Tick(now);
        SyncMotion();
        for (auto pane : panes) Paint(*pane);
    }
    void StartMotion() {
        liveMotion=true;
        const auto now=motion::Time();
        const bool enabled=motion::Enabled();
        frozen.Snap(0);
        frozen.Start(1,motion::Freeze,motion::EaseInOutSine,now,enabled,true);
        instruction.Snap(0);
        Move(point);
    }
    void RetargetMotion() {
        const auto now=motion::Time();
        const bool enabled=motion::Enabled();
        const bool hovering=!dragging && !placed && mode!=Action::Color && mode!=Action::Measure;
        const RECT target=hovering ? selected : RECT{};
        if (!EqualRect(&hoverTarget,&target)) {
            const bool hasTarget=HasArea(target);
            if (hasTarget) {
                const auto from=HasArea(hoverTarget) ? hoverTarget : target;
                hoverRect.Retarget(from,target,now,enabled || HasArea(hoverTarget));
            }
            hoverTarget=target;
            hoverWash.Start(hasTarget ? 1 : 0,motion::Quick,hasTarget ? motion::EaseOutCubic : motion::EaseInCubic,now,enabled);
        }
        const bool hint=(mode==Action::Color || mode==Action::Measure || (showHint && !hintDismissed));
        instruction.Start(hint ? 1 : 0,motion::Quick,hint ? motion::EaseOutCubic : motion::EaseInCubic,now,enabled);
        const int side=placed && !dragging ? DragTarget(selected,point) : 0;
        const bool showEdge=side==Left || side==Right || side==Top || side==Bottom;
        if (showEdge) glowingEdge=side;
        edgeGlow.Start(showEdge ? 1 : 0,motion::Quick,motion::EaseOutCubic,now,enabled);
        const int hovered=ToolbarHit(bar,point);
        for (int i=0;i<int(fills.size());++i) fills[i].Start(i==hovered ? 1 : 0,
            motion::Quick,motion::EaseOutCubic,now,enabled);
        if (mode==Action::All && hovered>=0) {
            const int width=Width(bar)/int(fills.size());
            const RECT chip{bar.left+hovered*width,bar.top,bar.left+(hovered+1)*width,bar.bottom};
            if (!EqualRect(&chip,&modeChip.to))
                modeChip.Retarget(HasArea(modeChip.current) ? modeChip.current : chip,chip,now,enabled,
                    motion::Swap,motion::EaseOutCubic);
        }
        SyncMotion();
    }

    ~Selector() {
        timer.Sync(nullptr,false);
        for (auto pane : panes) {
            SetWindowLongPtrW(pane->window, GWLP_USERDATA, 0);
            if (IsWindowVisible(pane->window)) ShowWindow(pane->window, SW_HIDE);
        }
    }

    bool CrosshairVisible() const {
        return showCrosshair && (crosshairMode==1 || (!crosshairMode && controlHeld));
    }
    bool MagnifierVisible() const {
        return magnifierMode==1 ? !showLoupe : showLoupe || (!magnifierMode && controlHeld);
    }
    void PaintLayers(Pane& pane) {
        auto& g = pane.graphics;
        const auto w = static_cast<float>(Width(pane.bounds)), h = static_cast<float>(Height(pane.bounds));
        const auto x = static_cast<float>(point.x - pane.bounds.left), y = static_cast<float>(point.y - pane.bounds.top);
        g.draw->Clear(D2D1::ColorF(0, 0, 0, livePreview ? 0.f : 1.f));
        const auto full = D2D1::RectF(0, 0, w, h);
        if (!livePreview) g.draw->DrawBitmap(pane.frozen.Get(), full, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
        const D2D1::ColorF shade(0,0,0,mode==Action::Color ? 0.0f : 115.f/255);
        const bool onPane=PtInRect(&pane.bounds,point);
        const float scale=pane.dpi/96.f;
        const bool preview=!dragging && !placed && mode!=Action::Color && mode!=Action::Measure;
        const RECT highlight=preview && liveMotion ? hoverRect.current : selected;
        const float wash=preview && liveMotion ? float(hoverWash.value) : 1;
        RECT cut{};
        if (wash>0 && IntersectRect(&cut,&highlight,&pane.bounds)) {
            const auto rect = D2D1::RectF(float(cut.left - pane.bounds.left), float(cut.top - pane.bounds.top),
                float(cut.right - pane.bounds.left), float(cut.bottom - pane.bounds.top));
            g.Fill(D2D1::RectF(0, 0, w, rect.top), shade);
            g.Fill(D2D1::RectF(0, rect.bottom, w, h), shade);
            g.Fill(D2D1::RectF(0, rect.top, rect.left, rect.bottom), shade);
            g.Fill(D2D1::RectF(rect.right, rect.top, w, rect.bottom), shade);
            if (wash<1) g.Fill(rect,D2D1::ColorF(0,shade.a*(1-wash)));
            if (preview) g.Fill(rect,ui::Color(0x0A84FF,wash*40.f/255));
            const D2D1_RECT_F border{float(highlight.left-pane.bounds.left)+.5f,
                float(highlight.top-pane.bounds.top)+.5f,float(highlight.right-pane.bounds.left)-.5f,
                float(highlight.bottom-pane.bounds.top)-.5f};
            Outline(g,border,0,ui::Color(0x0A84FF,wash));
            if (preview && onPane && !hoverName.empty()) {
                const auto label=PillSize(pane,hoverName);
                if (label.width<=rect.right-rect.left && label.height<=rect.bottom-rect.top)
                    Pill(pane,hoverName,std::nearbyint((rect.left+rect.right-label.width)/2),
                        std::nearbyint((rect.top+rect.bottom-label.height)/2),wash);
            }
            if (liveMotion && placed && !dragging && edgeGlow.value>.01) {
                const float thickness=float(1+motion::Round(2*edgeGlow.value));
                auto strip=border;
                if (glowingEdge==Left) strip.right=std::min(strip.right,strip.left+thickness);
                if (glowingEdge==Right) strip.left=std::max(strip.left,strip.right-thickness);
                if (glowingEdge==Top) strip.bottom=std::min(strip.bottom,strip.top+thickness);
                if (glowingEdge==Bottom) strip.top=std::max(strip.top,strip.bottom-thickness);
                g.Fill(strip,Accent);
            }
        } else {
            g.Fill(full, shade);
        }
        if (mode==Action::Measure) {
            size_t index{};
            for (const auto& guide : MeasurementGuides()) {
                const D2D1_POINT_2F a{float(guide.start.x-pane.bounds.left),float(guide.start.y-pane.bounds.top)};
                const D2D1_POINT_2F b{float(guide.end.x-pane.bounds.left),float(guide.end.y-pane.bounds.top)};
                g.brush->SetColor(Accent);
                g.draw->DrawLine(a,b,g.brush.Get(),2);
                g.Round({a.x-3,a.y-3,a.x+3,a.y+3},3,Accent);
                g.Round({b.x-3,b.y-3,b.x+3,b.y+3},3,Accent);
                ++index;
                if (!PtInRect(&pane.bounds,guide.end)) continue;
                const auto len=std::lround(std::hypot(b.x-a.x,b.y-a.y));
                const auto label=D2D1::RectF(b.x+7,b.y-12,b.x+118,b.y+12);
                g.Round(label,5,Panel);
                g.Label(std::to_wstring(index)+L"  "+std::to_wstring(len)+L" px",label);
            }
        }
        if (placed && mode != Action::Color) {
            for (const auto& [p, edge] : Handles(selected)) {
                const float hx = float(p.x - pane.bounds.left), hy = float(p.y - pane.bounds.top);
                g.Round({hx-5,hy-5,hx+5,hy+5},5,Accent);
                g.Round({hx-4,hy-4,hx+4,hy+4},4,Border);
            }
        }
        const auto readout=(dragging || placed) && HasArea(selected) ?
            std::to_wstring(Width(selected))+L" \u00D7 "+std::to_wstring(Height(selected)) :
            std::to_wstring(point.x)+L", "+std::to_wstring(point.y);
        if (onPane && CrosshairVisible()) {
            const float gap=Px(10,scale);
            const auto rails=[&](D2D1_COLOR_F ink,float thickness) {
                const float lineOffset=std::fmod(thickness,2.f)*.5f;
                g.brush->SetColor(ink);
                if (x>=gap) g.draw->DrawLine({0,y+lineOffset},{x-gap,y+lineOffset},g.brush.Get(),thickness);
                if (x+gap<w) g.draw->DrawLine({x+gap,y+lineOffset},{w,y+lineOffset},g.brush.Get(),thickness);
                if (y>=gap) g.draw->DrawLine({x+lineOffset,0},{x+lineOffset,y-gap},g.brush.Get(),thickness);
                if (y+gap<h) g.draw->DrawLine({x+lineOffset,y+gap},{x+lineOffset,h},g.brush.Get(),thickness);
            };
            const float weight=Px(1,scale);
            rails(ui::Color(0,120.f/255),3*weight);
            rails(ui::Color(0xFFFFFF,210.f/255),weight);
        }
        if (onPane && MagnifierVisible()) {
            if (mode==Action::Color) DrawLiveColorLoupe(pane,point,color[0]);
            else {
                const auto lens=LoupeLayout(pane,bounds,point);
                DrawLoupe(pane,lens,lensPane==&pane ? lensTile.Get() : nullptr,color[0],readout);
            }
        } else if (onPane && (CrosshairVisible() || dragging)) {
            const auto label=PillSize(pane,readout);
            const float dx=Px(16,scale),dy=Px(20,scale);
            Pill(pane,readout,x+dx+label.width<=w ? x+dx : x-dx-label.width,
                y+dy+label.height<=h ? y+dy : y-dy-label.height);
        }
        if (onPane && h>50 && instruction.value>0 && (showHint || mode==Action::Color || mode==Action::Measure)) {
            const std::wstring_view hint=placed ? L"Arrows nudge, [ and ] resize, Enter captures." :
                mode==Action::Color ? L"Click to sample. Esc cancels." :
                mode==Action::Measure ? L"Drag from foreground to background to measure." :
                mode==Action::Window ? L"Click a window or press Tab to select a control. Enter captures." :
                L"Drag to capture. Shift+Click combines regions, Alt toggles the magnifier, Esc cancels.";
            const auto label=PillSize(pane,hint);
            const auto top=HasArea(selected) && selected.top-pane.bounds.top<h/8+label.height &&
                selected.bottom-pane.bounds.top>h/8 ? h-label.height-Px(16,scale) : std::floor(h/8);
            Pill(pane,hint,std::nearbyint((w-label.width)/2),top,float(instruction.value));
        }
        RECT visibleBar{};
        for (const auto& region : combined) {
            RECT visible{};
            if (!IntersectRect(&visible,&region,&pane.bounds)) continue;
            const auto rect=Local(visible,pane);
            if (livePreview) {
                g.draw->PushAxisAlignedClip(rect,D2D1_ANTIALIAS_MODE_ALIASED);
                g.draw->Clear(D2D1::ColorF(0,0,0,0));
                g.draw->PopAxisAlignedClip();
            } else g.draw->DrawBitmap(pane.frozen.Get(),rect,1,D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR,&rect);
            const auto outline=Inset(Local(region,pane),2.5f);
            if (outline.right>outline.left && outline.bottom>outline.top) {
                Outline(g,outline,0,ui::Color(0,180.f/255),3);
                Outline(g,outline,0,ui::Color(0xFFFFFF));
            }
        }
        if (IntersectRect(&visibleBar,&combinedBar,&pane.bounds)) {
            const auto box=Local(combinedBar,pane),button=Local(captureButton,pane);
            g.Round(box,Px(10,scale),Panel);
            g.Round(button,Px(5,scale),ui::Color(0x0060DF));
            const auto count=combined.size();
            const auto label=std::to_wstring(count)+(count==1 ? L" region" : L" regions")+
                L"  \u2022  Shift+Click to add  \u2022  Enter to capture  \u2022  Right-click cancels";
            ui::Text(g,label,{box.left+Px(10,scale),box.top,button.left-Px(10,scale),box.bottom},PillFormat(pane));
            ui::Text(g,L"Capture",button,PillFormat(pane));
        }
        if (IntersectRect(&visibleBar,&regionBar.bounds,&pane.bounds)) {
            const auto box=Local(regionBar.bounds,pane);
            g.Round(box,Px(10,scale),ui::Color(0x1C1C1E,245.f/255));
            Outline(g,Inset(box,.5f),Px(10,scale),ui::Color(0x4A4A4E));
            for (size_t i=0;i<regionBar.buttons.size();++i) {
                const auto cell=Local(regionBar.buttons[i],pane);
                const bool hover=PtInRect(&regionBar.buttons[i],point);
                const auto fill=i==2 ? (hover ? 0x0056C8 : 0x0060DF) : (hover ? 0x45454A : 0x38383B);
                g.Round(cell,Px(6,scale),ui::Color(fill));
                std::wstring label=AdjustLabels[i];
                if (i==3 || i==4) {
                    const bool editing=dimension==i;
                    label=i==3 ? L"W " : L"H ";
                    if (editing) {
                        label+=(typed ? std::to_wstring(typed) : L"")+L"|";
                        Outline(g,cell,Px(6,scale),Accent);
                    } else label+=std::to_wstring(i==3 ? Width(selected) : Height(selected));
                } else if (i==5) label=RatioLabel();
                ui::Text(g,label,cell,PillFormat(pane));
            }
        }
        if (IntersectRect(&visibleBar, &bar, &pane.bounds)) {
            const float bx = float(bar.left - pane.bounds.left), by = float(bar.top - pane.bounds.top);
            const auto barScale=float(Height(bar))/36;
            const auto buttonWidth=float(Width(bar))/std::size(Actions);
            g.Round({bx,by,bx+Width(bar),by+Height(bar)},9*barScale,Panel);
            const int hovered = ToolbarHit(bar, point);
            for (int i = 0; i < int(std::size(Actions)); ++i) {
                const float x0=bx+i*buttonWidth;
                const D2D1_RECT_F r{x0+4*barScale,by+4*barScale,x0+buttonWidth-4*barScale,by+32*barScale};
                const auto fill=liveMotion ? fills[i].value : double(hovered==i);
                g.Round(r,6,motion::MixColor(ui::Field,ui::Accent,mode==Action::All && liveMotion ? fill*.3 : fill));
            }
            if (mode==Action::All && liveMotion && hovered>=0 && HasArea(modeChip.current)) {
                const auto chip=modeChip.current;
                g.Round({float(chip.left-pane.bounds.left)+4*barScale,by+4*barScale,
                    float(chip.right-pane.bounds.left)-4*barScale,by+32*barScale},6,ui::Accent);
            }
            for (int i=0;i<int(std::size(Actions));++i) {
                const float x0=bx+i*buttonWidth;
                g.Label(Labels[i],{x0+12*barScale,by+4*barScale,x0+buttonWidth,by+32*barScale});
            }
        }
    }

    void Paint(Pane& pane) {
        auto& draw=pane.graphics.draw;
        draw->SetTarget(pane.backing.Get());
        draw->BeginDraw();
        PaintLayers(pane);
        const auto drawn=draw->EndDraw();
        draw->SetTarget(nullptr);
        Check(drawn);
        Check(pane.swap->Present(0, 0));
        Check(pane.fade->SetOpacity(float(frozen.value)));
        Check(pane.compositor->Commit());
    }

    POINT MeasurementPoint(POINT position) {
        if (mode!=Action::Measure || !measureTolerance || !desktop) return position;
        if (measureInput.x!=position.x || measureInput.y!=position.y) {
            measurePoint=SnapMeasurement(*desktop,position,measureTolerance);
            measureInput=position;
        }
        return measurePoint;
    }
    void Move(POINT position) {
        point = MeasurementPoint({std::clamp(position.x, bounds.left, bounds.right - 1),
            std::clamp(position.y, bounds.top, bounds.bottom - 1)});
        if (dragging) selected = dragEdge ? DragHandles(original, bounds, {position.x-start.x, position.y-start.y}, dragEdge)
            : PixelRect(start, point);
        else if (mode == Action::Color) selected = PixelRect(point, point);
        else if (!placed) {
            selected = {};
            hoverName.clear();
            for (auto& target : windows) {
                if (!PtInRect(&target.bounds,point)) continue;
                selected=target.bounds;
                if (target.name.empty()) target.name=AppName(target.window);
                hoverName=target.name;
                break;
            }
        }
        bar={};
        regionBar={};
        combinedBar={};
        captureButton={};
        if (!combined.empty()) {
            const auto& last=combined.back();
            const POINT center{last.left+Width(last)/2,last.top+Height(last)/2};
            for (auto pane : panes) if (PtInRect(&pane->bounds,center)) {
                const auto [box,button]=CombinedBar(last,*pane);
                combinedBar=box;
                captureButton=button;
                break;
            }
        } else if (placed && !dragging && (mode==Action::Region || mode==Action::All || mode==Action::Window)) {
            const POINT center{selected.left+Width(selected)/2,selected.top+Height(selected)/2};
            for (auto pane : panes) {
                if (!PtInRect(&pane->bounds,center)) continue;
                if (mode!=Action::All) regionBar=RegionBar(selected,*pane);
                else {
                    const auto required=MonitorPixels({0,0,0,0},pane->dpi,{0,0,float(ToolbarWidth+16),52});
                    if (Width(pane->bounds)>=required.right && Height(pane->bounds)>=required.bottom)
                        bar=Toolbar(selected,*pane);
                }
                break;
            }
        }
        if (desktop && (MagnifierVisible() || mode==Action::Color) &&
            (point.x != samplePoint.x || point.y != samplePoint.y)) {
            color = {};
            for (const auto pane : panes) if (PtInRect(&pane->bounds, point)) {
                color = ColorRows(desktop->Crop(PixelRect(point, point)));
                break;
            }
            samplePoint = point;
        }
        if (desktop && mode!=Action::Color && MagnifierVisible()) for (auto pane : panes) {
            if (!PtInRect(&pane->bounds,point)) continue;
            const auto src=LoupeLayout(*pane,bounds,point).source;
            const RECT sample{LONG(src.left),LONG(src.top),LONG(src.right),LONG(src.bottom)};
            RECT local{};
            IntersectRect(&local,&sample,&pane->bounds);
            if (EqualRect(&sample,&local)) {
                lensTile.Reset();
                lensPane=nullptr;
            } else if (lensPane!=pane || !EqualRect(&sample,&lensSample)) {
                lensTile=ImageBitmap(pane->graphics,desktop->Crop(sample));
                lensPane=pane;
                lensSample=sample;
            }
            break;
        }
        if (liveMotion) RetargetMotion();
        for (auto& pane : panes) Paint(*pane);
    }

    int ButtonHit(POINT p) const {
        if (PtInRect(&captureButton,p)) return int(std::size(Actions)+regionBar.buttons.size());
        for (size_t i=0;i<regionBar.buttons.size();++i)
            if (PtInRect(&regionBar.buttons[i],p)) return int(std::size(Actions)+i);
        return ToolbarHit(bar,p);
    }
    void AddRegion(RECT region) {
        if (!HasArea(region)) return;
        const auto same=[&](const RECT& existing) { return EqualRect(&region,&existing); };
        if (std::none_of(combined.begin(),combined.end(),same)) combined.push_back(region);
    }
    void Press(HWND hwnd, POINT p,bool shift=false) {
        dimension=typed=0;
        pressed = ButtonHit(p);
        appendRegion=pressed<0 && shift && (mode==Action::Region || mode==Action::Window || mode==Action::All);
        if (appendRegion && placed) {
            AddRegion(selected);
            placed=false;
            Move(p);
        }
        start = MeasurementPoint({std::clamp(p.x,bounds.left,bounds.right-1),
            std::clamp(p.y,bounds.top,bounds.bottom-1)});
        original = selected;
        if (pressed < 0 && mode != Action::Color && mode != Action::Window) {
            hintDismissed=true;
            dragEdge = placed ? DragTarget(selected, p) : 0;
            dragging = true;
            SetCapture(hwnd);
        }
        Move(p);
    }

    void Release(HWND hwnd, POINT p) {
        Move(p);
        const int hit = ButtonHit(p);
        if (pressed >= 0) {
            if (pressed==hit) {
                const auto count=int(std::size(Actions));
                if (hit<count) Confirm(Actions[hit]);
                else if (hit==count) {
                    auto padded=selected;
                    InflateRect(&padded,8,8);
                    RECT clipped{};
                    if (IntersectRect(&clipped,&padded,&bounds) && EqualRect(&padded,&clipped)) selected=padded;
                    Move(p);
                } else if (hit==count+1) done=true;
                else if (hit==count+3 || hit==count+4) {
                    dimension=unsigned(hit-count);
                    Move(p);
                } else if (hit==count+5) {
                    const auto ratio=RatioLabel();
                    if (ratio==L"1:1") ApplyRatio(4,3);
                    else if (ratio==L"4:3") ApplyRatio(16,9);
                    else ApplyRatio(1,1);
                } else Confirm(mode==Action::All ? Action::Region : mode);
            }
            pressed = -1;
            return;
        }
        if (mode == Action::Color) { if (HasArea(selected)) Confirm(mode); return; }
        if (!dragging && mode != Action::Window) return;
        if (!placed && dragging && !dragEdge && abs(start.x-p.x) < 3 && abs(start.y-p.y) < 3 &&
            (mode == Action::Region || mode == Action::All) && HasArea(original)) selected = original;
        dragging = false;
        const bool combine=appendRegion || !combined.empty();
        if (combine) AddRegion(selected);
        appendRegion=false;
        placed = HasArea(selected) && !combine;
        if (GetCapture() == hwnd) ReleaseCapture();
        if (placed && (mode==Action::Measure || (!adjust && (mode==Action::Region || mode==Action::Ocr ||
            mode==Action::Window)))) Confirm(mode);
        else Move(p);
    }

    void Confirm(Action action) {
        if (!combined.empty() && (action==Action::Region || action==Action::Window)) {
            RECT area{};
            for (const auto& region : combined) UnionRect(&area,&area,&region);
            result={area,Action::Region,start,point,std::move(combined)};
        } else {
            if (!HasArea(selected)) return;
            result={selected,action,start,point};
            if (action==Action::Window || action==Action::Region)
                for (const auto& target : windows) if (EqualRect(&target.bounds,&selected)) {
                    if (action==Action::Window) result.window=target.window;
                    // Alt explicitly requests a fresh, raised window. Never
                    // raise transient targets: changing focus can dismiss them.
                    result.keepSnapshot=target.transient || (action==Action::Window && !(GetKeyState(VK_MENU)&0x8000));
                    break;
                }
        }
        done = true;
    }

    void Key(WPARAM key, bool shift = false, bool control = false) {
        if (dimension) {
            if (key>=VK_NUMPAD0 && key<=VK_NUMPAD9) key=key-VK_NUMPAD0+'0';
            if (key>='0' && key<='9' && typed<10000) typed=typed*10+unsigned(key-'0');
            if (key==VK_BACK) typed/=10;
            if (key==VK_ESCAPE) dimension=typed=0;
            if (key==VK_RETURN || key==VK_TAB) {
                const auto field=dimension,value=typed;
                dimension=key==VK_TAB ? 7-field : 0;
                typed=0;
                if (value) SetSize(field==3 ? LONG(value) : Width(selected),field==4 ? LONG(value) : Height(selected));
            }
            Move(point);
            return;
        }
        if (key == VK_ESCAPE) { done = true; return; }
        if (key==VK_TAB && !dragging && (mode==Action::Region || mode==Action::Window)) {
            for (const auto& target : windows) if (PtInRect(&target.bounds,point)) {
                selected=AccessibleBounds(target,point);
                placed=true;
                Move(point);
                break;
            }
            return;
        }
        if (placed && !dragging && HasArea(regionBar.bounds)) {
            if (key=='W' || key=='H') { dimension=key=='W' ? 3 : 4; Move(point); return; }
            if (key=='1') { ApplyRatio(1,1); return; }
            if (key=='2') { ApplyRatio(4,3); return; }
            if (key=='3') { ApplyRatio(16,9); return; }
        }
        if (key==VK_SPACE && !dragging && (mode==Action::Region || mode==Action::Window)) {
            mode=mode==Action::Region ? Action::Window : Action::Region;
            placed=false;
            Move(point);
            return;
        }
        if (key == VK_RETURN) { Confirm(mode == Action::All ? Action::Region : mode); return; }
        if (mode == Action::All) {
            if (key == 'C') Confirm(Action::Copy);
            if (key == 'T') Confirm(Action::Ocr);
            if (key == 'R') Confirm(Action::Record);
        }
        const LONG step = shift ? 10 : 1;
        if (key == VK_OEM_4 || key == VK_OEM_6) {
            if (!placed || dragging) return;
            auto resized = selected;
            InflateRect(&resized, key == VK_OEM_4 ? -step : step, key == VK_OEM_4 ? -step : step);
            if (HasArea(resized) && IntersectRect(&selected, &resized, &bounds)) Move(point);
            return;
        }
        POINT delta{};
        if (key == VK_LEFT) delta.x = -step;
        if (key == VK_RIGHT) delta.x = step;
        if (key == VK_UP) delta.y = -step;
        if (key == VK_DOWN) delta.y = step;
        if (delta.x || delta.y) {
            if (placed && !dragging)
                selected = DragRect(selected, bounds, delta, control ? Right | Bottom : Inside);
            Move({point.x+delta.x,point.y+delta.y});
        } else if (key == VK_CONTROL) { controlHeld = true; Move(point); }
    }
};

LRESULT CALLBACK WindowProc(HWND hwnd, UINT message, WPARAM wp, LPARAM lp) {
    auto state = reinterpret_cast<Selector*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        auto create = reinterpret_cast<CREATESTRUCTW*>(lp);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    if (!state || state->done) return DefWindowProcW(hwnd, message, wp, lp);
    try {
        switch (message) {
        case WM_LBUTTONDOWN:
        case WM_LBUTTONUP:
        case WM_MOUSEMOVE: {
            POINT position{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
            ClientToScreen(hwnd, &position);
            if (message == WM_LBUTTONDOWN) state->Press(hwnd,position,(wp&MK_SHIFT)!=0);
            else if (message == WM_LBUTTONUP) state->Release(hwnd, position);
            else state->Move(position);
            return 0;
        }
        case WM_TIMER:
            if (wp==motion::TimerId) state->StepMotion();
            return 0;
        case WM_SYSKEYDOWN:
            if (wp==VK_MENU && !state->altHeld) {
                state->altHeld=true;
                state->showLoupe=!state->showLoupe;
                state->Move(state->point);
                return 0;
            }
            break;
        case WM_SYSKEYUP:
            if (wp==VK_MENU) { state->altHeld=false; return 0; }
            break;
        case WM_KEYDOWN: state->Key(wp, GetKeyState(VK_SHIFT) < 0, GetKeyState(VK_CONTROL) < 0); return 0;
        case WM_KEYUP:
            if (wp == VK_CONTROL) { state->controlHeld = false; state->Move(state->point); }
            return 0;
        case WM_CAPTURECHANGED:
            if (state->dragging) {
                state->dragging = false;
                state->selected = state->original;
                state->Move(state->point);
            }
            return 0;
        case WM_RBUTTONUP:
        case WM_CLOSE: state->done = true; return 0;
        case WM_ERASEBKGND: return 1;
        }
    } catch (HRESULT hr) { state->failure = hr; state->done = true; }
    catch (...) { state->failure = E_FAIL; state->done = true; }
    return DefWindowProcW(hwnd, message, wp, lp);
}

std::unique_ptr<Pane> CreatePane(Selector& state, Display& display) {
    auto result = std::make_unique<Pane>();
    auto& pane = *result;
    pane.bounds = display.bounds;
    pane.dpi = display.dpi;
    const auto w = Width(pane.bounds), h = Height(pane.bounds);
    pane.window = CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP | WS_EX_TOOLWINDOW | WS_EX_TOPMOST, ClassName, L"",
        WS_POPUP, pane.bounds.left, pane.bounds.top, w, h, nullptr, nullptr, GetModuleHandleW(nullptr), &state);
    if (!pane.window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(pane.window);
    ComPtr<IDXGIDevice> dxgi;
    ComPtr<IDXGIAdapter> adapter;
    ComPtr<IDXGIFactory2> factory;
    Check(display.device.As(&dxgi));
    Check(dxgi->GetAdapter(&adapter));
    Check(adapter->GetParent(IID_PPV_ARGS(&factory)));
    DXGI_SWAP_CHAIN_DESC1 desc{};
    desc.Width = w;
    desc.Height = h;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_STRETCH;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
    Check(factory->CreateSwapChainForComposition(display.device.Get(), &desc, nullptr, &pane.swap));
    Check(DCompositionCreateDevice(dxgi.Get(), IID_PPV_ARGS(&pane.compositor)));
    Check(pane.compositor->CreateTargetForHwnd(pane.window, TRUE, &pane.target));
    Check(pane.compositor->CreateVisual(&pane.visual));
    Check(pane.compositor->CreateEffectGroup(&pane.fade));
    Check(pane.visual->SetEffect(pane.fade.Get()));
    Check(pane.visual->SetContent(pane.swap.Get()));
    Check(pane.target->SetRoot(pane.visual.Get()));
    pane.graphics.Open(display.device.Get());
    pane.graphics.Text();
    ComPtr<IDXGISurface> surface;
    Check(pane.swap->GetBuffer(0, IID_PPV_ARGS(&surface)));
    pane.backing = pane.graphics.Bitmap(surface.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW,
        D2D1_ALPHA_MODE_PREMULTIPLIED);
    return result;
}

void Open(Selector& state, Desktop& desktop) {
    const WNDCLASSW cls{0, WindowProc, 0, 0, GetModuleHandleW(nullptr), nullptr,
        LoadCursorW(nullptr, IDC_CROSS), nullptr, nullptr, ClassName};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    state.bounds = desktop.bounds;
    GetCursorPos(&state.point);
    if (state.desktop && (state.mode == Action::Window || state.mode == Action::Region || state.mode == Action::All))
        state.windows = EnumerateWindowTargets(state.bounds,GetCurrentProcessId());
    if (!desktop.composition) {
        auto cache = std::make_shared<CompositionCache>();
        for (auto& display : desktop.displays) cache->panes.push_back(CreatePane(state, display));
        desktop.composition = std::move(cache);
    }
    state.panes.reserve(desktop.displays.size());
    for (size_t i = 0; i < desktop.displays.size(); ++i) {
        const auto& display = desktop.displays[i];
        auto& pane = *desktop.composition->panes[i];
        if (pane.frozenTexture.Get() != display.snapshot.Get()) {
            pane.frozen = pane.graphics.Bitmap(display.snapshot.Get(), D2D1_BITMAP_OPTIONS_NONE);
            pane.frozenTexture = display.snapshot;
        }
        SetWindowLongPtrW(pane.window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&state));
        state.panes.push_back(&pane);
    }
    state.Move(state.point);
}
}

double TestOverlay(Desktop& desktop) {
    const auto start = Now();
    Selector selector(Action::Region);
    Open(selector, desktop);
    for (auto& pane : selector.panes) Check(pane->compositor->WaitForCommitCompletion());
    return Milliseconds(start);
}

void TestPopupWindowTargets() {
    struct TestWindow {
        HWND window;
        ~TestWindow() { if (window) DestroyWindow(window); }
    };
    const auto create = [](DWORD exStyle, PCWSTR type, PCWSTR title, RECT bounds, HWND owner = nullptr) {
        HWND window = CreateWindowExW(exStyle,type,title,WS_POPUP,bounds.left,bounds.top,
            Width(bounds),Height(bounds),owner,nullptr,GetModuleHandleW(nullptr),nullptr);
        if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
        return TestWindow{window};
    };
    const RECT desktop{0,0,600,450}, parentBounds{0,0,500,400}, dialogBounds{40,40,260,200};
    const RECT popupBounds{120,100,220,165};
    auto parent = create(WS_EX_TOPMOST,L"Static",L"Owner",parentBounds);
    auto dialog = create(WS_EX_DLGMODALFRAME,L"#32770",L"Error",dialogBounds,parent.window);
    auto popup = create(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,L"Static",L"",popupBounds,dialog.window);
    auto overlay = create(WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT,L"Static",L"Overlay",parentBounds);
    auto tip = create(WS_EX_TOOLWINDOW,L"Static",L"",{315,210,335,226},parent.window);
    auto clear = create(WS_EX_LAYERED,L"Static",L"",parentBounds);
    ShowWindow(tip.window,SW_SHOWNOACTIVATE);
    ShowWindow(clear.window,SW_SHOWNOACTIVATE);
    if (!SetLayeredWindowAttributes(clear.window,0,0,LWA_ALPHA)) Check(E_FAIL);
    auto tiny = create(WS_EX_TOPMOST,L"Static",L"Tiny",{10,10,20,20});
    auto hidden = create(0,L"Static",L"Hidden",parentBounds);
    auto shell = create(WS_EX_TOPMOST,L"Static",L"Program Manager",parentBounds);
    for (auto window : {parent.window,dialog.window,popup.window,overlay.window,tiny.window,shell.window})
        ShowWindow(window,SW_SHOWNOACTIVATE);
    if (!SetLayeredWindowAttributes(overlay.window,0,180,LWA_ALPHA)) Check(E_FAIL);
    EnableWindow(parent.window,FALSE);
    RECT region{};
    if (GetWindowRgnBox(popup.window,&region) != ERROR) Check(E_FAIL);

    // The probes are created in this process on the hidden desktop. Exercise the
    // normal owner/visibility filters, then verify the live picker's process exclusion.
    const auto targets = EnumerateWindowTargets(desktop,0);
    const auto index = [&](HWND window) {
        return std::find_if(targets.begin(),targets.end(),[=](const auto& target) { return target.window == window; });
    };
    if (!(index(popup.window) < index(dialog.window) && index(dialog.window) < index(parent.window) &&
          index(parent.window) < targets.end())) Check(E_FAIL);
    if (index(tip.window)==targets.end()) Check(E_FAIL);
    for (auto window : {overlay.window,tiny.window,hidden.window,shell.window,clear.window})
        if (index(window) != targets.end()) Check(E_FAIL);
    if (!EnumerateWindowTargets(desktop,GetCurrentProcessId()).empty()) Check(E_FAIL);

    for (auto mode : {Action::Window,Action::Region}) {
        for (const auto& [cursor,window] : {std::pair{POINT{80,80},dialog.window},
                                            std::pair{POINT{150,125},popup.window},
                                            std::pair{POINT{400,350},parent.window}}) {
            Selector selector(mode);
            selector.bounds = desktop;
            selector.windows = targets;
            selector.Move(cursor);
            selector.Confirm(mode);
            const auto expected = index(window)->bounds;
            if (!EqualRect(&selector.result.area,&expected) ||
                selector.result.window != (mode == Action::Window ? window : nullptr) ||
                selector.result.keepSnapshot != (mode==Action::Window || window != parent.window)) Check(E_FAIL);
        }
    }
}

RECT PreviousRegion(RECT previous,RECT desktop) {
    RECT region{};
    IntersectRect(&region,&previous,&desktop);
    return region;
}
Selection Select(Desktop& desktop, Action mode,RECT initial,SelectorDispatch* dispatch) {
    if (mode==Action::Record) {
        const auto saved=Settings().lastRecording;
        // A virtual desktop may contain holes after a display is unplugged or moved.
        int64_t covered{};
        for (const auto& display:desktop.displays) {
            RECT slice{};
            if (IntersectRect(&slice,&saved,&display.bounds)) covered+=int64_t(Width(slice))*Height(slice);
        }
        initial=Settings().rememberRecording && covered==int64_t(Width(saved))*Height(saved) ? saved : RECT{};
    }
    Selector selector(mode,Settings(),initial);
    selector.desktop = &desktop;
    selector.controlHeld = GetKeyState(VK_CONTROL) < 0;
    Open(selector, desktop);
    selector.StartMotion();
    if (selector.showHint && (mode==Action::Region || mode==Action::Window || mode==Action::All)) {
        auto& settings=Settings();
        ++settings.selectorHintSessions;
        try { StoreSettings(settings); } catch (...) {}
    }
    const auto interrupted=GetForegroundWindow();
    HWND active{};
    for (auto& pane : selector.panes) {
        ShowWindow(pane->window, SW_SHOWNA);
        if (PtInRect(&pane->bounds, selector.point)) active = pane->window;
    }
    if (!active && !selector.panes.empty()) active = selector.panes.front()->window;
    if (active) SetForegroundWindow(active);
    MSG message{};
    while (!selector.done && !(dispatch && dispatch->interrupted)) {
        const int received = GetMessageW(&message, nullptr, 0, 0);
        if (received <= 0) {
            if (!received) PostQuitMessage(static_cast<int>(message.wParam));
            break;
        }
        if (message.message==WM_HOTKEY && !message.hwnd) {
            if (dispatch && dispatch->host)
                SendMessageW(dispatch->host,WM_HOTKEY,message.wParam,message.lParam);
            else {
                PostThreadMessageW(GetCurrentThreadId(),WM_HOTKEY,message.wParam,message.lParam);
                break;
            }
        } else {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    if (dispatch && dispatch->interrupted) selector.result={};
    // Raise explicitly requested windows for an unobstructed capture. Transient surfaces can
    // disappear on a focus change, so their capture uses the frame shown in the picker.
    if (selector.result.window && !selector.result.keepSnapshot) {
        SetForegroundWindow(selector.result.window);
        selector.result.interrupted=interrupted;
    } else if (interrupted && IsWindow(interrupted)) SetForegroundWindow(interrupted);
    Check(selector.failure);
    return selector.result;
}
void TestPreviousRegion() {
    const RECT region{-100,-40,100,50}, bounds{-1920,-500,1800,1200}, resized{0,-10,400,200};
    const RECT unchanged=PreviousRegion(region,bounds), clipped=PreviousRegion(region,resized);
    const RECT expected{0,-10,100,50}, gone=PreviousRegion(region,{400,300,800,600});
    if (!EqualRect(&unchanged,&region) || !EqualRect(&clipped,&expected) || !IsRectEmpty(&gone)) Check(E_FAIL);
}
void TestSelectorSettings(ID3D11Device* device,PCWSTR base,unsigned control) {
    const auto path=std::wstring(base)+L".selector.ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    auto settings=DefaultSettings();
    const auto verify=[&](unsigned NativeSettings::*field,unsigned value) {
        settings.*field=value;
        WriteSettingsFile(path,settings);
        const auto reopened=ReadSettingsFile(path);
        if (reopened.*field!=value) Check(E_FAIL);
        return reopened;
    };
    if (control==62) {
        for (const auto adjust : {0u,1u}) {
            Selector state(Action::Region,verify(&NativeSettings::adjustSelection,adjust));
            state.bounds={-100,-80,300,300};
            state.Press(nullptr,{-20,10});
            state.Release(nullptr,{70,40});
            if (state.done==bool(adjust)) Check(E_FAIL);
            if (adjust) { state.Key(VK_RIGHT); state.Key(VK_RETURN); }
            const RECT expected{-20+LONG(adjust),10,71+LONG(adjust),41};
            if (state.result.action!=Action::Region || !EqualRect(&state.result.area,&expected)) Check(E_FAIL);
        }
        return;
    }
    if (control==65) {
        const RECT prior{-50,10,70,85};
        for (const auto remember : {0u,1u}) {
            Selector state(Action::All,verify(&NativeSettings::rememberAllInOne,remember),prior);
            state.bounds={-100,-80,300,300};
            state.Move({200,200});
            state.Key(VK_RETURN);
            if (remember ? (state.result.action!=Action::Region || !EqualRect(&state.result.area,&prior)) :
                state.result.action!=Action::None) Check(E_FAIL);
        }
        return;
    }
    Pane pane;
    constexpr UINT width=320,height=300;
    pane.bounds={0,0,width,height};
    pane.graphics.Open(device);
    pane.graphics.Text();
    pane.frozen=ImageBitmap(pane.graphics,{width,height,std::vector<BYTE>(width*height*4,255)});
    const auto pixel=[&](Selector& state) {
        const auto image=RenderPixels(pane.graphics,device,width,height,[&] { state.PaintLayers(pane); });
        const size_t index=control==61 ? 145*width+120 : 60*width+12;
        return image.pixels[index*4];
    };
    Selector disabled(Action::Region);
    disabled.bounds=pane.bounds;
    disabled.point={80,60};
    const auto reference=pixel(disabled);
    for (unsigned value=0;value<(control==60 ? 2u : 3u);++value) {
        if (control==60) settings.crosshairMode=1;
        Selector state(Action::Region,verify(control==59 ? &NativeSettings::crosshairMode :
            control==60 ? &NativeSettings::showCrosshair : &NativeSettings::showMagnifier,value));
        state.bounds=pane.bounds;
        state.point=disabled.point;
        const auto visible=[&] { return pixel(state)!=reference; };
        const auto before=visible();
        state.Key(VK_CONTROL);
        const auto during=visible();
        state.controlHeld=false;
        if (visible()!=before || before!=(value==1) || during!=(control==60 ? value==1 : value!=2))
            Check(E_FAIL);
    }
}
void TestSelectorInput(ID3D11Device* device,PCWSTR base,unsigned control) {
    const auto instance=GetModuleHandleW(nullptr);
    const WNDCLASSW cls{0,WindowProc,0,0,instance,nullptr,nullptr,nullptr,nullptr,ClassName};
    if (!RegisterClassW(&cls) && GetLastError()!=ERROR_CLASS_ALREADY_EXISTS) Check(E_FAIL);
    Desktop desktop;
    desktop.bounds={-60,-40,4,24};
    Display display;
    display.bounds=desktop.bounds;
    display.device=device;
    device->GetImmediateContext(&display.context);
    display.snapshot=Texture(device,64,64,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_SHADER_RESOURCE);
    std::array<DWORD,64*64> pattern{};
    for (size_t y=0;y<64;++y) for (size_t x=0;x<64;++x)
        pattern[y*64+x]=x<24 ? 0xff303030 : x<48 ? 0xff505050 : 0xffb0b0b0;
    display.context->UpdateSubresource(display.snapshot.Get(),0,nullptr,pattern.data(),64*4,0);
    desktop.displays.push_back(std::move(display));
    const auto path=std::wstring(base)+L".measure.ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    auto options=DefaultSettings();
    for (unsigned trial=0;trial<(control==16 ? 3u : 2u);++trial) {
        options.measureTolerance=trial ? trial+1 : 0;
        WriteSettingsFile(path,options);
        const auto reopened=ReadSettingsFile(path);
        if (reopened.measureTolerance!=options.measureTolerance) Check(E_FAIL);
        Selector state(control==16 ? Action::Measure : Action::Region,reopened);
        state.bounds=desktop.bounds;
        state.desktop=&desktop;
        struct Close { HWND value; ~Close() { if (value) DestroyWindow(value); } } window{
            CreateWindowExW(WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE,ClassName,L"",WS_POPUP,-60,-40,64,64,
                nullptr,nullptr,instance,&state)};
        if (!window.value) Check(E_FAIL);
        const auto pointer=[&](UINT message,int x,int y) {
            SendMessageW(window.value,message,message==WM_LBUTTONUP ? 0 : MK_LBUTTON,MAKELPARAM(x,y));
        };
        const auto key=[&](UINT code) { SendMessageW(window.value,WM_KEYDOWN,code,0); };
        if (control==16) {
            pointer(WM_LBUTTONDOWN,21,20);
            pointer(WM_LBUTTONUP,46,37);
            if (!state.done || state.result.action!=Action::Measure ||
                state.result.start.x!=-60+(trial==2 ? 24 : 21) ||
                state.result.end.x!=-60+(trial ? 48 : 46) || state.result.end.y!=-3) Check(E_FAIL);
        } else if (control==30) {
            if (!trial) state.windows={{-50,-35,-27,-14}};
            pointer(WM_MOUSEMOVE,12,10);
            pointer(WM_LBUTTONDOWN,12,10);
            pointer(WM_LBUTTONUP,trial ? 38 : 12,trial ? 32 : 10);
            key(trial ? VK_ESCAPE : VK_RETURN);
            const RECT target{-50,-35,-27,-14};
            if (!state.done || (trial ? state.result.action!=Action::None :
                state.result.action!=Action::Region || !EqualRect(&state.result.area,&target))) Check(E_FAIL);
        } else {
            pointer(WM_LBUTTONDOWN,12,10);
            pointer(WM_MOUSEMOVE,41,32);
            pointer(WM_LBUTTONUP,41,32);
            if (state.done || !state.placed) Check(E_FAIL);
            key(VK_RIGHT);
            // Drag the bottom-right grip after moving the staged frame by one pixel.
            pointer(WM_LBUTTONDOWN,42,32);
            pointer(WM_MOUSEMOVE,47,36);
            pointer(WM_LBUTTONUP,47,36);
            key(trial ? VK_ESCAPE : VK_RETURN);
            const RECT target{-47,-30,-12,-3};
            if (!state.done || (trial ? state.result.action!=Action::None :
                state.result.action!=Action::Region || !EqualRect(&state.result.area,&target))) Check(E_FAIL);
        }
        Check(state.failure);
    }
}
void TestSelectorGeometry() {
    const RECT bounds{-500,-80,1000,800}, box{-80,40,100,140};
    const auto resized = DragRect(box, bounds, {500,-300}, Left | Top);
    if (resized.left != 99 || resized.top != -80 || Width(resized) != 1) Check(E_FAIL);
    const auto moved = DragRect(box, bounds, {-500,900}, Inside);
    if (moved.left != -500 || moved.bottom != 800 || Width(moved) != Width(box) ||
        DragTarget(box, {10,40}) != Top || DragTarget(box, {0,80}) != Inside) Check(E_FAIL);
}
void TestMixedDpiGeometry(ID3D11Device* device) {
    const auto retina=MonitorPixels({-2880,-180,0,0},192,{12,15,52,35});
    const RECT expectedRetina{-2856,-150,-2776,-110};
    const auto windows=MonitorPixels({1920,-300,0,0},144,{8,14,44,36});
    const RECT expectedWindows{1932,-279,1986,-246};
    if (!EqualRect(&retina,&expectedRetina) || !EqualRect(&windows,&expectedWindows)) Check(E_FAIL);
    Desktop desktop;
    desktop.bounds={-4,-3,3,0};
    ComPtr<ID3D11DeviceContext> context;
    device->GetImmediateContext(&context);
    for (const auto left : {true,false}) {
        Display display;
        display.bounds=left ? RECT{-4,-3,0,0} : RECT{0,-3,3,0};
        display.dpi=left ? 192 : 144;
        display.device=device;
        display.context=context;
        const auto width=Width(display.bounds);
        display.snapshot=Texture(device,width,3,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_SHADER_RESOURCE);
        const std::vector<uint32_t> pixels(size_t(width)*3,left ? 0xff0000ff : 0xffff0000);
        context->UpdateSubresource(display.snapshot.Get(),0,nullptr,pixels.data(),UINT(width)*4,0);
        desktop.displays.push_back(std::move(display));
    }
    const auto left=MonitorPixels(desktop.displays[0].bounds,192,{1,.5f,2,1.5f});
    const auto right=MonitorPixels(desktop.displays[1].bounds,144,{0,2.0f/3,4.0f/3,2});
    if (left.right!=right.left || left.top!=right.top || left.bottom!=right.bottom) Check(E_FAIL);
    const auto crop=desktop.Crop({left.left,left.top,right.right,right.bottom});
    if (crop.width!=4 || crop.height!=2) Check(E_FAIL);
    for (size_t i=0;i<crop.pixels.size();i+=4) {
        const bool blue=(i/4)%4<2;
        if (crop.pixels[i]!=(blue ? 255 : 0) || crop.pixels[i+2]!=(blue ? 0 : 255)) Check(E_FAIL);
    }
}
void TestSelectorNudge() {
    Selector state(Action::Region);
    state.bounds = {-100,-50,100,50};
    state.selected = {-20,-10,20,10};
    state.placed = true;
    const auto expect = [&](RECT bounds) { if (!EqualRect(&state.selected,&bounds)) Check(E_FAIL); };
    state.Key(VK_LEFT); expect({-21,-10,19,10});
    state.Key(VK_DOWN,true); expect({-21,0,19,20});
    state.Key(VK_RIGHT,true,true); expect({-21,0,29,20});
    state.Key(VK_UP,false,true); expect({-21,0,29,19});
    state.Key(VK_OEM_6); expect({-22,-1,30,20});
    state.Key(VK_OEM_4); expect({-21,0,29,19});
    state.selected = {99,49,100,50};
    state.Key(VK_RIGHT,true); expect({99,49,100,50});
    state.Key(VK_UP,true,true); expect({99,49,100,50});
    state.Key(VK_OEM_4); expect({99,49,100,50});
    state.Key(VK_OEM_6); expect({98,48,100,50});
}

void TestSelectorEdges() {
    const RECT box{-20,-10,20,10}, bounds{-100,-50,100,50};
    struct Case { int edge; POINT delta; RECT expected; };
    constexpr Case cases[]{
        {Left,{200,0},{20,-10,100,10}}, {Left,{-200,0},{-100,-10,20,10}},
        {Right,{-200,0},{-100,-10,-20,10}}, {Right,{200,0},{-20,-10,100,10}},
        {Top,{0,200},{-20,10,20,50}}, {Top,{0,-200},{-20,-50,20,10}},
        {Bottom,{0,-200},{-20,-50,20,-10}}, {Bottom,{0,200},{-20,-10,20,50}},
        {Left|Top,{40,20},{20,10,21,11}},
    };
    for (const auto& item : cases) {
        const auto actual = DragHandles(box,bounds,item.delta,item.edge);
        if (!EqualRect(&actual,&item.expected) ||
            !PtInRect(&actual,{actual.right-1,actual.bottom-1}) ||
            PtInRect(&actual,{actual.right,actual.bottom-1}) ||
            PtInRect(&actual,{actual.right-1,actual.bottom})) Check(E_FAIL);
    }
}
Image SelectorChromeProof(ID3D11Device* device,unsigned state) {
    constexpr UINT width=960,height=640;
    Pane pane;
    pane.bounds={0,0,width,height};
    pane.graphics.Open(device);
    pane.graphics.Text();
    const auto fixture=VisualFixture(device);
    Image screen{width,height,std::vector<BYTE>(size_t(width)*height*4)};
    for (UINT y=0;y<height;++y) for (UINT x=0;x<width;++x) {
        const size_t from=(size_t(y)*fixture.height/height*fixture.width+size_t(x)*fixture.width/width)*4;
        memcpy(screen.pixels.data()+(size_t(y)*width+x)*4,fixture.pixels.data()+from,4);
    }
    pane.frozen=ImageBitmap(pane.graphics,screen);
    auto options=DefaultSettings();
    options.crosshairMode=1;
    options.showMagnifier=state==0 ? 1 : 2;
    Selector selector(state==1 ? Action::Window : Action::Region,options);
    selector.bounds=pane.bounds;
    selector.point=state==0 ? POINT{462,315} : POINT{520,245};
    selector.selected={130,155,465,320};
    selector.dragging=state==0;
    selector.instruction.Snap(state==1 ? 1 : 0);
    if (state==0) {
        const auto i=(size_t(selector.point.y)*width+selector.point.x)*4;
        selector.color=ColorRows({1,1,{screen.pixels[i],screen.pixels[i+1],screen.pixels[i+2],255}});
    } else if (state==1) {
        selector.hoverName=L"Project Board";
        selector.selected={203,139,744,450};
    } else if (state==2) {
        selector.placed=true;
        selector.regionBar=RegionBar(selector.selected,pane);
    } else {
        selector.selected={};
        selector.combined={{130,155,465,320},{505,250,805,440}};
        const auto [box,button]=CombinedBar(selector.combined.back(),pane);
        selector.combinedBar=box;
        selector.captureButton=button;
    }
    return RenderPixels(pane.graphics,device,width,height,[&] { selector.PaintLayers(pane); });
}
void TestSelectorChrome(ID3D11Device* device) {
    Pane pane;
    pane.bounds={-960,-640,0,0};
    pane.dpi=144;
    const auto lens=LoupeLayout(pane,{-960,-640,960,520},{-5,-10});
    if (lens.cell!=12 || lens.box.right!=919 || lens.box.bottom!=546 || lens.source.left!=-12 ||
        lens.targetX!=823 || lens.targetY!=450) Check(E_FAIL);
    for (unsigned state=0;state<4;++state) {
        const auto image=SelectorChromeProof(device,state);
        const auto rgb=[&](size_t x,size_t y) {
            const auto* pixel=image.pixels.data()+(y*image.width+x)*4;
            return (unsigned(pixel[2])<<16)|(unsigned(pixel[1])<<8)|pixel[0];
        };
        if (state==0 && rgb(130,205)!=0x0A84FF) Check(E_FAIL);
        if (state==3 && rgb(680,590)!=0x0060DF) Check(E_FAIL);
    }
    auto options=DefaultSettings();
    options.selectorHintSessions=5;
    Selector state(Action::Region,options);
    state.bounds={0,0,960,640};
    state.AddRegion({10,20,50,70});
    state.AddRegion({60,80,110,120});
    state.AddRegion({10,20,50,70});
    state.Key(VK_RETURN);
    const RECT extent{10,20,110,120};
    if (state.showHint || state.result.regions.size()!=2 || !EqualRect(&state.result.area,&extent)) Check(E_FAIL);
}
void TestSelectorActions() {
    const RECT monitor{-800,0,0,680}, selected{-300,526,-10,663};
    Pane pane;
    pane.bounds=monitor;
    const auto bar=Toolbar(selected,pane);
    if (bar.bottom > selected.top || bar.left < monitor.left || ToolbarHit(bar, {bar.left-1,bar.top}) != -1) Check(E_FAIL);
    for (int i = 0; i < int(std::size(Actions)); ++i)
        if (ToolbarHit(bar, {bar.left + i*ButtonWidth + 5, bar.top+8}) != i) Check(E_FAIL);
    Selector state(Action::All);
    state.selected = selected;
    state.Key('C');
    if (!state.done || state.result.action != Action::Copy || !EqualRect(&state.result.area, &selected)) Check(E_FAIL);
}
}
