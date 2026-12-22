#include "motion.hpp"
#include "settings.hpp"
#include "chrome.hpp"
#include <dcomp.h>
#include <dwmapi.h>
#include <windowsx.h>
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
          measureTolerance(options.measureTolerance),showCrosshair(options.showCrosshair!=0), adjust(options.adjustSelection!=0) {
        if (mode==Action::All && options.rememberAllInOne && HasArea(prior)) {
            selected=prior;
            placed=true;
        }
    }
    Action mode;
    unsigned crosshairMode{}, magnifierMode{}, measureTolerance{};
    bool showCrosshair{}, adjust{}, controlHeld{};
    Selection result;
    POINT point{}, start{};
    POINT samplePoint{LONG_MIN, LONG_MIN}, measureInput{LONG_MIN,LONG_MIN}, measurePoint{};
    RECT selected{}, bounds{}, original{}, bar{};
    bool dragging{}, done{}, placed{}, showLoupe{}, altHeld{};
    int dragEdge{}, pressed{-1};
    Desktop* desktop{};
    std::array<std::wstring, 4> color;
    HRESULT failure{S_OK};
    std::vector<RECT> windows;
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
        const bool showHint=mode==Action::Color || mode==Action::Measure || (!dragging && !placed);
        instruction.Start(showHint ? 1 : 0,motion::Quick,showHint ? motion::EaseOutCubic : motion::EaseInCubic,now,enabled);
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
        return magnifierMode==1 || (!magnifierMode && (controlHeld || showLoupe));
    }
    void PaintLayers(Pane& pane) {
        auto& g = pane.graphics;
        const auto w = static_cast<float>(Width(pane.bounds)), h = static_cast<float>(Height(pane.bounds));
        const auto x = static_cast<float>(point.x - pane.bounds.left), y = static_cast<float>(point.y - pane.bounds.top);
        g.draw->Clear(D2D1::ColorF(0, 0, 0, 1));
        const auto full = D2D1::RectF(0, 0, w, h);
        g.draw->DrawBitmap(pane.frozen.Get(), full, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
        const D2D1::ColorF shade(0,0,0,mode==Action::Color ? 0.0f : 115.f/255);
        const bool preview=liveMotion && !dragging && !placed && mode!=Action::Color && mode!=Action::Measure;
        const RECT highlight=preview ? hoverRect.current : selected;
        const float wash=preview ? float(hoverWash.value) : 1;
        RECT cut{};
        if (wash>0 && IntersectRect(&cut,&highlight,&pane.bounds)) {
            const auto rect = D2D1::RectF(float(cut.left - pane.bounds.left), float(cut.top - pane.bounds.top),
                float(cut.right - pane.bounds.left), float(cut.bottom - pane.bounds.top));
            g.Fill(D2D1::RectF(0, 0, w, rect.top), shade);
            g.Fill(D2D1::RectF(0, rect.bottom, w, h), shade);
            g.Fill(D2D1::RectF(0, rect.top, rect.left, rect.bottom), shade);
            g.Fill(D2D1::RectF(rect.right, rect.top, w, rect.bottom), shade);
            if (wash<1) g.Fill(rect,D2D1::ColorF(0,shade.a*(1-wash)));
            if (preview) g.Fill(rect,D2D1::ColorF(Accent.r,Accent.g,Accent.b,wash*40.f/255));
            const D2D1_RECT_F border{float(highlight.left-pane.bounds.left)+.5f,
                float(highlight.top-pane.bounds.top)+.5f,float(highlight.right-pane.bounds.left)-.5f,
                float(highlight.bottom-pane.bounds.top)-.5f};
            ui::Outline(g,border,0,D2D1::ColorF(Accent.r,Accent.g,Accent.b,wash));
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
        if (CrosshairVisible()) {
            const auto rails=[&](D2D1_COLOR_F color,float thickness) {
                g.brush->SetColor(color);
                if (x>=5) g.draw->DrawLine({0,y+.5f},{x-5,y+.5f},g.brush.Get(),thickness);
                if (x+5<w) g.draw->DrawLine({x+5,y+.5f},{w,y+.5f},g.brush.Get(),thickness);
                if (y>=5) g.draw->DrawLine({x+.5f,0},{x+.5f,y-5},g.brush.Get(),thickness);
                if (y+5<h) g.draw->DrawLine({x+.5f,y+5},{x+.5f,h},g.brush.Get(),thickness);
            };
            rails(D2D1::ColorF(0,.75f),3);
            rails(D2D1::ColorF(0xFFFFFF,.8f),1);
        }
        if (MagnifierVisible() && PtInRect(&pane.bounds,point) && w>=156 && h>=220) {
            const float left=std::clamp(x+144<w ? x+24 : x-144,6.0f,w-126);
            const float top=std::clamp(y+230<h ? y+52 : y-178,6.0f,h-153);
            const float sx=std::clamp(x-7,0.0f,w-15), sy=std::clamp(y-7,0.0f,h-15);
            const D2D1_RECT_F loupe{left,top,left+120,top+120}, source{sx,sy,sx+15,sy+15};
            g.Round({left-2,top-2,left+122,top+148},9,Panel);
            g.draw->DrawBitmap(pane.frozen.Get(),loupe,1,D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR,&source);
            g.brush->SetColor(D2D1::ColorF(0,.25f));
            for (int i=1;i<15;++i) {
                const float step=8*float(i);
                g.draw->DrawLine({left+step,top},{left+step,top+120},g.brush.Get());
                g.draw->DrawLine({left,top+step},{left+120,top+step},g.brush.Get());
            }
            const float mx=left+(x-sx)*8, my=top+(y-sy)*8;
            ui::Outline(g,{mx,my,mx+8,my+8},0,Accent);
            ui::Outline(g,loupe,8,Border);
            if (color[0].size()==7) {
                const auto rgb=wcstoul(color[0].c_str()+1,nullptr,16);
                const D2D1_RECT_F swatch{left+8,top+127,left+23,top+142};
                g.Fill(swatch,D2D1::ColorF(static_cast<UINT32>(rgb)));
                ui::Outline(g,swatch,1,Border);
            }
            g.Label(color[0],{left+30,top+120,left+117,top+146});
        }
        if (PtInRect(&pane.bounds, point) && h>50 && instruction.value>0) {
            const auto label = D2D1::RectF(12, 12, std::min(w - 12, 490.0f), 44);
            const auto bannerAlpha=float(instruction.value);
            g.Round(label,7,D2D1::ColorF(Panel.r,Panel.g,Panel.b,bannerAlpha));
            wchar_t dimensions[96]{};
            swprintf_s(dimensions, L"   %ld × %ld px    X %ld   Y %ld", Width(selected), Height(selected),
                selected.left, selected.top);
            ui::Text(g,mode == Action::Color ? L"   Click to sample   ·   Esc to cancel" :
                mode == Action::Measure ? L"   Drag from foreground to background to measure" :
                HasArea(selected) ? dimensions : L"   Drag a region   ·   Click a window   ·   Esc to cancel",label,
                ui::Format(g,13).Get(),D2D1::ColorF(ui::Ink.r,ui::Ink.g,ui::Ink.b,bannerAlpha));
        }
        RECT visibleBar{};
        if (IntersectRect(&visibleBar, &bar, &pane.bounds)) {
            const float bx = float(bar.left - pane.bounds.left), by = float(bar.top - pane.bounds.top);
            const auto scale=float(Height(bar))/36;
            const auto buttonWidth=float(Width(bar))/std::size(Actions);
            g.Round({bx,by,bx+Width(bar),by+Height(bar)},9*scale,Panel);
            const int hovered = ToolbarHit(bar, point);
            for (int i = 0; i < int(std::size(Actions)); ++i) {
                const float x0=bx+i*buttonWidth;
                const D2D1_RECT_F r{x0+4*scale,by+4*scale,x0+buttonWidth-4*scale,by+32*scale};
                const auto fill=liveMotion ? fills[i].value : double(hovered==i);
                g.Round(r,6,motion::MixColor(ui::Field,ui::Accent,mode==Action::All && liveMotion ? fill*.3 : fill));
            }
            if (mode==Action::All && liveMotion && hovered>=0 && HasArea(modeChip.current)) {
                const auto chip=modeChip.current;
                g.Round({float(chip.left-pane.bounds.left)+4*scale,by+4*scale,
                    float(chip.right-pane.bounds.left)-4*scale,by+32*scale},6,ui::Accent);
            }
            for (int i=0;i<int(std::size(Actions));++i) {
                const float x0=bx+i*buttonWidth;
                g.Label(Labels[i],{x0+12*scale,by+4*scale,x0+buttonWidth,by+32*scale});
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
            for (auto rect : windows) {
                if (PtInRect(&rect, point)) { selected = rect; break; }
            }
        }
        bar = {};
        if (placed && !dragging && (mode == Action::Region || mode == Action::All || mode == Action::Window)) {
            const POINT corner{selected.right-1, selected.bottom-1};
            for (const auto pane : panes) {
                if (!PtInRect(&pane->bounds,corner)) continue;
                const auto required=MonitorPixels({0,0,0,0},pane->dpi,{0,0,float(ToolbarWidth+16),52});
                if (Width(pane->bounds)>=required.right && Height(pane->bounds)>=required.bottom)
                    bar=Toolbar(selected,*pane);
                break;
            }
        }
        if (desktop && (!placed || dragging) && (point.x != samplePoint.x || point.y != samplePoint.y)) {
            color = {};
            for (const auto pane : panes) if (PtInRect(&pane->bounds, point)) {
                color = ColorRows(desktop->Crop(PixelRect(point, point)));
                break;
            }
            samplePoint = point;
        }
        if (liveMotion) RetargetMotion();
        for (auto& pane : panes) Paint(*pane);
    }

    void Press(HWND hwnd, POINT p) {
        pressed = ToolbarHit(bar, p);
        start = MeasurementPoint({std::clamp(p.x,bounds.left,bounds.right-1),
            std::clamp(p.y,bounds.top,bounds.bottom-1)});
        original = selected;
        if (pressed < 0 && mode != Action::Color && mode != Action::Window) {
            dragEdge = placed ? DragTarget(selected, p) : 0;
            dragging = true;
            SetCapture(hwnd);
        }
        Move(p);
    }

    void Release(HWND hwnd, POINT p) {
        Move(p);
        const int hit = ToolbarHit(bar, p);
        if (pressed >= 0) {
            if (pressed == hit) Confirm(Actions[hit]);
            pressed = -1;
            return;
        }
        if (mode == Action::Color) { if (HasArea(selected)) Confirm(mode); return; }
        if (!dragging && mode != Action::Window) return;
        if (!placed && dragging && !dragEdge && abs(start.x-p.x) < 3 && abs(start.y-p.y) < 3 &&
            (mode == Action::Region || mode == Action::All) && HasArea(original)) selected = original;
        dragging = false;
        placed = HasArea(selected);
        if (GetCapture() == hwnd) ReleaseCapture();
        if (placed && (mode==Action::Measure || (!adjust && (mode==Action::Region || mode==Action::Ocr))))
            Confirm(mode);
        else Move(p);
    }

    void Confirm(Action action) {
        if (!HasArea(selected)) return;
        result = {selected,action,start,point};
        done = true;
    }

    void Key(WPARAM key, bool shift = false, bool control = false) {
        if (key == VK_ESCAPE) { done = true; return; }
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
            if (message == WM_LBUTTONDOWN) state->Press(hwnd, position);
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
    if (state.desktop && (state.mode == Action::Window || state.mode == Action::Region || state.mode == Action::All)) {
        EnumWindows([](HWND hwnd, LPARAM data) -> BOOL {
            auto& selector = *reinterpret_cast<Selector*>(data);
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd) || hwnd == GetShellWindow() ||
                (GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_NOACTIVATE)) return TRUE;
            DWORD cloaked{};
            if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked) return TRUE;
            RECT rect{}, clipped{};
            if ((SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &rect, sizeof(rect))) ||
                GetWindowRect(hwnd, &rect)) && IntersectRect(&clipped, &rect, &selector.bounds))
                selector.windows.push_back(clipped);
            return TRUE;
        }, reinterpret_cast<LPARAM>(&state));
    }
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

RECT PreviousRegion(RECT previous,RECT desktop) {
    RECT region{};
    IntersectRect(&region,&previous,&desktop);
    return region;
}
Selection Select(Desktop& desktop, Action mode,RECT initial) {
    Selector selector(mode,Settings(),initial);
    selector.desktop = &desktop;
    selector.controlHeld = GetKeyState(VK_CONTROL) < 0;
    Open(selector, desktop);
    selector.StartMotion();
    HWND active{};
    for (auto& pane : selector.panes) {
        ShowWindow(pane->window, SW_SHOWNA);
        if (PtInRect(&pane->bounds, selector.point)) active = pane->window;
    }
    if (!active && !selector.panes.empty()) active = selector.panes.front()->window;
    if (active) SetForegroundWindow(active);
    MSG message{};
    while (!selector.done) {
        const int received = GetMessageW(&message, nullptr, 0, 0);
        if (received <= 0) {
            if (!received) PostQuitMessage(static_cast<int>(message.wParam));
            break;
        }
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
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
