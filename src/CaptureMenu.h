#pragma once
#include <cmath>
#include <cstdlib>
#include <algorithm>
#include <vector>
#pragma comment(lib,"gdi32.lib")
#pragma comment(lib,"msimg32.lib")

namespace capture_menu {
#define CAPTURE_ICON(key, path) inline constexpr char key[]=path;
#include "CaptureIcons.inc"
#undef CAPTURE_ICON

// Rasterize round-capped strokes directly into a tiny premultiplied DIB.
// The tray host can draw at monitor DPI without loading a UI framework.
inline void Draw(HDC dc, RECT& box, const char* path, bool disabled=false) {
    const int size=MulDiv(18,box.bottom-box.top,29);
    if (size<=0) return;
    BITMAPINFO dib{{sizeof(BITMAPINFOHEADER),size,-size,1,32,BI_RGB}};
    void* data{};
    HBITMAP bitmap=CreateDIBSection(dc,&dib,DIB_RGB_COLORS,&data,nullptr,0);
    if (!bitmap) return;
    auto pixels=static_cast<DWORD*>(data);
    std::fill_n(pixels,size*size,0u);
    const double scale=size/24.;
    double x{},y{};
    while (*path) {
        const bool move=*path=='M';
        if (move) ++path;
        char* end{};
        const double nx=strtol(path,&end,10)*scale;
        const double ny=strtol(end,&end,10)*scale;
        path=end;
        while (*path==' ') ++path;
        const double dx=nx-x,dy=ny-y,length=dx*dx+dy*dy;
        if (!move && length>0) {
            for (int j=0;j<size;++j) for (int i=0;i<size;++i) {
                const double u=i+.5-x,v=j+.5-y;
                const double t=std::clamp((u*dx+v*dy)/length,0.,1.);
                const double d=std::sqrt((u-t*dx)*(u-t*dx)+(v-t*dy)*(v-t*dy));
                const DWORD alpha=DWORD(std::clamp(.95*scale+.5-d,0.,1.)*(disabled ? 110 : 235));
                auto& pixel=pixels[j*size+i];
                pixel=(std::max)(pixel,alpha*0x01010101u);
            }
        }
        x=nx; y=ny;
    }
    if (auto memory=CreateCompatibleDC(dc)) {
        const auto old=SelectObject(memory,bitmap);
        AlphaBlend(dc,box.left,box.top+(box.bottom-box.top-size)/2,size,size,
            memory,0,0,size,size,{AC_SRC_OVER,0,255,AC_SRC_ALPHA});
        SelectObject(memory,old);
        DeleteDC(memory);
    }
    DeleteObject(bitmap);
    box.left+=size+size/2;
}
}
