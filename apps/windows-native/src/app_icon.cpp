#include "native.hpp"
#include "resource.h"

namespace ws {
HICON AppIcon(int width, int height) {
    return static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APPICON),
        IMAGE_ICON, width, height, LR_SHARED));
}

void SetAppWindowIcons(HWND window) {
    const auto dpi = GetDpiForWindow(window);
    SendMessageW(window, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(
        AppIcon(GetSystemMetricsForDpi(SM_CXSMICON,dpi), GetSystemMetricsForDpi(SM_CYSMICON,dpi))));
    SendMessageW(window, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(
        AppIcon(GetSystemMetricsForDpi(SM_CXICON,dpi), GetSystemMetricsForDpi(SM_CYICON,dpi))));
}

Image AppIconPixels(unsigned size) {
    Image image{size,size,std::vector<BYTE>(size_t(size)*size*4)};
    BITMAPINFO dib{};
    dib.bmiHeader={sizeof(BITMAPINFOHEADER),LONG(size),-LONG(size),1,32,BI_RGB};
    const auto dc=CreateCompatibleDC(nullptr);
    void* pixels{};
    const auto bitmap=CreateDIBSection(dc,&dib,DIB_RGB_COLORS,&pixels,nullptr,0);
    if (!dc || !bitmap) {
        if (bitmap) DeleteObject(bitmap);
        if (dc) DeleteDC(dc);
        Check(E_OUTOFMEMORY);
    }
    const auto old=SelectObject(dc,bitmap);
    memset(pixels,0,image.pixels.size());
    const auto icon=AppIcon(int(size),int(size));
    const auto drawn=icon && DrawIconEx(dc,0,0,icon,int(size),int(size),0,nullptr,DI_NORMAL);
    if (drawn) memcpy(image.pixels.data(),pixels,image.pixels.size());
    SelectObject(dc,old);
    DeleteObject(bitmap);
    DeleteDC(dc);
    if (!drawn) Check(E_FAIL);
    return image;
}

void TestAppIcon() {
    const auto instance=GetModuleHandleW(nullptr);
    const auto group=FindResourceW(instance,MAKEINTRESOURCEW(IDI_APPICON),RT_GROUP_ICON);
    if (!group) Check(E_FAIL);
    const auto bytes=static_cast<const BYTE*>(LockResource(LoadResource(instance,group)));
    const auto length=SizeofResource(instance,group);
    for (const unsigned size : {16u,32u,48u,256u}) {
        bool exact{};
        for (DWORD offset=6; bytes && offset+14<=length; offset+=14) {
            if ((bytes[offset] ? bytes[offset] : 256u)!=size ||
                (bytes[offset+1] ? bytes[offset+1] : 256u)!=size) continue;
            WORD id{};
            memcpy(&id,bytes+offset+12,sizeof(id));
            exact=FindResourceW(instance,MAKEINTRESOURCEW(id),RT_ICON)!=nullptr;
            break;
        }
        if (!exact) Check(E_FAIL);
        const auto image=AppIconPixels(size);
        bool visible{};
        for (size_t i=3;i<image.pixels.size();i+=4) visible |= image.pixels[i]!=0;
        if (!visible) Check(E_FAIL);
    }
}
}
