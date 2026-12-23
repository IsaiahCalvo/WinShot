#include "settings.hpp"
#include <algorithm>
#include <cmath>
#include <dwmapi.h>

namespace ws {
namespace {
void TrimCorners(Image& image, HWND window, RECT area) {
    RECT frame{};
    if (!GetWindowRect(window,&frame) || IsZoomed(window)) return;
    const auto region=CreateRectRgn(0,0,0,0);
    if (!region) Check(E_OUTOFMEMORY);
    struct Release { HRGN value; ~Release() { DeleteObject(value); } } release{region};
    const bool shaped=GetWindowRgn(window,region)!=ERROR;
    DWM_WINDOW_CORNER_PREFERENCE preference{};
    const auto style=GetWindowLongPtrW(window,GWL_STYLE);
    if (!shaped && (FAILED(DwmGetWindowAttribute(window,DWMWA_WINDOW_CORNER_PREFERENCE,&preference,sizeof(preference))) ||
        preference==DWMWCP_DONOTROUND || (preference==DWMWCP_DEFAULT && !(style&WS_CAPTION)))) return;
    const int radius=MulDiv(preference==DWMWCP_ROUNDSMALL ? 4 : 8,int(GetDpiForWindow(window)),96);
    const int limit=shaped ? 64 : radius;
    // Respect a custom window region. Limit trimming to corners so interior holes and edges stay intact.
    for (int y=0;y<std::min(limit,Height(area)/2);++y) {
        for (int x=0;x<std::min(limit,Width(area)/2);++x) {
            for (int u : {x,Width(area)-1-x}) for (int v : {y,Height(area)-1-y}) {
                if (shaped ? PtInRegion(region,area.left-frame.left+u,area.top-frame.top+v)!=FALSE :
                    std::hypot(radius-x-.5,radius-y-.5)<=radius) continue;
                const auto col=UINT(size_t(u)*image.width/Width(area));
                const auto row=UINT(size_t(v)*image.height/Height(area));
                memset(image.pixels.data()+(size_t(row)*image.width+col)*4,0,4);
            }
        }
    }
}

Image Wallpaper() {
    wchar_t path[MAX_PATH]{};
    if (SystemParametersInfoW(SPI_GETDESKWALLPAPER,MAX_PATH,path,0) && *path) {
        try { return DecodeLocalImage(path); } catch (...) {}
    }
    const auto color=GetSysColor(COLOR_DESKTOP);
    return {1,1,{GetBValue(color),GetGValue(color),GetRValue(color),255}};
}
}

Image FrameScreenshot(Image source,HWND window,RECT area,const NativeSettings& settings) {
    if (window && settings.trimWindowShadow) TrimCorners(source,window,area);
    const bool wallpaper=window && settings.windowBackground;
    if (!wallpaper && !settings.screenshotBackground) return source;

    constexpr UINT colors[]{0x86CEFA,0xFF8066,0x292C35,0xFFFFFF};
    const auto color=colors[settings.backgroundColor];
    const UINT pad=wallpaper ? 16u<<settings.windowPadding : 32u;
    Image output{source.width+2*pad,source.height+2*pad,{}};
    output.pixels.resize(size_t(output.width)*output.height*4);
    const auto paper=wallpaper ? Wallpaper() : Image{};
    const double scale=wallpaper ? std::min(double(paper.width)/output.width,double(paper.height)/output.height) : 0;
    for (UINT y=0;y<output.height;++y) {
        auto* pixel=output.pixels.data()+size_t(y)*output.width*4;
        for (UINT x=0;x<output.width;++x,pixel+=4) {
            if (x>=pad && y>=pad && x<source.width+pad && y<source.height+pad) {
                const auto* src=source.pixels.data()+(size_t(y-pad)*source.width+x-pad)*4;
                if (src[3]) { memcpy(pixel,src,4); continue; }
            }
            if (wallpaper) {
                const auto u=UINT((paper.width-output.width*scale)*.5+x*scale);
                const auto v=UINT((paper.height-output.height*scale)*.5+y*scale);
                memcpy(pixel,paper.pixels.data()+(size_t(v)*paper.width+u)*4,3);
            } else {
                pixel[0]=BYTE(color); pixel[1]=BYTE(color>>8); pixel[2]=BYTE(color>>16);
            }
            pixel[3]=255;
            if (settings.backgroundShadow) {
                const int dx=std::max({0,int(pad)-int(x),int(x)-int(source.width+pad)+1});
                const int dy=std::max({0,int(pad)+4-int(y),int(y)-int(source.height+pad)-3});
                const int weight=std::max(0,144-dx*dx-dy*dy);
                for (int c=0;c<3;++c) pixel[c]=BYTE(pixel[c]*(432-weight)/432);
            }
        }
    }
    return output;
}
}
