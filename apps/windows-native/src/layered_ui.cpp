#include "layered_ui.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <filesystem>

namespace ws::ui {
namespace {
float Distance(float x, float y, const RoundedPanel& panel) {
    const float halfWidth=Width(panel.box)*.5f, halfHeight=Height(panel.box)*.5f;
    const float r=std::min({panel.radius,halfWidth,halfHeight});
    const float dx=std::abs(x-(panel.box.left+halfWidth))-halfWidth+r;
    const float dy=std::abs(y-(panel.box.top+halfHeight))-halfHeight+r;
    // The interior only needs the distance to the nearer edge.
    if (dx<=0 || dy<=0) return std::max(dx,dy)-r;
    return std::sqrt(dx*dx+dy*dy)-r;
}
float Coverage(float distance) { return std::clamp(.5f-distance,0.f,1.f); }
BYTE Quantize(float value) { return BYTE(std::lround(value)); }
unsigned Multiply(unsigned channel, unsigned alpha) { return (channel*alpha+127)/255; }

Image Surface(UINT width, UINT height) {
    return {width,height,std::vector<BYTE>(size_t(width)*height*4)};
}
size_t Offset(const Image& image, int x, int y) { return (size_t(y)*image.width+x)*4; }

void PresentImage(HWND window, const Image& image, const POINT* position, BYTE opacity) {
    struct Dib {
        HDC dc=CreateCompatibleDC(nullptr);
        HBITMAP bitmap{};
        HGDIOBJ previous{};
        ~Dib() {
            if (previous) SelectObject(dc,previous);
            if (bitmap) DeleteObject(bitmap);
            if (dc) DeleteDC(dc);
        }
    } dib;
    if (!dib.dc) Check(E_FAIL);
    BITMAPINFO info{};
    info.bmiHeader={sizeof(BITMAPINFOHEADER),LONG(image.width),-LONG(image.height),1,32,BI_RGB};
    void* pixels{};
    dib.bitmap=CreateDIBSection(dib.dc,&info,DIB_RGB_COLORS,&pixels,nullptr,0);
    if (!dib.bitmap) Check(E_FAIL);
    dib.previous=SelectObject(dib.dc,dib.bitmap);
    if (!dib.previous) Check(E_FAIL);
    std::memcpy(pixels,image.pixels.data(),image.pixels.size());
    SIZE size{LONG(image.width),LONG(image.height)};
    POINT origin=position ? *position : POINT{}, source{};
    BLENDFUNCTION blend{AC_SRC_OVER,0,opacity,AC_SRC_ALPHA};
    if (!UpdateLayeredWindow(window,nullptr,position ? &origin : nullptr,&size,dib.dc,&source,0,&blend,ULW_ALPHA))
        Check(HRESULT_FROM_WIN32(GetLastError()));
}
}

int ShadowMargin(UINT dpi) { return MulDiv(12,dpi,96); }

bool PanelHit(POINT point, std::span<const RoundedPanel> panels) {
    for (const auto& panel : panels)
        if (PtInRect(&panel.box,point) && Distance(point.x+.5f,point.y+.5f,panel)<=0) return true;
    return false;
}

RoundedFrame RoundFrame(const Image& content, std::span<const RoundedPanel> panels, int margin) {
    const UINT w=content.width+2*margin, h=content.height+2*margin;
    RoundedFrame frame{Surface(w,h),Surface(w,h)};
    for (const auto& panel : panels) {
        for (int y=panel.box.top-margin; y<panel.box.bottom+margin; ++y) {
            for (int x=panel.box.left-margin; x<panel.box.right+margin; ++x) {
                const float d=Distance(x+.5f,y+.5f,panel);
                const float coverage=Coverage(d);
                const auto dst=Offset(frame.face,x+margin,y+margin);
                if (coverage>0 && PtInRect(&panel.box,{x,y})) {
                    const auto src=Offset(content,x,y);
                    const float border=(coverage-Coverage(d+1))*.20f;
                    // Apply coverage once, after drawing content and the one-pixel border.
                    for (unsigned c=0; c<3; ++c)
                        frame.face.pixels[dst+c]=Quantize(content.pixels[src+c]*(coverage-border)+255*border);
                    frame.face.pixels[dst+3]=Quantize(coverage*255);
                }
                if (coverage==1) continue;
                const float falloff=std::clamp(1-d/float(margin),0.f,1.f);
                const unsigned alpha=Quantize(62*falloff*falloff);
                auto* shadow=frame.shadow.pixels.data()+dst;
                if (alpha<=shadow[3]) continue;
                shadow[0]=BYTE(Multiply(40,alpha));
                shadow[1]=BYTE(Multiply(26,alpha));
                shadow[2]=BYTE(Multiply(18,alpha));
                shadow[3]=BYTE(alpha);
            }
        }
    }
    return frame;
}

Image CompositeFrame(const RoundedFrame& frame, DWORD rgb) {
    Image result=frame.face;
    for (size_t i=0; i<result.pixels.size(); i+=4) {
        for (unsigned c=0; c<3; ++c) {
            const unsigned background=(rgb>>(8*c))&255;
            const unsigned behind=frame.shadow.pixels[i+c]+Multiply(background,255-frame.shadow.pixels[i+3]);
            result.pixels[i+c]=BYTE(frame.face.pixels[i+c]+Multiply(behind,255-frame.face.pixels[i+3]));
        }
        result.pixels[i+3]=255;
    }
    return result;
}

Image PanelShadow(const RoundedPanel& panel, int margin) {
    auto shadow=Surface(Width(panel.box)+2*margin,Height(panel.box)+2*margin);
    for (int y=-margin;y<Height(panel.box)+margin;++y) {
        const int inset=int(std::ceil(panel.radius));
        for (int x=-margin;x<Width(panel.box)+margin;++x) {
            if (y>=inset && y<Height(panel.box)-inset && x>=inset && x<Width(panel.box)-inset) {
                x=Width(panel.box)-inset-1;
                continue;
            }
            const float distance=Distance(x+.5f,y+.5f,panel);
            const float falloff=std::clamp(1-distance/margin,0.f,1.f);
            if (distance>=0) shadow.pixels[Offset(shadow,x+margin,y+margin)+3]=Quantize(105*falloff*falloff);
        }
    }
    return shadow;
}

LayeredWindow::~LayeredWindow() { if (shadow_) DestroyWindow(shadow_); }

void LayeredWindow::Present(HWND window, const RoundedFrame& frame, const POINT* position, BYTE opacity) {
    PresentImage(window,frame.face,position,opacity);
    PresentShadow(window,frame.shadow,0,true,opacity);
}

void LayeredWindow::PresentShadow(HWND window, const Image& shadow, int margin, bool excludeFromCapture, BYTE opacity) {
    // A separate, mouse-transparent window lets shadow pixels pass clicks to other processes.
    if (!shadow_) {
        shadow_=CreateWindowExW(WS_EX_LAYERED|WS_EX_TRANSPARENT|WS_EX_TOPMOST|WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE,
            L"STATIC",L"",WS_POPUP,0,0,0,0,GetWindow(window,GW_OWNER),nullptr,GetModuleHandleW(nullptr),nullptr);
        if (!shadow_) Check(HRESULT_FROM_WIN32(GetLastError()));
        if (excludeFromCapture) SetWindowDisplayAffinity(shadow_,WDA_EXCLUDEFROMCAPTURE);
    }
    margin_=margin;
    RECT bounds{};
    GetWindowRect(window,&bounds);
    const POINT origin{bounds.left-margin_,bounds.top-margin_};
    PresentImage(shadow_,shadow,&origin,opacity);
    Follow(window);
}

void LayeredWindow::Follow(HWND window) const {
    if (!shadow_) return;
    RECT bounds{};
    if (GetWindowRect(window,&bounds))
        SetWindowPos(shadow_,window,bounds.left-margin_,bounds.top-margin_,0,0,SWP_NOACTIVATE|SWP_NOSIZE|SWP_NOOWNERZORDER|
            (IsWindowVisible(window) ? SWP_SHOWWINDOW : SWP_HIDEWINDOW));
}

void CheckCornerFrame(const RoundedFrame& frame, std::span<const RoundedPanel> panels,
    std::span<const DWORD> colors, int margin, PCWSTR report, PCWSTR name) {
    constexpr DWORD backgrounds[]{0xE6EBF2,0xFFFFFF,0x181A20};
    for (const auto* layer : {&frame.face,&frame.shadow})
        for (size_t i=0; i<layer->pixels.size(); i+=4)
            for (unsigned c=0; c<3; ++c)
                if (layer->pixels[i+c]>layer->pixels[i+3]) Check(E_FAIL);
    auto folder=std::filesystem::path(report).parent_path()/L"corner-proof";
    std::filesystem::create_directories(folder);
    for (const auto background : backgrounds) {
        const auto composite=CompositeFrame(frame,background);
        for (size_t p=0; p<panels.size(); ++p) {
            const auto box=panels[p].box;
            const int edge=int(std::ceil(std::min(panels[p].radius,Height(box)*.5f)));
            unsigned transitions{};
            for (int y=0; y<edge; ++y) for (int x=0; x<edge; ++x) {
                const auto topLeft=Offset(frame.face,box.left+x+margin,box.top+y+margin);
                const BYTE alpha=frame.face.pixels[topLeft+3];
                if (alpha>0 && alpha<255) ++transitions;
                for (const int yy : {box.top+y,box.bottom-1-y}) for (const int xx : {box.left+x,box.right-1-x}) {
                    const auto i=Offset(frame.face,xx+margin,yy+margin);
                    if (frame.face.pixels[i+3]!=alpha) Check(E_FAIL);
                    for (unsigned c=0; c<3; ++c) {
                        const unsigned material=(colors[p]>>(8*c))&255;
                        // Controls can change the panel color inside the opaque area.
                        // At the transition the border can brighten the face, but cannot darken it.
                        const unsigned base=Multiply(material,alpha);
                        const unsigned bg=(background>>(8*c))&255;
                        const unsigned shadowAlpha=frame.shadow.pixels[i+3];
                        const unsigned behind=frame.shadow.pixels[i+c]+Multiply(bg,255-shadowAlpha);
                        if (alpha>0 && alpha<255 && (unsigned(frame.face.pixels[i+c])+2<base ||
                            unsigned(composite.pixels[i+c])+2<base+Multiply(behind,255-alpha))) Check(E_FAIL);
                        if (!alpha && composite.pixels[i+c]!=behind) Check(E_FAIL);
                    }
                }
            }
            if (!transitions) Check(E_FAIL);
        }
        if (background==0xFFFFFF) continue;
        const auto save=[&](const Image& image, PCWSTR view) {
            const auto path=folder/(std::wstring(name)+(background==0xE6EBF2 ? L"-light-" : L"-dark-")+view+L".png");
            const auto bytes=EncodePng(image);
            Handle file(CreateFileW(path.c_str(),GENERIC_WRITE,0,nullptr,CREATE_ALWAYS,FILE_ATTRIBUTE_NORMAL,nullptr));
            DWORD written{};
            if (!file || !WriteFile(file.value,bytes.data(),DWORD(bytes.size()),&written,nullptr) ||
                written!=bytes.size()) Check(E_FAIL);
        };
        save(composite,L"full");
        constexpr int crop=32, zoom=4;
        const auto first=panels.front().box;
        Image corner=Surface(crop*zoom,crop*zoom);
        for (int y=0; y<crop*zoom; ++y) for (int x=0; x<crop*zoom; ++x) {
            const auto src=Offset(composite,first.left+margin/2+x/zoom,first.top+margin/2+y/zoom);
            std::memcpy(corner.pixels.data()+Offset(corner,x,y),composite.pixels.data()+src,4);
        }
        save(corner,L"corner-4x");
    }
}
}
