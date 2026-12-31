#include "native.hpp"
#include "settings.hpp"
#include "rust_core.hpp"
#include <d2d1_1.h>
#include <d3d11_4.h>
#include <dxgi1_5.h>
#include <wincodec.h>
#include <algorithm>
#include <future>
#include <roapi.h>
#include <cmath>
#include <cstring>
#include <cwchar>
#include <string_view>

namespace ws {
namespace {
HRESULT OpenDuplication(Display& display) {
    auto result=display.output->DuplicateOutput(display.device.Get(),&display.duplication);
    ComPtr<IDXGIOutput5> modern;
    if (result==DXGI_ERROR_UNSUPPORTED && SUCCEEDED(display.output.As(&modern))) {
        constexpr DXGI_FORMAT format=DXGI_FORMAT_B8G8R8A8_UNORM;
        result=modern->DuplicateOutput1(display.device.Get(),0,1,&format,&display.duplication);
    }
    return result;
}
}
ComPtr<ID3D11Texture2D> Texture(ID3D11Device* device, UINT width, UINT height,
    DXGI_FORMAT format, UINT bind, D3D11_USAGE usage, UINT cpu) {
    D3D11_TEXTURE2D_DESC desc{width, height, 1, 1, format, {1, 0}, usage, bind, cpu, 0};
    ComPtr<ID3D11Texture2D> result;
    Check(device->CreateTexture2D(&desc, nullptr, &result));
    return result;
}

void Desktop::Initialize() {
    Desktop next;
    ComPtr<IDXGIFactory1> factory;
    Check(CreateDXGIFactory1(IID_PPV_ARGS(&factory)));
    for (UINT a = 0; ; ++a) {
        ComPtr<IDXGIAdapter1> adapter;
        HRESULT hr = factory->EnumAdapters1(a, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND) break;
        Check(hr);
        ComPtr<ID3D11Device> device;
        ComPtr<ID3D11DeviceContext> context;
        for (UINT o = 0; ; ++o) {
            ComPtr<IDXGIOutput> output;
            hr = adapter->EnumOutputs(o, &output);
            if (hr == DXGI_ERROR_NOT_FOUND) break;
            Check(hr);
            DXGI_OUTPUT_DESC desc{};
            Check(output->GetDesc(&desc));
            if (!desc.AttachedToDesktop) continue;
            if (!device) {
                Check(D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
                    D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                    nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &context));
                ComPtr<ID3D11Multithread> multithread;
                Check(context.As(&multithread));
                multithread->SetMultithreadProtected(TRUE);
            }
            Display display;
            display.bounds = desc.DesktopCoordinates;
            display.monitor = desc.Monitor;
            display.dpi = MonitorDpi(desc.Monitor);
            display.rotation = desc.Rotation;
            display.device = device;
            display.context = context;
            Check(output.As(&display.output));
            display.duplicationError=OpenDuplication(display);
            RECT merged{};
            UnionRect(&merged, &next.bounds, &display.bounds);
            next.bounds = merged;
            next.displays.push_back(std::move(display));
        }
    }
    if (next.displays.empty()) Check(DXGI_ERROR_NOT_FOUND);
    *this = std::move(next);
}

namespace {
void Rotate(Display& display, ID3D11Texture2D* source) {
    ComPtr<ID2D1Factory1> factory;
    ComPtr<IDXGIDevice> dxgi;
    ComPtr<ID2D1Device> device;
    ComPtr<ID2D1DeviceContext> context;
    Check(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, IID_PPV_ARGS(&factory)));
    Check(display.device.As(&dxgi));
    Check(factory->CreateDevice(dxgi.Get(), &device));
    Check(device->CreateDeviceContext(D2D1_DEVICE_CONTEXT_OPTIONS_NONE, &context));

    ComPtr<IDXGISurface> sourceSurface, targetSurface;
    Check(source->QueryInterface(IID_PPV_ARGS(&sourceSurface)));
    Check(display.snapshot.As(&targetSurface));
    auto props = D2D1::BitmapProperties1(D2D1_BITMAP_OPTIONS_NONE,
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_IGNORE), 96, 96);
    ComPtr<ID2D1Bitmap1> bitmap, target;
    Check(context->CreateBitmapFromDxgiSurface(sourceSurface.Get(), &props, &bitmap));
    props.bitmapOptions = D2D1_BITMAP_OPTIONS_TARGET;
    Check(context->CreateBitmapFromDxgiSurface(targetSurface.Get(), &props, &target));
    context->SetTarget(target.Get());

    const auto w = static_cast<float>(Width(display.bounds));
    const auto h = static_cast<float>(Height(display.bounds));
    D2D1_MATRIX_3X2_F transform = D2D1::Matrix3x2F::Identity();
    switch (display.rotation) {
    case DXGI_MODE_ROTATION_ROTATE90: transform = {0, 1, -1, 0, w, 0}; break;
    case DXGI_MODE_ROTATION_ROTATE180: transform = {-1, 0, 0, -1, w, h}; break;
    case DXGI_MODE_ROTATION_ROTATE270: transform = {0, -1, 1, 0, 0, h}; break;
    }
    context->BeginDraw();
    context->SetTransform(transform);
    context->DrawBitmap(bitmap.Get(), nullptr, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
    Check(context->EndDraw());
}

void CacheFrame(Display& display, ID3D11Texture2D* acquired) {
    constexpr UINT bind = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    if (!display.snapshot || !display.backend || std::string_view(display.backend) != "dxgi") {
        display.snapshot = Texture(display.device.Get(), Width(display.bounds),
            Height(display.bounds), DXGI_FORMAT_B8G8R8A8_UNORM, bind);
    }
    if (display.rotation <= DXGI_MODE_ROTATION_IDENTITY) {
        display.context->CopyResource(display.snapshot.Get(), acquired);
        return;
    }
    D3D11_TEXTURE2D_DESC desc{};
    acquired->GetDesc(&desc);
    auto source = Texture(display.device.Get(), desc.Width, desc.Height, desc.Format, bind);
    display.context->CopyResource(source.Get(), acquired);
    Rotate(display, source.Get());
}

struct GlobalBlock {
    HGLOBAL value{};
    explicit GlobalBlock(size_t bytes) : value(GlobalAlloc(GMEM_MOVEABLE, bytes)) {
        if (!value) Check(E_OUTOFMEMORY);
    }
    ~GlobalBlock() { if (value) GlobalFree(value); }
    void Fill(const void* head, size_t headSize, const void* data = nullptr, size_t dataSize = 0) {
        auto memory = static_cast<unsigned char*>(GlobalLock(value));
        if (!memory) Check(HRESULT_FROM_WIN32(GetLastError()));
        memcpy(memory, head, headSize);
        if (dataSize) memcpy(memory + headSize, data, dataSize);
        GlobalUnlock(value);
    }
    void Transfer(UINT format) {
        if (!SetClipboardData(format, value)) Check(HRESULT_FROM_WIN32(GetLastError()));
        value = nullptr;
    }
};
struct Clipboard {
    explicit Clipboard(HWND owner) {
        if (!OpenClipboard(owner)) Check(HRESULT_FROM_WIN32(GetLastError()));
        if (!EmptyClipboard()) {
            const auto error = GetLastError();
            CloseClipboard();
            Check(HRESULT_FROM_WIN32(error));
        }
    }
    ~Clipboard() { CloseClipboard(); }
};
}

static std::vector<std::uint8_t> EncodeWic(const Image& image,bool jpeg) {
    ComPtr<IWICImagingFactory> factory;
    Check(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)));
    ComPtr<IStream> stream;
    Check(CreateStreamOnHGlobal(nullptr, TRUE, &stream));
    ComPtr<IWICBitmapEncoder> encoder;
    ComPtr<IWICBitmapFrameEncode> frame;
    Check(factory->CreateEncoder(jpeg ? GUID_ContainerFormatJpeg : GUID_ContainerFormatPng, nullptr, &encoder));
    Check(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache));
    Check(encoder->CreateNewFrame(&frame, nullptr));
    Check(frame->Initialize(nullptr));
    Check(frame->SetSize(image.width, image.height));
    const auto expected=jpeg ? GUID_WICPixelFormat24bppBGR : GUID_WICPixelFormat32bppBGRA;
    auto format=expected;
    Check(frame->SetPixelFormat(&format));
    if (format!=expected) Check(WINCODEC_ERR_UNSUPPORTEDPIXELFORMAT);
    if (jpeg) {
        ComPtr<IWICBitmap> bitmap;
        Check(factory->CreateBitmapFromMemory(image.width,image.height,GUID_WICPixelFormat32bppBGRA,
            image.width*4,static_cast<UINT>(image.pixels.size()),const_cast<BYTE*>(image.pixels.data()),&bitmap));
        ComPtr<IWICFormatConverter> converter;
        Check(factory->CreateFormatConverter(&converter));
        Check(converter->Initialize(bitmap.Get(),expected,WICBitmapDitherTypeNone,nullptr,0,WICBitmapPaletteTypeCustom));
        Check(frame->WriteSource(converter.Get(),nullptr));
    } else Check(frame->WritePixels(image.height,image.width*4,static_cast<UINT>(image.pixels.size()),
        const_cast<BYTE*>(image.pixels.data())));
    Check(frame->Commit());
    Check(encoder->Commit());
    STATSTG stat{};
    Check(stream->Stat(&stat, STATFLAG_NONAME));
    if (stat.cbSize.HighPart) Check(E_OUTOFMEMORY);
    std::vector<std::uint8_t> result(stat.cbSize.LowPart);
    Check(stream->Seek({}, STREAM_SEEK_SET, nullptr));
    ULONG read{};
    Check(stream->Read(result.data(), stat.cbSize.LowPart, &read));
    if (read != result.size()) Check(E_FAIL);
    return result;
}
std::vector<std::uint8_t> EncodeJpeg(const Image& image) { return EncodeWic(image,true); }
namespace {
void CompositeCursor(Image& image,RECT crop,const CURSORINFO& cursor) {
    if (!(cursor.flags&CURSOR_SHOWING) || !cursor.hCursor || image.pixels.empty()) return;
    struct IconBitmaps {
        ICONINFO info{};
        ~IconBitmaps() { DeleteObject(info.hbmColor); DeleteObject(info.hbmMask); }
    } icon;
    if (!GetIconInfo(cursor.hCursor,&icon.info)) return;
    BITMAP dimensions{};
    const auto color=icon.info.hbmColor;
    if (!GetObjectW(color ? color : icon.info.hbmMask,sizeof(dimensions),&dimensions)) return;
    const LONG width=dimensions.bmWidth,height=dimensions.bmHeight/(color ? 1 : 2);
    const LONG left=cursor.ptScreenPos.x-LONG(icon.info.xHotspot),top=cursor.ptScreenPos.y-LONG(icon.info.yHotspot);
    RECT visible{};
    const RECT bounds{left,top,left+width,top+height};
    if (!IntersectRect(&visible,&bounds,&crop)) return;

    struct Surface {
        HDC dc=CreateCompatibleDC(nullptr);
        HGDIOBJ bitmap{},previous{};
        ~Surface() {
            if (previous && previous!=HGDI_ERROR) SelectObject(dc,previous);
            if (bitmap) DeleteObject(bitmap);
            if (dc) DeleteDC(dc);
        }
    } surface;
    if (!surface.dc) Check(E_OUTOFMEMORY);
    const LONG w=Width(visible),h=Height(visible);
    const BITMAPINFO info{{sizeof(BITMAPINFOHEADER),w,-h,1,32,BI_RGB},{}};
    void* bits{};
    surface.bitmap=CreateDIBSection(surface.dc,&info,DIB_RGB_COLORS,&bits,nullptr,0);
    if (!surface.bitmap || !bits) Check(E_OUTOFMEMORY);
    surface.previous=SelectObject(surface.dc,surface.bitmap);
    if (!surface.previous || surface.previous==HGDI_ERROR) Check(E_FAIL);
    const auto source=image.pixels.data()+4*(size_t(visible.top-crop.top)*image.width+visible.left-crop.left);
    const auto buffer=static_cast<BYTE*>(bits);
    for (LONG y=0;y<h;++y) memcpy(buffer+size_t(y)*w*4,source+size_t(y)*image.width*4,size_t(w)*4);
    if (!DrawIconEx(surface.dc,left-visible.left,top-visible.top,cursor.hCursor,width,height,0,nullptr,DI_NORMAL))
        return;
    GdiFlush();
    for (LONG y=0;y<h;++y) {
        auto row=source+size_t(y)*image.width*4;
        memcpy(row,buffer+size_t(y)*w*4,size_t(w)*4);
        for (LONG x=0;x<w;++x) row[x*4+3]=255;
    }
}
}
Image Desktop::Screenshot(RECT area,bool downscale,bool cursor,const CURSORINFO* sampledCursor) const {
    auto image=Crop(area);
    if (cursor) {
        CURSORINFO current{sizeof(current)};
        RECT crop{};
        if (IntersectRect(&crop,&area,&bounds) && (sampledCursor || GetCursorInfo(&current)))
            CompositeCursor(image,crop,sampledCursor ? *sampledCursor : current);
    }
    if (!downscale || image.pixels.empty()) return image;
    const POINT anchor{area.left+Width(area)/2,area.top+Height(area)/2};
    const auto monitor=std::find_if(displays.begin(),displays.end(),[&](const Display& item) {
        return PtInRect(&item.bounds,anchor);
    });
    const auto dpi=monitor==displays.end() ? 96u : monitor->dpi;
    if (dpi<=96) return image;
    const auto scale=[dpi](UINT dimension) {
        const auto numerator=dimension*96;
        const auto quotient=numerator/dpi, remainder=numerator%dpi;
        return std::max(1u,quotient+(remainder*2>dpi || (remainder*2==dpi && quotient%2)));
    };
    const auto w=scale(image.width), h=scale(image.height);
    Image resized{w,h,std::vector<BYTE>(size_t(w)*h*4)};
    for (UINT y=0;y<h;++y) for (UINT x=0;x<w;++x)
        memcpy(resized.pixels.data()+(size_t(y)*w+x)*4,
            image.pixels.data()+(size_t(uint64_t(y)*image.height/h)*image.width+uint64_t(x)*image.width/w)*4,4);
    return resized;
}

void TestScreenshotCursor(ID3D11Device* device,PCWSTR base) {
    const auto path=std::wstring(base)+L".capture-cursor.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    const BYTE andMask[]{0,0,0,0};
    const BYTE xorMask[]{0xc0,0,0xc0,0};
    const auto handle=CreateCursor(GetModuleHandleW(nullptr),1,1,2,2,andMask,xorMask);
    struct Cursor { HCURSOR value; ~Cursor() { if (value) DestroyCursor(value); } } cursor{handle};
    if (!cursor.value) Check(E_FAIL);
    Display display;
    Desktop desktop;
    desktop.bounds=display.bounds={-4,-3,4,5};
    display.device=device;
    device->GetImmediateContext(&display.context);
    display.snapshot=Texture(device,8,8,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_SHADER_RESOURCE);
    std::array<DWORD,64> pixels;
    pixels.fill(0xff132537);
    display.context->UpdateSubresource(display.snapshot.Get(),0,nullptr,pixels.data(),32,0);
    desktop.displays.push_back(std::move(display));
    auto settings=DefaultSettings();
    const CURSORINFO info{sizeof(info),CURSOR_SHOWING,cursor.value,{-2,-1}};
    for (unsigned enabled : {0u,1u}) {
        settings.screenshotCursor=enabled;
        WriteSettingsFile(path,settings);
        const auto reopened=ReadSettingsFile(path);
        if (reopened.screenshotCursor!=enabled) Check(E_FAIL);
        const auto image=desktop.Screenshot({-2,-1,3,3},false,reopened.screenshotCursor!=0,&info);
        if (image.width!=5 || image.height!=4) Check(E_FAIL);
        for (size_t i=0;i<image.pixels.size();i+=4) {
            DWORD pixel{};
            memcpy(&pixel,image.pixels.data()+i,4);
            if (pixel!=(i==0 && enabled ? 0xffffffff : 0xff132537)) Check(E_FAIL);
        }
    }
}
void TestScreenshotScale(ID3D11Device* device,PCWSTR base,bool persist) {
    const auto path=std::wstring(base)+L".scale.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    Desktop desktop;
    Display fixture;
    fixture.device=device;
    device->GetImmediateContext(&fixture.context);
    desktop.displays.push_back(std::move(fixture));
    auto& display=desktop.displays.front();
    for (const auto& [width,height,dpi,wantedWidth,wantedHeight] :
        {std::array{301u,303u,192u,150u,152u},std::array{300u,156u,144u,200u,104u},
        std::array{301u,303u,96u,301u,303u}}) {
        display.bounds=desktop.bounds={-400,-400,LONG(width)-400,LONG(height)-400};
        display.dpi=dpi;
        display.snapshot=Texture(device,width,height,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_SHADER_RESOURCE);
        const std::vector<uint32_t> source(size_t(width)*height,0x00ff8000);
        display.context->UpdateSubresource(display.snapshot.Get(),0,nullptr,source.data(),width*4,0);
        for (const auto enabled : {0u,1u}) {
            auto settings=DefaultSettings();
            settings.downscaleHiDpi=enabled;
            if (persist) {
                WriteSettingsFile(path,settings);
                settings=ReadSettingsFile(path);
                if (settings.downscaleHiDpi!=enabled) Check(E_FAIL);
            }
            const auto output=desktop.Screenshot(desktop.bounds,settings.downscaleHiDpi!=0);
            if (output.width!=(enabled ? wantedWidth : width) || output.height!=(enabled ? wantedHeight : height)) Check(E_FAIL);
            for (size_t i=0;i<output.pixels.size();i+=4)
                if (output.pixels[i] || output.pixels[i+1]!=128 || output.pixels[i+2]!=255 || output.pixels[i+3]!=255)
                    Check(E_FAIL);
        }
    }
}

std::vector<std::uint8_t> EncodePng(const Image& image) {
#ifdef WINSHOT_USE_RUST_CORE
    CoreBuffer png;
    if (winshot_pixels_encode(CoreImage(image),WINSHOT_PNG,&png.value)!=WINSHOT_OK) Check(E_FAIL);
    return {png.value.data,png.value.data+png.value.len};
#else
    return EncodeWic(image,false);
#endif
}

void TestRotation(ID3D11Device* device, ID3D11DeviceContext* context) {
    const std::uint32_t pixels[]{1, 2, 3, 4, 5, 6};
    auto source = Texture(device, 3, 2, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_SHADER_RESOURCE);
    context->UpdateSubresource(source.Get(), 0, nullptr, pixels, 12, 0);
    const std::uint8_t clockwise[]{4, 1, 5, 2, 6, 3};
    const std::uint8_t counterclockwise[]{3, 6, 2, 5, 1, 4};
    for (auto rotation : {DXGI_MODE_ROTATION_ROTATE90, DXGI_MODE_ROTATION_ROTATE270}) {
        Desktop portrait;
        portrait.bounds = {-2, -3, 0, 0};
        Display monitor;
        monitor.bounds = portrait.bounds;
        monitor.rotation = rotation;
        monitor.device = device;
        monitor.context = context;
        CacheFrame(monitor, source.Get());
        portrait.displays.push_back(std::move(monitor));
        const auto result = portrait.Crop(portrait.bounds);
        const auto* expected = rotation == DXGI_MODE_ROTATION_ROTATE90 ? clockwise : counterclockwise;
        for (size_t i = 0; i < std::size(clockwise); ++i)
            if (result.pixels[i * 4] != expected[i]) Check(E_FAIL);
    }
}

static bool RefreshUntil(Display& display, UINT timeout, bool allowWgc, ULONGLONG deadline) {
    const auto now=GetTickCount64();
    if (deadline && timeout) timeout=now>=deadline ? 0 : std::min(timeout,UINT((deadline-now)/(allowWgc ? 2 : 1)));
    HRESULT hr = display.duplicationError;
    if (display.duplication) {
        DXGI_OUTDUPL_FRAME_INFO info{};
        ComPtr<IDXGIResource> resource;
        hr = display.duplication->AcquireNextFrame(timeout, &info, &resource);
        if (SUCCEEDED(hr)) {
            struct HeldFrame {
                IDXGIOutputDuplication* value;
                ~HeldFrame() { value->ReleaseFrame(); }
            } frame{display.duplication.Get()};
            // Screenshots can fall back to WGC when DXGI only reports a pointer update.
            // DXGI-only readers still receive the available desktop surface.
            if (!allowWgc || info.LastPresentTime.QuadPart) {
                ComPtr<ID3D11Texture2D> acquired;
                Check(resource.As(&acquired));
                CacheFrame(display, acquired.Get());
                display.backend = "dxgi";
                return true;
            }
            if (display.snapshot && !timeout) return false;
            hr=DXGI_ERROR_WAIT_TIMEOUT;
        }
        if (hr == DXGI_ERROR_WAIT_TIMEOUT && display.snapshot && !timeout) return false;
        if (hr == DXGI_ERROR_ACCESS_LOST) Check(hr);
    }
    if (!allowWgc) Check(hr);
    if (GetTickCount64()>=deadline) Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
    display.snapshot = CaptureWgc(display, deadline);
    display.backend = "wgc";
    return true;
}

bool Desktop::Refresh(Display& display, UINT timeout, bool allowWgc) {
    return RefreshUntil(display,timeout,allowWgc,allowWgc ? GetTickCount64()+std::max(timeout,200u) : 0);
}

bool Desktop::Freeze(UINT timeout, bool allowWgc) {
    if (displays.empty()) Check(DXGI_ERROR_NOT_FOUND);
    if (displays.size()==1) return Refresh(displays.front(),timeout,allowWgc);
    // Each output has its own duplication interface. Initialize enables
    // ID3D11Multithread protection on contexts shared within one adapter.
    const auto deadline=GetTickCount64()+(allowWgc ? std::max(timeout,200u) : timeout);
    const auto refresh=[=](Display& display) {
        return RefreshUntil(display,timeout,allowWgc,deadline);
    };
    std::vector<std::future<bool>> workers;
    for (size_t i=1;i<displays.size();++i) {
        workers.push_back(std::async(std::launch::async,[&,i] {
            Check(RoInitialize(RO_INIT_MULTITHREADED));
            struct Apartment { ~Apartment() { RoUninitialize(); } } apartment;
            return refresh(displays[i]);
        }));
    }
    bool fresh=refresh(displays.front());
    for (auto& worker : workers) fresh &= worker.get();
    return fresh;
}

void Desktop::ReopenDuplication() {
    for (auto& display : displays) {
        display.duplication.Reset();
        display.duplicationError=OpenDuplication(display);
        Check(display.duplicationError);
    }
}

Image Desktop::Crop(RECT area) const {
    RECT clipped{};
    if (!IntersectRect(&clipped, &bounds, &area)) Check(E_INVALIDARG);
    const auto w = static_cast<UINT>(Width(clipped)), h = static_cast<UINT>(Height(clipped));
    if (w > 32768 || h > 32768 || static_cast<uint64_t>(w) * h > 128ull * 1024 * 1024) Check(E_OUTOFMEMORY);
    Image result{w, h, std::vector<std::uint8_t>(static_cast<size_t>(w) * h * 4)};
    for (const auto& display : displays) {
        RECT part{};
        if (!IntersectRect(&part, &clipped, &display.bounds)) continue;
        if (!display.snapshot) Check(E_UNEXPECTED);
        const auto x = static_cast<UINT>(part.left - display.bounds.left);
        const auto y = static_cast<UINT>(part.top - display.bounds.top);
        const auto pw = static_cast<UINT>(Width(part)), ph = static_cast<UINT>(Height(part));
        auto stage = Texture(display.device.Get(), pw, ph, DXGI_FORMAT_B8G8R8A8_UNORM,
            0, D3D11_USAGE_STAGING, D3D11_CPU_ACCESS_READ);
        const D3D11_BOX box{x, y, 0, x + pw, y + ph, 1};
        display.context->CopySubresourceRegion(stage.Get(), 0, 0, 0, 0, display.snapshot.Get(), 0, &box);
        D3D11_MAPPED_SUBRESOURCE mapped{};
        Check(display.context->Map(stage.Get(), 0, D3D11_MAP_READ, 0, &mapped));
        auto source = static_cast<const std::uint8_t*>(mapped.pData);
        auto target = result.pixels.data() +
            (static_cast<size_t>(part.top - clipped.top) * w + (part.left - clipped.left)) * 4;
        for (UINT row = 0; row < ph; ++row, source += mapped.RowPitch, target += w * 4) {
            memcpy(target, source, pw * 4);
            for (UINT col = 0; col < pw; ++col) target[col * 4 + 3] = 255;
        }
        display.context->Unmap(stage.Get(), 0);
    }
    return result;
}

void CopyImage(HWND owner, const Image& image) {
    auto png = EncodePng(image);
    GlobalBlock encoded(png.size());
    encoded.Fill(png.data(), png.size());
    BITMAPV5HEADER header{};
    header.bV5Size = sizeof(header);
    header.bV5Width = static_cast<LONG>(image.width);
    header.bV5Height = -static_cast<LONG>(image.height);
    header.bV5Planes = 1;
    header.bV5BitCount = 32;
    header.bV5Compression = BI_BITFIELDS;
    header.bV5SizeImage = static_cast<DWORD>(image.pixels.size());
    header.bV5RedMask = 0x00ff0000;
    header.bV5GreenMask = 0x0000ff00;
    header.bV5BlueMask = 0x000000ff;
    header.bV5AlphaMask = 0xff000000;
    header.bV5CSType = LCS_sRGB;
    const auto format = RegisterClipboardFormatW(L"PNG");
    if (!format) Check(HRESULT_FROM_WIN32(GetLastError()));
    GlobalBlock dib(sizeof(header) + image.pixels.size());
    dib.Fill(&header, sizeof(header), image.pixels.data(), image.pixels.size());
    Clipboard clipboard(owner);
    dib.Transfer(CF_DIBV5);
    encoded.Transfer(format);
}
void CopyText(HWND owner, const std::wstring& text) {
    const auto size = (text.size() + 1) * sizeof(wchar_t);
    GlobalBlock block(size);
    block.Fill(text.c_str(), size);
    Clipboard clipboard(owner);
    block.Transfer(CF_UNICODETEXT);
}

std::wstring ColorAt(const Image& image) {
    if (image.pixels.size() < 4) Check(E_INVALIDARG);
    const auto b = image.pixels[0], g = image.pixels[1], r = image.pixels[2];
    const double rgb[]{r / 255.0, g / 255.0, b / 255.0, 1};
    double hsl[4]{}, cmyk[4]{};
#ifdef WINSHOT_USE_RUST_CORE
    if (winshot_color_convert(WINSHOT_RGB_TO_HSL, rgb, hsl) != WINSHOT_OK ||
        winshot_color_convert(WINSHOT_RGB_TO_CMYK, rgb, cmyk) != WINSHOT_OK) Check(E_FAIL);
#else
    const auto hi = std::max({rgb[0], rgb[1], rgb[2]});
    const auto lo = std::min({rgb[0], rgb[1], rgb[2]});
    const auto delta = hi - lo;
    hsl[2] = (hi + lo) / 2;
    if (delta) {
        const double sector = hi == rgb[0] ? (rgb[1] - rgb[2]) / delta :
            hi == rgb[1] ? 2 + (rgb[2] - rgb[0]) / delta : 4 + (rgb[0] - rgb[1]) / delta;
        hsl[0] = std::fmod(sector * 60 + 360, 360);
        hsl[1] = delta / (1 - std::abs(2 * hsl[2] - 1));
    }
    cmyk[3] = 1 - hi;
    if (hi) for (unsigned i = 0; i < 3; ++i) cmyk[i] = (hi - rgb[i]) / hi;
#endif
    const auto percent = [](double value) { return unsigned(std::lround(value * 100)); };
    wchar_t text[160];
    swprintf_s(text, L"#%02X%02X%02X\nrgb(%u, %u, %u)\nhsl(%u, %u%%, %u%%)\ncmyk(%u%%, %u%%, %u%%, %u%%)",
        unsigned(r), unsigned(g), unsigned(b), unsigned(r), unsigned(g), unsigned(b),
        unsigned(std::lround(hsl[0])) % 360, percent(hsl[1]), percent(hsl[2]),
        percent(cmyk[0]), percent(cmyk[1]), percent(cmyk[2]), percent(cmyk[3]));
    return text;
}
}
