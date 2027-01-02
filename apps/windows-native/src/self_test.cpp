#include "motion.hpp"
#include "native.hpp"
#include "rust_core.hpp"
#include "graphics.hpp"
#include "layered_ui.hpp"
#include "settings.hpp"
#include <cstdio>
#include <array>
#include <algorithm>
#include <string_view>
#include <cstring>
#include <utility>
#include <cmath>
#include <initializer_list>
#include <thread>
#include <roapi.h>

namespace ws {
namespace {
void OnTestDesktop(auto test, bool sta=false) {
    const auto name=L"WinShotX.Tests."+std::to_wstring(GetCurrentProcessId());
    const auto desktop=CreateDesktopW(name.c_str(),nullptr,nullptr,0,GENERIC_ALL,nullptr);
    if (!desktop) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Cleanup { HDESK desktop; ~Cleanup() { CloseDesktop(desktop); } } cleanup{desktop};
    std::exception_ptr failure;
    std::thread([&] {
        try {
            if (!SetThreadDesktop(desktop)) Check(HRESULT_FROM_WIN32(GetLastError()));
            Check(RoInitialize(sta ? RO_INIT_SINGLETHREADED : RO_INIT_MULTITHREADED));
            // Release D3D/COM before thread detach (under the loader lock).
            struct Apartment { ~Apartment() { DrainScreenshotJobs(true); ReleaseUiGraphics(); RoUninitialize(); } } apartment;
            test();
        } catch (...) { failure=std::current_exception(); }
    }).join();
    if (failure) std::rethrow_exception(failure);
}
void InClipboardTestProcess(PCWSTR report,PCWSTR video,unsigned control) {
    wchar_t executable[32768]{};
    const auto length=GetModuleFileNameW(nullptr,executable,DWORD(std::size(executable)));
    if (!length || length>=std::size(executable)) Check(E_FAIL);
    auto arguments=L"\""+std::wstring(executable)+L"\" --self-test-clipboard \""+
        report+L"\" \""+video+L"\" "+std::to_wstring(control);
    STARTUPINFOW startup{sizeof(startup)};
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(executable,arguments.data(),nullptr,nullptr,FALSE,CREATE_NO_WINDOW,
        nullptr,nullptr,&startup,&process)) Check(HRESULT_FROM_WIN32(GetLastError()));
    Handle child(process.hProcess), entry(process.hThread);
    if (WaitForSingleObject(child.value,15000)!=WAIT_OBJECT_0) {
        TerminateProcess(child.value,1);
        WaitForSingleObject(child.value,INFINITE);
        Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
    }
    DWORD exitCode{};
    if (!GetExitCodeProcess(child.value,&exitCode)) Check(HRESULT_FROM_WIN32(GetLastError()));
    if (exitCode) Check(HRESULT_FROM_WIN32(ERROR_INVALID_DATA+exitCode));
}
struct Result {
    HRESULT error{S_OK};
    __declspec(noinline) void Run(void (*callback)(void*), void* context) {
        try { callback(context); }
        catch (HRESULT hr) { error = hr; }
        catch (...) { error = E_FAIL; }
    }
    template<class Function> void Run(Function action) {
        Run([](void* context) { (*static_cast<Function*>(context))(); }, &action);
    }
    void Print(FILE* out, const char* name) const {
        fprintf(out, "\"%s\": {\"ok\": %s, \"hresult\": \"0x%08lx\"}", name,
            SUCCEEDED(error) ? "true" : "false", static_cast<unsigned long>(error));
    }
};
void Samples(FILE* file, const char* name, const std::vector<double>& values) {
    fprintf(file, "\"%s\": [", name);
    for (size_t i = 0; i < values.size(); ++i) fprintf(file, "%s%.4f", i ? ", " : "", values[i]);
    fprintf(file, "]");
}
void CropFixture(ID3D11Device* device, ID3D11DeviceContext* context) {
    Desktop synthetic;
    synthetic.bounds = {-2,-1,2,1};
    for (LONG i = 0; i < 2; ++i) {
        const std::uint32_t bgra = i == 0 ? 0x00ff0000 : 0x000000ff;
        const std::array<std::uint32_t, 4> colors{bgra,bgra,bgra,bgra};
        Display display;
        display.device = device;
        display.context = context;
        display.bounds = {-2 + i*2,-1,i*2,1};
        display.snapshot = Texture(device, 2, 2, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_SHADER_RESOURCE);
        context->UpdateSubresource(display.snapshot.Get(), 0, nullptr, colors.data(), 8, 0);
        synthetic.displays.push_back(std::move(display));
    }
    auto crop = synthetic.Crop({-1,-1,1,0});
    if (crop.width != 2 || crop.height != 1 || crop.pixels != std::vector<std::uint8_t>{0,0,255,255,255,0,0,255})
        Check(E_FAIL);
    if (!ColorAt(crop).starts_with(L"#FF0000")) Check(E_FAIL);
    const auto png = EncodePng(crop);
    const std::array<std::uint8_t, 8> signature{137,80,78,71,13,10,26,10};
    if (png.size() < signature.size() || !std::equal(signature.begin(), signature.end(), png.begin())) Check(E_FAIL);
}
#ifdef WINSHOT_USE_RUST_CORE
struct FixtureRaster {
    winshot_raster value{};
    ~FixtureRaster() { winshot_buffer_free(value.buffer); }
    FixtureRaster() = default;
    FixtureRaster(const FixtureRaster&) = delete;
    winshot_bgra View() const {
        return {value.buffer.data, value.buffer.len, value.width, value.height, value.stride};
    }
};

std::vector<uint8_t> FixtureBytes(const std::wstring& relative) {
    wchar_t module[MAX_PATH]{};
    const auto length = GetModuleFileNameW(nullptr, module, MAX_PATH);
    if (!length || length >= MAX_PATH) Check(E_FAIL);
    const std::wstring executable(module, length);
    auto end = executable.size();
    // Find the checkout for both the default output and nested build directories.
    std::wstring path;
    while (end) {
        end = executable.rfind(L'\\', end - 1);
        if (end == std::wstring::npos) break;
        auto candidate=executable.substr(0,end)+L"\\evals\\fixtures\\"+relative;
        if (GetFileAttributesW(candidate.c_str())!=INVALID_FILE_ATTRIBUTES) {
            path=std::move(candidate);
            break;
        }
    }
    if (path.empty()) Check(HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND));
    FILE* file{};
    if (_wfopen_s(&file, path.c_str(), L"rb")) Check(HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND));
    std::unique_ptr<FILE, decltype(&fclose)> input(file, fclose);
    if (fseek(file, 0, SEEK_END)) Check(E_FAIL);
    const auto bytes = ftell(file);
    if (bytes <= 0 || bytes > 1024 * 1024 || fseek(file, 0, SEEK_SET)) Check(E_FAIL);
    std::vector<uint8_t> data(static_cast<size_t>(bytes));
    if (fread(data.data(), 1, data.size(), file) != data.size()) Check(E_FAIL);
    return data;
}

void ReadFixture(const std::wstring& relative, FixtureRaster& raster) {
    const auto png = FixtureBytes(relative);
    if (winshot_pixels_decode(png.data(), png.size(), WINSHOT_PNG, &raster.value) != WINSHOT_OK) Check(E_FAIL);
}

void CheckRaster(winshot_bgra actual, winshot_bgra expected) {
    if (actual.width != expected.width || actual.height != expected.height) Check(E_FAIL);
    for (uint32_t y = 0; y < actual.height; ++y) {
        if (memcmp(actual.data + y * actual.stride, expected.data + y * expected.stride,
            static_cast<size_t>(actual.width) * 4)) Check(E_FAIL);
    }
}

void CheckScroll(PCWSTR name, std::initializer_list<int32_t> shifts,
    winshot_scroll_axis axis = WINSHOT_VERTICAL, uint32_t paneWidth = 0, int failure = WINSHOT_OK) {
    struct Scroll {
        winshot_scroll_handle* value{};
        ~Scroll() { winshot_scroll_free(value); }
    } session;
    const auto frame = [name](unsigned index, FixtureRaster& raster) {
        const std::wstring path = std::wstring(L"scroll-vectors\\") + name + L"\\frame-0" +
            static_cast<wchar_t>(L'0' + index) + L".png";
        ReadFixture(path, raster);
    };
    const auto pane = [paneWidth](const FixtureRaster& raster) {
        auto view = raster.View();
        if (paneWidth) view.width = paneWidth;
        return view;
    };
    FixtureRaster first, output;
    frame(0, first);
    const size_t budget = failure == WINSHOT_LIMIT ? first.value.buffer.len : 1024 * 1024;
    if (winshot_scroll_begin(pane(first), axis, budget, &session.value) != WINSHOT_OK) Check(E_FAIL);
    size_t index{};
    int status{};
    for (const auto expected : shifts) {
        FixtureRaster next;
        frame(static_cast<unsigned>(++index), next);
        int32_t displacement = INT32_MIN;
        status = winshot_scroll_feed(session.value, pane(next), &displacement);
        if (status != WINSHOT_OK) {
            if (status != failure || displacement != INT32_MIN) Check(E_FAIL);
            break;
        }
        if (displacement != expected) Check(E_FAIL);
    }
    if (status != failure ||
        winshot_scroll_finish(std::exchange(session.value, nullptr), &output.value) != failure) Check(E_FAIL);
    if (failure != WINSHOT_OK) {
        if (output.value.buffer.data || output.value.width || output.value.height) Check(E_FAIL);
        return;
    }
    FixtureRaster expected;
    ReadFixture(std::wstring(L"scroll-vectors\\") + name + L"\\stitched.png", expected);
    CheckRaster(output.View(), expected.View());
}

void CheckScrollControls() {
    for (auto way : {ScrollWay::Down, ScrollWay::Up, ScrollWay::Right, ScrollWay::Left}) {
        const bool horizontal = Sideways(way);
        const bool reverse = way == ScrollWay::Up || way == ScrollWay::Left;
        if (ScrollDelta(way, 2) != (horizontal != reverse ? 240 : -240)) Check(E_FAIL);
        constexpr unsigned side = 160, travel = 96;
        const unsigned width = horizontal ? side + travel : side;
        const unsigned height = horizontal ? side : side + travel;
        Image page{width, height, std::vector<uint8_t>(width * height * 4)};
        uint32_t seed = 12345;
        for (auto& byte : page.pixels) {
            seed = seed * 1664525u + 1013904223u;
            byte = static_cast<uint8_t>(seed >> 24);
        }
        const auto frame = [&](unsigned position) {
            Image part{side, side, std::vector<uint8_t>(side * side * 4)};
            for (unsigned y = 0; y < side; ++y) {
                const auto start = horizontal ? y * width + position : (y + position) * width;
                memcpy(part.pixels.data() + y * side * 4, page.pixels.data() + start * 4, side * 4);
            }
            return part;
        };
        for (bool automatic : {false, true}) {
            int last = travel / 2;
            ScrollSession session(frame(last));
            for (int step : {0, 32, 64, 96}) {
                const int at = reverse ? step : 96 - step;
                int32_t offset{};
                if (session.Feed(CoreImage(frame(at)), automatic ? way : ScrollWay::Down, automatic, offset) != WINSHOT_OK ||
                    offset != at - last || !session.Locked() || session.Horizontal() != horizontal) Check(E_FAIL);
                FixtureRaster preview;
                if (session.Preview(&preview.value)!=WINSHOT_OK || !preview.value.buffer.data ||
                    (horizontal ? preview.value.height : preview.value.width)!=side) Check(E_FAIL);
                last = at;
            }
            FixtureRaster output;
            if (session.Finish(false, &output.value) != WINSHOT_OK) Check(E_FAIL);
            CheckRaster(output.View(), CoreImage(page));
        }
    }
}

void CheckScrollSplitView() {
    constexpr unsigned side=360, travel=252;
    for (const bool horizontal:{false,true}) {
        const unsigned rail=horizontal ? 126u : 144u;
        const unsigned width=horizontal ? side+travel : side;
        const unsigned height=horizontal ? side : side+travel;
        Image page{width,height,std::vector<uint8_t>(width*height*4)};
        uint32_t seed=137;
        for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x) {
            seed=seed*1664525u+1013904223u;
            const auto along=horizontal ? x : y, cross=horizontal ? y : x;
            const uint32_t pixel=cross<rail ?
                (along<side && along%31<6 && cross>10 ? 0xff112233u : 0xffeeeeeeu) : seed;
            memcpy(page.pixels.data()+4ull*(y*width+x),&pixel,4);
        }
        const auto view=[&](unsigned position) {
            Image image{side,side,std::vector<uint8_t>(side*side*4)};
            for (unsigned y=0;y<side;++y) for (unsigned x=0;x<side;++x) {
                const unsigned shift=(horizontal ? y : x)<rail ? 0 : position;
                const auto source=y*width+x+(horizontal ? shift : shift*width);
                memcpy(image.pixels.data()+4ull*(y*side+x),page.pixels.data()+4ull*source,4);
            }
            return image;
        };
        ScrollSession session(view(126));
        int previous=126;
        for (const int position:{63,0,84,168,252}) {
            int32_t offset{};
            if (session.Feed(CoreImage(view(position)),ScrollWay::Down,false,offset)!=WINSHOT_OK ||
                offset!=position-previous) Check(E_FAIL);
            previous=position;
        }
        FixtureRaster output;
        if (session.Finish(false,&output.value)!=WINSHOT_OK) Check(E_FAIL);
        CheckRaster(output.View(),CoreImage(page));
    }
}

void CheckScrollLateTile() {
    constexpr unsigned width=420,height=360,travel=480;
    Image page{width,height+travel,std::vector<uint8_t>(width*(height+travel)*4)};
    uint32_t seed=159;
    for (auto& byte:page.pixels) {
        seed=seed*1664525u+1013904223u;
        byte=static_cast<uint8_t>(seed>>24);
    }
    const auto paint=[](Image& image,unsigned x,unsigned y,unsigned w,unsigned h,uint8_t color) {
        for (unsigned i=0;i<h;++i)
            memset(image.pixels.data()+4ull*((y+i)*image.width+x),color,4ull*w);
    };
    paint(page,0,page.height-36,width,36,160);
    const auto view=[&](unsigned position,bool loaded) {
        const auto start=page.pixels.begin()+4ull*position*width;
        Image frame{width,height,{start,start+4ull*height*width}};
        paint(frame,0,height-36,width,36,160);
        if (position<travel) paint(frame,165,height-65,90,22,32);
        else if (!loaded) paint(frame,80,height-100,60,56,220);
        return frame;
    };
    ScrollSession session(view(0,false));
    int32_t offset{};
    auto hovering=view(0,false);
    paint(hovering,8,18,16,16,144);
    if (session.Feed(CoreImage(hovering),ScrollWay::Down,false,offset)!=WINSHOT_OK ||
        offset || session.Locked()) Check(E_FAIL);
    for (unsigned at=120;at<=travel;at+=120) {
        if (session.Feed(CoreImage(view(at,false)),ScrollWay::Down,true,offset)!=WINSHOT_OK ||
            offset!=120) Check(E_FAIL);
    }
    if (session.Feed(CoreImage(view(travel,true)),ScrollWay::Down,true,offset)!=WINSHOT_OK ||
        offset) Check(E_FAIL);
    FixtureRaster output;
    if (session.Finish(false,&output.value)!=WINSHOT_OK) Check(E_FAIL);
    CheckRaster(output.View(),CoreImage(page));
}

void CheckQr() {
    for (const auto name : {L"qr-000.png", L"qr-090.png", L"qr-180.png", L"qr-270.png", L"blank.png"}) {
        FixtureRaster image;
        ReadFixture(std::wstring(L"qr-vectors\\") + name, image);
        for (uint32_t deep : {0u, 1u}) {
            CoreBuffer text;
            winshot_rect bounds{};
            const auto status = winshot_qr_decode(image.View(), deep, &text.value, &bounds);
            if (name[0] == L'b') {
                if (status != WINSHOT_NOT_FOUND || text.value.data) Check(E_FAIL);
            } else {
                constexpr std::string_view expected = "WINSHOT-X-QR-01";
                if (status != WINSHOT_OK || text.value.len != expected.size() ||
                    memcmp(text.value.data, expected.data(), expected.size()) ||
                    bounds.x < 0 || bounds.y < 0 || bounds.width <= 0 || bounds.height <= 0 ||
                    bounds.x + bounds.width > 174 || bounds.y + bounds.height > 174) Check(E_FAIL);
            }
        }
    }
    FixtureRaster image, corner;
    ReadFixture(L"qr-vectors\\qr-000.png", image);
    if (winshot_pixels_transform(image.View(), {0,0,30,30}, 0,0,0,0, &corner.value) != WINSHOT_OK) Check(E_FAIL);
    CoreBuffer text;
    winshot_rect bounds{};
    if (winshot_qr_decode(corner.View(), 1, &text.value, &bounds) != WINSHOT_NOT_FOUND || text.value.data) Check(E_FAIL);
}

void CheckGif(uint32_t first, uint32_t last, bool pingPong, std::initializer_list<uint32_t> expected) {
    constexpr uint16_t delays[]{3, 7, 11, 13, 17};
    CoreBuffer plan;
    if (winshot_gif_timeline(delays, std::size(delays), first, last, {0, 1, 1, pingPong},
        &plan.value) != WINSHOT_OK || plan.value.len != expected.size() * 6) Check(E_FAIL);
    const auto* row = plan.value.data;
    for (auto index : expected) {
        uint32_t actualIndex{};
        uint16_t actualDelay{};
        memcpy(&actualIndex, row, sizeof(actualIndex));
        memcpy(&actualDelay, row + sizeof(actualIndex), sizeof(actualDelay));
        if (actualIndex != index || actualDelay != delays[index]) Check(E_FAIL);
        row += 6;
    }
}

void CheckCrop() {
    const Image source{3, 2, {1,2,3,255, 4,5,6,255, 7,8,9,255,
        10,11,12,255, 13,14,15,255, 16,17,18,255}};
    FixtureRaster edge, last;
    if (winshot_pixels_transform(CoreImage(source), {1,0,2,2}, 0,0,0,0, &edge.value) != WINSHOT_OK ||
        winshot_pixels_transform(CoreImage(source), {2,1,1,1}, 0,0,0,0, &last.value) != WINSHOT_OK) Check(E_FAIL);
    const Image expected{2, 2, {4,5,6,255, 7,8,9,255, 13,14,15,255, 16,17,18,255}};
    CheckRaster(edge.View(), CoreImage(expected));
    CheckRaster(last.View(), {source.pixels.data() + 20, 4, 1, 1, 4});
}

void CheckNativeSampling() {
    const BYTE color[]{67,45,23,255};
    Image source{8,8,std::vector<BYTE>(8*8*4)};
    for (size_t offset=0;offset<source.pixels.size();offset+=4)
        memcpy(source.pixels.data()+offset,color,4);
    FixtureRaster scaled;
    if (winshot_pixels_transform_with(CoreImage(source),{0,0,8,8},4,4,0,0,
        WINSHOT_RESAMPLE_WINDOWS_BILINEAR,&scaled.value)!=WINSHOT_OK) Check(E_FAIL);
    const auto sample=scaled.View();
    if (sample.width!=4 || sample.height!=4 || !GetModuleHandleW(L"gdiplus.dll")) Check(E_FAIL);
    // GDI+ blends with transparent pixels beyond the border. Check the opaque interior.
    for (size_t y=1;y<=2;++y) for (size_t x=1;x<=2;++x)
        if (memcmp(sample.data+y*sample.stride+x*4,color,4)) Check(E_FAIL);
}

void CheckColorRow(size_t format) {
    struct Case { BYTE r, g, b; PCWSTR rows[4]; };
    // RGB8 inputs include the clipped Display-P3 results from color-vectors.json.
    constexpr Case cases[]{
        {0,0,0, {L"#000000", L"rgb(0, 0, 0)", L"hsl(0, 0%, 0%)", L"cmyk(0%, 0%, 0%, 100%)"}},
        {255,255,255, {L"#FFFFFF", L"rgb(255, 255, 255)", L"hsl(0, 0%, 100%)", L"cmyk(0%, 0%, 0%, 0%)"}},
        {255,0,0, {L"#FF0000", L"rgb(255, 0, 0)", L"hsl(0, 100%, 50%)", L"cmyk(0%, 100%, 100%, 0%)"}},
        {0,255,0, {L"#00FF00", L"rgb(0, 255, 0)", L"hsl(120, 100%, 50%)", L"cmyk(100%, 0%, 100%, 0%)"}},
        {0,0,255, {L"#0000FF", L"rgb(0, 0, 255)", L"hsl(240, 100%, 50%)", L"cmyk(100%, 100%, 0%, 0%)"}},
        {128,128,128, {L"#808080", L"rgb(128, 128, 128)", L"hsl(0, 0%, 50%)", L"cmyk(0%, 0%, 0%, 50%)"}},
        {51,102,153, {L"#336699", L"rgb(51, 102, 153)", L"hsl(210, 50%, 40%)", L"cmyk(67%, 33%, 0%, 40%)"}},
        {255,0,1, {L"#FF0001", L"rgb(255, 0, 1)", L"hsl(0, 100%, 50%)", L"cmyk(0%, 100%, 100%, 0%)"}},
        {255,0,0, {L"#FF0000", L"rgb(255, 0, 0)", L"hsl(0, 100%, 50%)", L"cmyk(0%, 100%, 100%, 0%)"}},
        {255,118,0, {L"#FF7600", L"rgb(255, 118, 0)", L"hsl(28, 100%, 50%)", L"cmyk(0%, 54%, 100%, 0%)"}},
        {176,98,55, {L"#B06237", L"rgb(176, 98, 55)", L"hsl(21, 52%, 45%)", L"cmyk(0%, 44%, 69%, 31%)"}},
        {128,128,128, {L"#808080", L"rgb(128, 128, 128)", L"hsl(0, 0%, 50%)", L"cmyk(0%, 0%, 0%, 50%)"}},
    };
    for (const auto& item : cases) {
        if (ColorRows({1, 1, {item.b,item.g,item.r,255}})[format] != item.rows[format]) Check(E_FAIL);
    }
}

void CheckGifDelays(const uint16_t* delays, size_t count, winshot_gif_config options,
                    std::initializer_list<uint16_t> expected) {
    CoreBuffer plan;
    if (winshot_gif_timeline(delays, count, 0, uint32_t(count-1), options, &plan.value) != WINSHOT_OK ||
        plan.value.len != expected.size()*6) Check(E_FAIL);
    size_t i{};
    for (const auto delay : expected) {
        const auto row = plan.value.data + i++*6;
        if ((uint16_t(row[4]) | uint16_t(row[5])<<8) != delay) Check(E_FAIL);
    }
}

void CheckGifSpeed() {
    const uint16_t source[]{5,11,23,5,11,23};
    CheckGifDelays(source, 6, {30,1,2,0}, {7,6,7,7,6,7});
    CheckGifDelays(source, 3, {0,2,1,1}, {3,5,12,5});
    const uint16_t maximum[]{65535,65535};
    CheckGifDelays(maximum, 2, {0,1,2,0}, {65535,65535});
    CheckGifDelays(source, 3, {100,1,1,0}, {2,2,2});
}

void CheckGifTiming() {
    const uint16_t source[12]{};
    CheckGifDelays(source, 12, {30,1,1,0}, {3,4,3,3,4,3,3,4,3,3,4,3});
    CheckGifDelays(source, 12, {60,1,1,0}, {2,2,2,2,2,2,2,2,2,2,2,2});
}

void CheckImageExports() {
    const Image source{3, 1, {29,31,33,0, 87,99,121,128, 2,3,5,255}};
    const auto png = EncodePng(source);
    CoreBuffer webp;
    FixtureRaster fromPng, fromWebp;
    if (winshot_pixels_encode(CoreImage(source), WINSHOT_LOSSLESS_WEBP, &webp.value) != WINSHOT_OK ||
        winshot_pixels_decode(png.data(),png.size(),WINSHOT_PNG,&fromPng.value) != WINSHOT_OK ||
        winshot_pixels_decode(webp.value.data,webp.value.len,WINSHOT_LOSSLESS_WEBP,&fromWebp.value) != WINSHOT_OK)
        Check(E_FAIL);
    CheckRaster(fromPng.View(), CoreImage(source));
    CheckRaster(fromWebp.View(), CoreImage(source));
}

void CheckAspects() {
    constexpr winshot_rect bounds{-240,-100,480,260};
    constexpr winshot_rect region{-80,15,160,100};
    constexpr winshot_rect expected[]{
        {-80,15,160,100},
        {-80,-15,160,160},
        {-80,1,160,128},
        {-80,5,160,120},
        {-80,8,160,114},
        {-80,12,160,107},
        {-80,15,160,100},
        {-80,20,160,90},
        {-80,22,160,86},
        {-80,31,160,68},
        {-80,-40,160,200},
        {-80,-53,160,213},
        {-80,-80,160,240},
        {-28,15,56,100},
    };
    for (uint32_t i = 0; i < std::size(expected); ++i) {
        winshot_rect actual{};
        const auto want = expected[i];
        if (winshot_geometry_recording_aspect(region,bounds,i,&actual) != WINSHOT_OK ||
            actual.x != want.x || actual.y != want.y ||
            actual.width != want.width || actual.height != want.height) Check(E_FAIL);
    }
}

void CheckProjectArchive() {
    struct Project {
        winshot_project_handle* value{};
        ~Project() { winshot_project_free(value); }
    } original, reopened;
    const auto fixture = FixtureBytes(L"project-v1-sample\\annotation-suite.winshot");
    CoreBuffer saved, originalSchema, reopenedSchema;
    if (winshot_project_load(fixture.data(),fixture.size(),&original.value) != WINSHOT_OK ||
        winshot_project_save(original.value,&saved.value) != WINSHOT_OK ||
        winshot_project_load(saved.value.data,saved.value.len,&reopened.value) != WINSHOT_OK ||
        winshot_project_schema(original.value,&originalSchema.value) != WINSHOT_OK ||
        winshot_project_schema(reopened.value,&reopenedSchema.value) != WINSHOT_OK ||
        originalSchema.value.len != reopenedSchema.value.len ||
        memcmp(originalSchema.value.data,reopenedSchema.value.data,originalSchema.value.len)) Check(E_FAIL);
    const std::string_view schema(reinterpret_cast<PCSTR>(reopenedSchema.value.data),reopenedSchema.value.len);
    if (schema.find("\"annotations\"") == schema.npos || schema.find("\"BlackOut\"") == schema.npos ||
        schema.find("\"image\":0") == schema.npos) Check(E_FAIL);
    for (const auto index : {-1,0}) {
        FixtureRaster actual, expected;
        ReadFixture(index < 0 ? L"project-v1-sample\\source.png" : L"project-v1-sample\\images\\0.png",expected);
        if (winshot_project_image(reopened.value,index,&actual.value) != WINSHOT_OK) Check(E_FAIL);
        CheckRaster(actual.View(),expected.View());
    }
}

void CheckBlackout() {
    struct Project {
        winshot_project_handle* value{};
        ~Project() { winshot_project_free(value); }
    } project;
    const Image source{3, 2, {1,2,3,255, 4,5,6,255, 7,8,9,255,
        10,11,12,255, 13,14,15,126, 16,17,18,255}};
    constexpr std::string_view schema = R"({"version":1,"annotations":[{"type":"redact","rect":[1,1,1,1],"style":"BlackOut"}]})";
    CoreBuffer exported;
    FixtureRaster flattened, privateSource;
    if (winshot_project_new(CoreImage(source), &project.value) != WINSHOT_OK ||
        winshot_project_set_schema(project.value, reinterpret_cast<const uint8_t*>(schema.data()), schema.size()) != WINSHOT_OK ||
        winshot_project_flatten(project.value, 0, &exported.value) != WINSHOT_OK ||
        winshot_pixels_decode(exported.value.data, exported.value.len, WINSHOT_PNG, &flattened.value) != WINSHOT_OK ||
        winshot_project_image(project.value, -1, &privateSource.value) != WINSHOT_OK) Check(E_FAIL);
    CheckRaster(privateSource.View(), CoreImage(source));
    auto expected = source;
    std::fill_n(expected.pixels.begin() + 16, 3, uint8_t{0});
    expected.pixels[19] = 255;
    CheckRaster(flattened.View(), CoreImage(expected));
    const auto* png = exported.value.data;
    bool ended{};
    for (size_t i = 8; i + 12 <= exported.value.len;) {
        const auto len = (uint32_t(png[i]) << 24) | (uint32_t(png[i+1]) << 16) |
            (uint32_t(png[i+2]) << 8) | png[i+3];
        if (len > exported.value.len - i - 12) Check(E_FAIL);
        const std::string_view type(reinterpret_cast<const char*>(png + i + 4), 4);
        i += 12 + len;
        if (type == "IEND") {
            ended = i == exported.value.len && len == 0;
            break;
        }
        if (type != "IHDR" && type != "IDAT") Check(E_FAIL);
    }
    if (!ended) Check(E_FAIL);
}

void TestCoreBridge() {
    constexpr UINT w = 192, h = 110, offset = 40;
    Image first{w, h, std::vector<BYTE>(w * h * 4)}, next = first;
    uint32_t state = 41;
    for (UINT y = 0; y < h + offset; ++y) for (UINT x = 0; x < w; ++x) {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        if (y < h) memcpy(first.pixels.data() + (y * w + x) * 4, &state, 4);
        if (y >= offset) memcpy(next.pixels.data() + ((y - offset) * w + x) * 4, &state, 4);
    }
    struct Scroll {
        winshot_scroll_handle* value{};
        ~Scroll() { winshot_scroll_free(value); }
    } scroll;
    struct Project {
        winshot_project_handle* value{};
        ~Project() { winshot_project_free(value); }
    } project, reopened;
    struct Raster {
        winshot_raster value{};
        ~Raster() { winshot_buffer_free(value.buffer); }
    } raster;
    int32_t shift{};
    if (winshot_scroll_begin(CoreImage(first), WINSHOT_VERTICAL, 1024 * 1024, &scroll.value) != WINSHOT_OK ||
        winshot_scroll_feed(scroll.value, CoreImage(next), &shift) != WINSHOT_OK || shift != offset ||
        winshot_scroll_finish(std::exchange(scroll.value, nullptr), &raster.value) != WINSHOT_OK ||
        raster.value.height != h + offset || raster.value.width != w) Check(E_FAIL);
    CoreBuffer saved, flattened, webp, gif;
    if (winshot_project_new(CoreImage(first), &project.value) != WINSHOT_OK ||
        winshot_project_save(project.value, &saved.value) != WINSHOT_OK ||
        winshot_project_load(saved.value.data, saved.value.len, &reopened.value) != WINSHOT_OK ||
        winshot_project_flatten(reopened.value, 0, &flattened.value) != WINSHOT_OK ||
        winshot_pixels_encode(CoreImage(first), WINSHOT_LOSSLESS_WEBP, &webp.value) != WINSHOT_OK ||
        webp.value.len < 12 || memcmp(webp.value.data + 8, "WEBP", 4)) Check(E_FAIL);
    const uint16_t delays[]{8, 8, 8};
    if (winshot_gif_timeline(delays, std::size(delays), 0, 2, {8,1,1,1}, &gif.value) != WINSHOT_OK ||
        gif.value.len != 24) Check(E_FAIL);
}
#endif
}
static void TestMotionParity() {
    using namespace motion;
    const auto close=[](double actual,double expected,double tolerance=1e-9) {
        if (std::abs(actual-expected)>tolerance) Check(E_FAIL);
    };
    close(Linear(-1),0);
    close(Linear(2),1);
    close(EaseInOutSine(.25),.1464466094067262);
    close(EaseOutCubic(.5),.875);
    close(EaseInCubic(.5),.125);
    close(EaseOutBack(.5),1.0876975);
    close(EaseOutBack(1),1);
    close(RectangleTween::EaseProgress(.5),.5625);
    close(RowOutBezier(.5),.1277982760034788);
    close(RowInBezier(.5),.8722017239965212);

    const RECT work{-1440,-100,0,800}, box{-240,644,-48,764};
    const auto right=CardExitTarget(work,box,true), left=CardExitTarget(work,box,false);
    if (right.x!=32 || left.x!=-1664 || right.y!=644 || left.y!=644) Check(E_FAIL);
    Tween fly;
    fly.Start(1,CardExit,EaseInOutSine,100,true,true);
    fly.Tick(500);
    close(fly.value,0);
    fly.Tick(680);
    close(CardExitOpacity(fly.value),.5);
    const POINT from{box.left,box.top};
    if (Interpolate(from,right,fly.value).x!=-104 || Interpolate(from,left,fly.value).x!=-952) Check(E_FAIL);
    fly.Tick(860);
    close(CardExitOpacity(fly.value),0);
    if (fly.active) Check(E_FAIL);

    const auto enter=CardEnterOrigin(work,box,StackGutter);
    if (enter.x!=box.left || enter.y!=656) Check(E_FAIL);
    Tween arrive, stack, freeze;
    arrive.Start(1,CardEnter,EaseOutBack,10);
    arrive.Tick(60);
    if (Interpolate(enter,from,arrive.value).y!=643) Check(E_FAIL);
    arrive.Tick(110);
    if (arrive.active || Interpolate(enter,from,arrive.value).y!=644) Check(E_FAIL);
    stack.Start(1,Restack,EaseOutCubic,10);
    stack.Tick(150);
    close(stack.value,.875);
    stack.Tick(290);
    if (stack.active) Check(E_FAIL);
    freeze.Start(1,Freeze,EaseInOutSine,10,true,true);
    freeze.Tick(20);
    freeze.Tick(65);
    close(freeze.value,.5);
    freeze.Tick(110);
    if (freeze.active || freeze.value!=1) Check(E_FAIL);

    RectangleTween glide;
    const RECT first{-20,0,28,20}, second{20,0,76,20}, third{90,10,140,40};
    glide.Retarget(first,second,100);
    glide.Tick(200);
    const RECT midpoint{2,0,55,20};
    if (!EqualRect(&glide.current,&midpoint)) Check(E_FAIL);
    glide.Retarget(first,third,200);
    if (!EqualRect(&glide.current,&midpoint)) Check(E_FAIL);
    glide.Tick(400);
    if (!EqualRect(&glide.current,&third) || glide.amount.active) Check(E_FAIL);

    Tween pinChrome, pinDim{1}, pinVisibility{1};
    pinChrome.Start(1,Quick,EaseOutCubic,0);
    pinDim.Start(.85,Quick,EaseOutCubic,0);
    pinVisibility.Start(0,Quick,EaseInCubic,0);
    pinChrome.Tick(70);
    pinDim.Tick(70);
    pinVisibility.Tick(70);
    close(pinChrome.value,.875);
    close(pinDim.value,.86875);
    close(pinVisibility.value,.875);
    pinVisibility.Start(1,Quick,EaseOutCubic,70);
    pinVisibility.Tick(70);
    close(pinVisibility.value,.875);
    pinVisibility.Tick(210);
    if (pinVisibility.active || Round(pinVisibility.value*178)!=178) Check(E_FAIL);
    if (SwapRow(0,1,true) || SwapRow(1,1,true) || SwapRow(1,2,false) ||
        !SwapRow(1,2,true) || !SwapRow(1,0,true)) Check(E_FAIL);
    close(RowLeaving(RowOut).y,7);
    close(RowLeaving(RowOut).opacity,0);
    close(RowArriving(RowDelay).y,-6);
    close(RowArriving(RowDelay).opacity,0);
    close(RowArriving(RowDelay+RowIn).opacity,1);

    const auto window=CreateWindowExW(0,L"STATIC",L"",0,0,0,1,1,HWND_MESSAGE,nullptr,GetModuleHandleW(nullptr),nullptr);
    if (!window) Check(E_FAIL);
    struct Window { HWND handle; ~Window() { DestroyWindow(handle); } } cleanup{window};
    if (FrameTimer::ActiveCount()!=0) Check(E_FAIL);
    {
        FrameTimer timer;
        timer.Sync(window,true);
        timer.Sync(window,true);
        if (FrameTimer::ActiveCount()!=1) Check(E_FAIL);
        timer.Sync(window,false);
        if (FrameTimer::ActiveCount()!=0) Check(E_FAIL);
        timer.Sync(window,true);
    }
    Sleep(25);
    MSG event{};
    if (FrameTimer::ActiveCount()!=0 || PeekMessageW(&event,window,WM_TIMER,WM_TIMER,PM_REMOVE)) Check(E_FAIL);
}

int SelfTest(const wchar_t* report, const wchar_t* video) {
    FILE* out{};
    if (_wfopen_s(&out, report, L"wb")) return 10;
    Desktop desktop;
    ComPtr<ID3D11Device> gpu;
    ComPtr<ID3D11DeviceContext> context;
    Result conceal, motionParity;
    motionParity.Run(TestMotionParity);
    std::array<ConcealMetrics, 2> concealText{};
    std::array<unsigned, 4> concealRegion{};
    Result nativeDevice, duplication, overlay, crop, rotation, editor, ocr, recording, color, redactions, wgc, aspects;
    Result editorTools, composition, magnifierPrivacy, imageFiles, uri, history, gif, videoEdit;
    Result selectorGeometry, selectorActions, cardLayout, editorHandles, audioMix, cardVisual, editorVisual, hudVisual, settings, settingsVisual, historyVisual;
    std::vector<double> captureSamples, reconnectSamples, uncachedAcquireSamples, cropSamples, overlaySamples, warmFreezeSamples;
    double coldOverlayMs{};
    unsigned warmFreshCount{};
    EncodeResult encode{};
    double editorMs{};
    unsigned waitTimeouts{}, monitorCount{};
    nativeDevice.Run([&] {
        Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            nullptr, 0, D3D11_SDK_VERSION, &gpu, nullptr, &context));
    });
    auto requireDevice = [&] { Check(nativeDevice.error); };
    recording.Run([&] { encode = TestRecorder(video, 120); });
    crop.Run([&] { requireDevice(); CropFixture(gpu.Get(), context.Get()); });
    rotation.Run([&] { requireDevice(); TestRotation(gpu.Get(), context.Get()); });
    duplication.Run([&] {
        desktop.Initialize();
        monitorCount = static_cast<unsigned>(desktop.displays.size());
        desktop.Freeze(250, false);
        for (unsigned attempt = 0; attempt < 40 && uncachedAcquireSamples.size() < 20; ++attempt) {
            const auto start = Now();
            try { desktop.Freeze(35, false); }
            catch (HRESULT hr) {
                if (hr != DXGI_ERROR_WAIT_TIMEOUT) throw;
                ++waitTimeouts;
                continue;
            }
            uncachedAcquireSamples.push_back(Milliseconds(start));
        }
        for (unsigned run = 0; run < 20; ++run) {
            const auto reconnect = Now();
            desktop.ReopenDuplication();
            reconnectSamples.push_back(Milliseconds(reconnect));
            const auto start = Now();
            desktop.Freeze(250, false);
            captureSamples.push_back(Milliseconds(start));
            auto b = desktop.displays.front().bounds;
            const RECT region{b.left, b.top, b.left + (std::min)(400, Width(b)),
                b.top + (std::min)(400, Height(b))};
            const auto read = Now();
            auto image = desktop.Crop(region);
            if (image.pixels.empty()) Check(E_FAIL);
            cropSamples.push_back(Milliseconds(read));
        }
        if (captureSamples.size() != 20) Check(DXGI_ERROR_WAIT_TIMEOUT);
    });
    overlay.Run([&] {
        if (desktop.displays.empty()) Check(DXGI_ERROR_NOT_FOUND);
        // Check the compositor on its own even when this session cannot duplicate an output.
        if (std::any_of(desktop.displays.begin(),desktop.displays.end(),[](const Display& d){return !d.snapshot;}))
            desktop.Freeze(500, true);
        coldOverlayMs = TestOverlay(desktop);
        for (int i = 0; i < 20; ++i) {
            if (SUCCEEDED(duplication.error)) {
                const auto start = Now();
                if (desktop.Freeze(0, false)) ++warmFreshCount;
                warmFreezeSamples.push_back(Milliseconds(start));
            }
            overlaySamples.push_back(TestOverlay(desktop));
        }
    });
    editor.Run([&] { requireDevice(); editorMs = TestEditor(gpu.Get()); });
    ocr.Run([&] { requireDevice(); TestOcr(gpu.Get()); });
    color.Run(TestCaptureActions);
    aspects.Run(TestRecordingAspects);
    conceal.Run([&] { requireDevice(); TestConceal(gpu.Get(),concealText,concealRegion); });
    redactions.Run([&] { requireDevice(); TestRedactions(gpu.Get()); });
    wgc.Run([&] {
        if (desktop.displays.empty()) Check(E_FAIL);
        auto display = desktop.displays.front();
        display.snapshot.Reset();
        auto stream = OpenWgc(display);
        const auto start = Now();
        while (!PollWgc(*stream, display)) {
            if (Milliseconds(start) > 1500) Check(HRESULT_FROM_WIN32(ERROR_TIMEOUT));
            Sleep(5);
        }
        if (!display.snapshot || std::string_view(display.backend) != "wgc") Check(E_FAIL);
    });
    editorTools.Run([&] { requireDevice(); TestEditorTools(gpu.Get()); });
    composition.Run([&] { requireDevice(); TestEditorComposition(gpu.Get()); });
    magnifierPrivacy.Run([&] { requireDevice(); TestEditorPrivacy(gpu.Get()); });
    imageFiles.Run([&] { TestImageFiles(report); });
    uri.Run(TestEditRoute);
    history.Run(TestHistoryModel);
    Result historyPersistence;
    historyPersistence.Run([&] { requireDevice(); Check(recording.error); TestHistoryPersistence(gpu.Get(),report,video); });
    gif.Run([&] { TestGifEdit(report); });
    videoEdit.Run([&] { Check(recording.error); TestVideoEdit(video); });
    selectorGeometry.Run(TestSelectorGeometry);
    selectorActions.Run(TestSelectorActions);
    cardLayout.Run(TestCardLayout);
    editorHandles.Run(TestEditorHandles);
    audioMix.Run(TestRecordingAudioMix);
    settings.Run(TestSettings);
    const auto proof = [&](const Image& image, UINT w, UINT h) {
        if (image.width != w || image.height != h || image.pixels.size() != size_t(w)*h*4) Check(E_FAIL);
        const auto first = image.pixels.data();
        size_t differences{};
        for (size_t i = 0; i < image.pixels.size(); i += 4)
            if (memcmp(first,image.pixels.data()+i,3)) ++differences;
        if (differences < size_t(w)*h/10) Check(E_FAIL);
    };
    const auto expectPixel = [](const Image& image,UINT x,UINT y,uint32_t rgb) {
        const auto offset=(size_t(y)*image.width+x)*4;
        if (image.pixels[offset]!=BYTE(rgb) || image.pixels[offset+1]!=BYTE(rgb>>8) ||
            image.pixels[offset+2]!=BYTE(rgb>>16)) Check(E_FAIL);
    };
    cardVisual.Run([&] {
        requireDevice();
        const auto card=CardVisual(gpu.Get(),false);
        proof(card,192,120);
        const auto picker=CardVisual(gpu.Get(),true);
        proof(picker,440,259);
        expectPixel(picker,27,130,0xFFA020);
        expectPixel(picker,380,196,0x38383B);
    });
    editorVisual.Run([&] {
        requireDevice();
        const auto editor=EditorVisual(gpu.Get());
        proof(editor,1288,783);
        expectPixel(editor,4,20,0x262628);
        expectPixel(editor,10,400,0x1C1C1E);
        expectPixel(editor,53,761,0x0A73E0);
    });
    hudVisual.Run([&] {
        requireDevice();
        const auto hud=RecorderVisual(gpu.Get());
        proof(hud,600,294);
        expectPixel(hud,79,96,0x1C1C1E);
        expectPixel(hud,371,157,0x38383B);
        expectPixel(hud,371,189,0x0A84FF);
    });
    settingsVisual.Run([&] {
        requireDevice();
        const auto image=SettingsVisual(gpu.Get());
        proof(image,760,740);
        expectPixel(image,32,32,0x25384F);
        expectPixel(image,12,350,0x1C1C1E);
    });
    historyVisual.Run([&] {
        requireDevice();
        TestHistoryBulkSelection();
        const auto image=HistoryVisual(gpu.Get());
        proof(image,1200,760);
        expectPixel(image,30,80,0x0A73E0);
        expectPixel(image,43,245,0x1959A8);
    });
#ifdef WINSHOT_USE_RUST_CORE
    Result core, editableProject, blackout, spotlight, wholeErase, rotate, flatExport, settingsPersistence, recordedMp4, trimOnly, partialErase, revisions, pinLock, arrowHeads, importedLayer;
    blackout.Run([&] { requireDevice(); TestEditorPixels(gpu.Get(),true); });
    spotlight.Run([&] { requireDevice(); TestEditorPixels(gpu.Get(),false); });
    wholeErase.Run([&] { requireDevice(); TestWholeInkErase(gpu.Get()); });
    rotate.Run([&] { requireDevice(); TestEditorExport(gpu.Get(),true); });
    flatExport.Run([&] { requireDevice(); TestEditorExport(gpu.Get(),false); });
    settingsPersistence.Run([&] { TestSettingsPersistence(report); });
    recordedMp4.Run([&] { Check(recording.error); TestRecordedMp4(video); });
    trimOnly.Run([&] { Check(recording.error); TestVideoTrim(video); });
    partialErase.Run([&] { requireDevice(); TestEditorHistory(gpu.Get()); });
    revisions.Run([&] { requireDevice(); TestEditorRevisions(gpu.Get()); });
    pinLock.Run(TestPinLock);
    arrowHeads.Run([&] { requireDevice(); TestArrowHeads(gpu.Get()); });
    importedLayer.Run([&] { requireDevice(); TestImportedLayer(gpu.Get(),report); });
    struct ContractCheck { const char* id; void (*test)(); Result result{}; };
    ContractCheck contract[]{
        {"rust_gdiplus_bilinear_sampling", CheckNativeSampling},
        {"CAP-016", TestSelectorNudge},
        {"CAP-017", TestSelectorEdges},
        {"CAP-024", CheckCrop},
        {"CLR-003", [] { CheckColorRow(0); }},
        {"CLR-004", [] { CheckColorRow(1); }},
        {"CLR-005", [] { CheckColorRow(2); }},
        {"CLR-006", [] { CheckColorRow(3); }},
        {"CLR-007", TestDisplayP3},
        {"REC-003", CheckAspects},
        {"scroll_controls_four_directions", CheckScrollControls},
        {"scroll_split_view_reversal", CheckScrollSplitView},
        {"scroll_late_tile_and_jump_button", CheckScrollLateTile},
        {"SCR-001", [] { CheckScroll(L"vertical", {29, 29, 26}); }},
        {"SCR-002", [] { CheckScroll(L"upward", {-27, -30, -27}); }},
        {"SCR-003", [] { CheckScroll(L"horizontal", {32, 35, 28}, WINSHOT_HORIZONTAL); }},
        {"SCR-004", [] { CheckScroll(L"sticky-header", {27, 26, 27}); }},
        {"SCR-005", [] { CheckScroll(L"animated-sidebar", {31, 29, 26}, WINSHOT_VERTICAL, 84); }},
        {"SCR-006", [] { CheckScroll(L"lazy-load", {30, 0, 0, 26, 26}); }},
        {"SCR-007", [] { CheckScroll(L"ambiguous-refusal", {0, 0}, WINSHOT_VERTICAL, 0, WINSHOT_AMBIGUOUS); }},
        {"SCR-012", [] {
            CheckScroll(L"reversal", {28, 28, -28, 28, 28});
            CheckScroll(L"horizontal-reversal", {32, 32, -32, 32, 32}, WINSHOT_HORIZONTAL);
        }},
        {"SCR-013", [] { CheckScroll(L"vertical", {29}, WINSHOT_VERTICAL, 0, WINSHOT_LIMIT); }},
        {"SCR-015", [] {
            CheckScroll(L"sticky-header", {27, 26, 27});
            CheckScroll(L"animated-sidebar", {31, 29, 26}, WINSHOT_VERTICAL, 84);
            CheckScroll(L"ambiguous-refusal", {0, 0}, WINSHOT_VERTICAL, 0, WINSHOT_AMBIGUOUS);
        }},
        {"OCR-004", [] { TestOcrFormatting(false); }},
        {"OCR-005", [] { TestOcrFormatting(true); }},
        {"OCR-006", CheckQr},
        {"EDT-065", CheckProjectArchive},
        {"EDT-067", CheckBlackout},
        {"VID-003", [] { TestVideoRange(false); }},
        {"VID-007", [] { TestVideoRange(true); }},
        {"GIF-002", [] { CheckGif(1, 3, false, {1,2,3}); CheckGif(3, 3, false, {3}); }},
        {"GIF-004", CheckGifSpeed},
        {"GIF-005", TestGifLoops},
        {"GIF-007", CheckGifTiming},
        {"SET-009", CheckImageExports},
        {"GIF-006", [] { CheckGif(1, 4, true, {1,2,3,4,3,2}); CheckGif(2, 2, true, {2}); }},
    };
    for (auto& item : contract) item.result.Run(item.test);
    core.Run(TestCoreBridge);
    editableProject.Run([&] { requireDevice(); TestEditableProject(gpu.Get()); });
#endif
    struct NativeCheck {
        const char* id;
        void (*test)(ID3D11Device*, PCWSTR);
        Result result{};
    };
    NativeCheck nativeChecks[]{
        {"warm_card_device_and_latency",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestWarmCards); }},
        {"warm_editor_activation",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestWarmEditors); }},
        {"selector_replacement_and_idle_release",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestCaptureDispatch); }},
        {"antialiased_quick_access_and_color_picker",ui::TestCardCorners},
        {"antialiased_recorder_setup_and_live_pill",ui::TestHudCorners},
        {"app_icon_resource_16_32_48_256",[](ID3D11Device*,PCWSTR){ TestAppIcon(); }},
#ifdef WINSHOT_USE_RUST_CORE
        {"adaptive_scroll_hud",[](ID3D11Device*,PCWSTR report){ TestScrollHud(report); }},
#endif
        {"ocr_result_card",[](ID3D11Device*,PCWSTR report){ TestResultCard(report); }},
        {"settings_v2_general",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,0,report); }},
        {"settings_v2_shortcuts",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,1,report); }},
        {"settings_v2_quick_access",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,2,report); }},
        {"settings_v2_recording",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,3,report); }},
        {"settings_v2_screenshots",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,4,report); }},
        {"settings_v2_annotate",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,5,report); }},
        {"settings_v2_advanced",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,6,report); }},
        {"settings_v2_about",[](ID3D11Device* device,PCWSTR report){ TestSettingsPage(device,7,report); }},
        {"CFG-001",[](ID3D11Device*,PCWSTR report){ TestConfiguredExport(report,1); }},
        {"CFG-002",[](ID3D11Device*,PCWSTR report){ TestConfiguredExport(report,2); }},
        {"settings_v2_export_jpeg",[](ID3D11Device*,PCWSTR report){ TestConfiguredExport(report,3); }},
#ifdef WINSHOT_USE_RUST_CORE
        {"settings_v2_export_webp",[](ID3D11Device*,PCWSTR report){ TestConfiguredExport(report,4); }},
#endif
        {"CFG-003",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,0,Action::Region); }},
        {"CFG-004",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,7,Action::Window); }},
        {"CFG-005",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,1,Action::Fullscreen); }},
        {"CFG-006",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,2,Action::Record); }},
        {"CFG-007",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,3,Action::Ocr); }},
        {"CFG-008",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,5,Action::Scroll); }},
        {"CFG-009",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,9,Action::Previous); TestPreviousRegion(); }},
        {"CFG-010",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,6,Action::All); }},
        {"CFG-011",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,8,Action::History); }},
        {"CFG-014",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,10,Action::Measure); }},
        {"CFG-012",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,13,Action::SelfTimer); }},
        {"CFG-013",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,14,Action::LoadClipboard); }},
        {"CFG-015",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,4,Action::Color); }},
        {"CFG-016",[](ID3D11Device* device,PCWSTR report){ OnTestDesktop([&]{ TestSelectorInput(device,report,16); }); }},
        {"MSR-002",[](ID3D11Device* device,PCWSTR report){ OnTestDesktop([&]{ TestSelectorInput(device,report,16); }); }},
        {"MSR-003",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestMeasurementGuides); }},
        {"CAP-015",[](ID3D11Device* device,PCWSTR report){ OnTestDesktop([&]{ TestSelectorInput(device,report,15); }); }},
        {"CAP-030",[](ID3D11Device* device,PCWSTR report){ OnTestDesktop([&]{ TestSelectorInput(device,report,30); }); }},
        {"window_and_region_popup_targets",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestPopupWindowTargets); }},
        {"CFG-017",[](ID3D11Device* device,PCWSTR report){ TestConfiguredRecording(device,report,false); }},
        {"CFG-018",[](ID3D11Device* device,PCWSTR report){ TestConfiguredRecording(device,report,true); }},
        {"CFG-021",[](ID3D11Device*,PCWSTR report){ TestConfiguredExport(report,21); }},
        {"CFG-023",[](ID3D11Device*,PCWSTR report){ TestSelfTimer(report); }},
        {"CFG-024",[](ID3D11Device* device,PCWSTR report){ TestScreenshotCursor(device,report); }},
        {"CAP-019",[](ID3D11Device* device,PCWSTR report){ TestScreenshotCursor(device,report); }},
        {"CAP-022",[](ID3D11Device* device,PCWSTR){ TestMixedDpiGeometry(device); }},
        {"CAP-023",[](ID3D11Device* device,PCWSTR report){ TestScreenshotScale(device,report,false); }},
        {"CFG-022",[](ID3D11Device* device,PCWSTR report){ TestScreenshotScale(device,report,true); }},
        {"CFG-096",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,11,Action::TogglePins); }},
        {"CFG-097",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,12,Action::ClosePins); }},
        {"PIN-004",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestPinVisibility); }},
        {"PIN-006",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestPinActions,true); }},
        {"quick_access_print_fit",[](ID3D11Device*,PCWSTR){ TestPrintFit(); }},
        {"QAC-011",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestCardSaveAs(report); },true); }},
        {"QAC-005",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestCardPin); }},
        {"QAC-013",[](ID3D11Device*,PCWSTR report){ TestCardOpenWith(report); }},
        {"history_large_library_selection_rotate_rename_and_bounds",[](ID3D11Device*,PCWSTR report){ TestHistoryRound16(report); }},
        {"pin_smaller_work_area",[](ID3D11Device*,PCWSTR){ TestPinWorkArea(); }},
        {"windows_share_storage_payload",[](ID3D11Device*,PCWSTR report){ TestSharePayload(report); }},
        {"SET-003",TestSettingsCompatibility},
        {"SET-SHIPPED",[](ID3D11Device*,PCWSTR report){ TestShippedSettingsSnapshot(report); }},
        {"EDT-FRAME-0",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestEditorFrameZero); }},
        {"CAP-CHROME",[](ID3D11Device* device,PCWSTR){ TestSelectorChrome(device); }},
        {"CFG-PIN-LAST",[](ID3D11Device*,PCWSTR report){ TestShortcutBinding(report,15,Action::PinLast); }},
        {"QAC-016",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestCardRestore); }},
        {"QAC-007",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{TestCardEditorReturn(QuickEdit::Backdrop);}); }},
        {"QAC-009",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{TestCardEditorReturn(QuickEdit::Resize);}); }},
        {"QAC-019",[](ID3D11Device* device,PCWSTR){ QuickAccessPlacementProof(device); }},
        {"QAC-020",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestCardFocusedKeys); }},
        {"CFG-081",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestCardSave(report); },true); }},
        {"CFG-033",[](ID3D11Device* device,PCWSTR report){ TestRecordingPreference(device,report,33); }},
        {"CFG-083",[](ID3D11Device* device,PCWSTR report){ TestRecordingPreference(device,report,83); }},
        {"recording_controls_scale_area_and_key_positions",[](ID3D11Device*,PCWSTR report){ TestRecordingSession(report); }},
        {"REC-016",[](ID3D11Device* device,PCWSTR){ TestRecordingHud(device); }},
        {"REC-023",[](ID3D11Device*,PCWSTR report){ TestRecordingCollision(report); }},
        {"CFG-038",[](ID3D11Device* device,PCWSTR report){ TestRecordingQuality(device,report); }},
        {"CFG-039",[](ID3D11Device* device,PCWSTR report){ TestOcr(device,report,39); }},
        {"CFG-040",[](ID3D11Device*,PCWSTR report){ TestEditorTopmost(report); }},
        {"CFG-042",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestDrawingPreference(report,42); }); }},
        {"CFG-043",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestDrawingPreference(report,43); }); }},
        {"EDT-003",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestDrawingPreference(report,3); }); }},
        {"EDT-007",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestDrawingPreference(report,7); }); }},
        {"EDT-011",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestDrawingPreference(report,11); }); }},
        {"EDT-012",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestDrawingPreference(report,12); }); }},
        {"EDT-008",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(8); }); }},
        {"EDT-010",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(10); }); }},
        {"EDT-013",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(13); }); }},
        {"EDT-014",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(14); }); }},
        {"EDT-016",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(16); }); }},
        {"EDT-017",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(17); }); }},
        {"EDT-018",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(18); }); }},
        {"EDT-026",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(26); }); }},
        {"EDT-027",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(27); }); }},
        {"EDT-028",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(28); }); }},
        {"EDT-032",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(32); }); }},
        {"EDT-040",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(40); }); }},
        {"EDT-041",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(41); }); }},
        {"EDT-045",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(45); }); }},
        {"EDT-046",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(46); }); }},
        {"EDT-047",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(47); }); }},
        {"EDT-049",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(49); }); }},
        {"EDT-004",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,4); }},
        {"EDT-015",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,15); }},
        {"EDT-019",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,19); }},
        {"EDT-020",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,20); }},
        {"EDT-021",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,21); }},
        {"EDT-022",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,22); }},
        {"EDT-023",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,23); }},
        {"EDT-024",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,24); }},
        {"EDT-025",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,25); }},
        {"EDT-030",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestEditorWordRedaction); }},
        {"EDT-042",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,42); }},
        {"EDT-043",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,43); }},
        {"EDT-048",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,48); }},
        {"EDT-050",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,50); }},
        {"EDT-051",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,51); }},
        {"EDT-055",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestEditorMarkClipboard); }},
        {"EDT-057",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,57); }},
        {"EDT-058",[](ID3D11Device* device,PCWSTR){ Round12EditorProof(device,58); }},
        {"EDT-062",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{TestEditorPreferences(false);}); }},
        {"EDT-063",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{TestEditorPreferences(true);}); }},
        {"EDT-064",[](ID3D11Device* device,PCWSTR){
            Round12EditorProof(device,64);
            OnTestDesktop(TestEditorKeyboardLayout,true);
        }},
        {"EDT-068",[](ID3D11Device*,PCWSTR){ OnTestDesktop(TestEditorHandoffs,true); }},
        {"CLR-009",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestRound11Editor(109); }); }},
        {"EDT-069",[](ID3D11Device*,PCWSTR report){ OnTestDesktop([&]{ TestEditorTopmostLive(report); }); }},
        {"EDT-038",[](ID3D11Device* device,PCWSTR report){ TestAddCapture(device,report,false); }},
        {"EDT-039",[](ID3D11Device* device,PCWSTR report){ TestAddCapture(device,report,true); }},
        {"CFG-041",[](ID3D11Device* device,PCWSTR report){ TestAddCapture(device,report,false); }},
        {"CFG-090",[](ID3D11Device*,PCWSTR report){ TestGifPreferences(report,90); }},
        {"CFG-091",[](ID3D11Device*,PCWSTR report){ TestGifPreferences(report,91); }},
        {"CFG-092",[](ID3D11Device*,PCWSTR report){ TestGifPreferences(report,92); }},
        {"EDT-060",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestEditorViewport(60); }); }},
        {"EDT-061",[](ID3D11Device*,PCWSTR){ OnTestDesktop([]{ TestEditorViewport(61); }); }},
        {"CFG-044",[](ID3D11Device*,PCWSTR report){ TestHistorySettings(report,44); }},
        {"CFG-045",[](ID3D11Device*,PCWSTR report){ TestHistorySettings(report,45); }},
        {"CFG-059",[](ID3D11Device* device,PCWSTR report){ TestSelectorSettings(device,report,59); }},
        {"CFG-060",[](ID3D11Device* device,PCWSTR report){ TestSelectorSettings(device,report,60); }},
        {"CFG-061",[](ID3D11Device* device,PCWSTR report){ TestSelectorSettings(device,report,61); }},
        {"CFG-062",[](ID3D11Device* device,PCWSTR report){ TestSelectorSettings(device,report,62); }},
        {"CFG-065",[](ID3D11Device* device,PCWSTR report){ TestSelectorSettings(device,report,65); }},
        {"CFG-070",[](ID3D11Device*,PCWSTR report){ TestScreenshotSave(report); }},
        {"CFG-072",[](ID3D11Device*,PCWSTR report){ TestScreenshotPin(report); }},
        {"CFG-074",[](ID3D11Device*,PCWSTR report){ TestCardDismiss(report,false); }},
        {"CFG-075",[](ID3D11Device*,PCWSTR report){ TestCardDismiss(report,true); }},
        {"CFG-076",[](ID3D11Device* device,PCWSTR report){ TestCardPlacement(device,report,false); }},
        {"CFG-078",[](ID3D11Device* device,PCWSTR report){ TestCardPlacement(device,report,true); }},
        {"CAP-005",[](ID3D11Device*,PCWSTR){ TestPreviousRegion(); }},
        {"CFG-100",[](ID3D11Device* device,PCWSTR report){ TestOcr(device,report,100); }},
        {"CFG-099",[](ID3D11Device* device,PCWSTR report){ TestOcr(device,report,99); }},
        {"MSR-001",[](ID3D11Device* device,PCWSTR){ TestMeasurement(device,false); }},
        {"MSR-004",[](ID3D11Device* device,PCWSTR){ TestMeasurement(device,true); }},
        {"GIF-003",[](ID3D11Device*,PCWSTR report){ TestGifOutput(report,false); }},
        {"GIF-008",[](ID3D11Device*,PCWSTR report){ TestGifOutput(report,true); }},
        {"SET-008",[](ID3D11Device*,PCWSTR report){ TestFilenameTemplate(report); }},
        {"OS-010",[](ID3D11Device*,PCWSTR report){ TestCaptureUri(report,false); }},
        {"OS-011",[](ID3D11Device*,PCWSTR report){ TestCaptureUri(report,true); }},
        {"EDT-033",[](ID3D11Device* device,PCWSTR){ TestEditorCrop(device); }},
        {"EDT-035",[](ID3D11Device* device,PCWSTR){ TestEditorFlip(device); }},
        {"EDT-036",[](ID3D11Device* device,PCWSTR){ TestEditorResize(device); }},
        {"EDT-052",[](ID3D11Device*,PCWSTR){ TestMarkCommands(52); }},
        {"EDT-053",[](ID3D11Device*,PCWSTR){ TestMarkCommands(53); }},
        {"EDT-054",[](ID3D11Device*,PCWSTR){ TestMarkCommands(54); }},
        {"EDT-056",[](ID3D11Device*,PCWSTR){ TestMarkCommands(56); }},
        {"EDT-001",[](ID3D11Device*,PCWSTR report){ TestEditorOpenFile(report); }},
        {"HIS-002",[](ID3D11Device*,PCWSTR report){ TestHistorySettings(report,2); TestHistoryModel(); }},
        {"HIS-003",[](ID3D11Device*,PCWSTR report){ TestHistorySort(report); }},
        {"OCR-002",[](ID3D11Device* device,PCWSTR report){ TestOcr(device,report,2); }},
    };
    for (auto& item : nativeChecks) item.result.Run([&] {
        requireDevice();
        item.test(gpu.Get(),report);
    });
    struct WindowCheck { const char* id; unsigned control; Result result{}; };
    WindowCheck cardChecks[]{{"QAC-001",1},{"QAC-008",8},{"QAC-012",12},{"QAC-021",21},
        {"VID-001",101},{"GIF-001",102}};
    for (auto& item : cardChecks) item.result.Run([&] {
        Check(recording.error);
        if (item.control>=101) OnTestDesktop([&] { TestMediaPlayback(item.control==101 ? video : report,item.control==102); });
        else OnTestDesktop([&] { TestCardEditing(report,video,item.control); });
    });
    WindowCheck windowChecks[]{{"CFG-066",66},{"CFG-067",67},{"CFG-071",71},{"CFG-073",73},
        {"SET-005",105},{"SET-006",106},{"REC-024",124}};
    for (auto& item : windowChecks) item.result.Run([&] {
        requireDevice();
        Check(recording.error);
        if (item.control<100) OnTestDesktop([&] { TestPostCaptureWindows(report,video,item.control); });
        else {
            const bool still=item.control==105;
            InClipboardTestProcess(report,video,still ? 68 : 69);
            OnTestDesktop([&] { TestCombinedCaptureWindows(report,video,still); });
        }
    });
    WindowCheck clipboardChecks[]{{"QAC-002",2},{"CFG-068",68},{"CFG-069",69},
        {"EDT-002",102},{"MSR-005",105},{"QAC-006",106},{"clipboard_image_png_and_text",13},{"OS-014",14},{"CFG-079",79},{"QAC-018",79}};
    for (auto& item : clipboardChecks)
        item.result.Run([&] { InClipboardTestProcess(report,video,item.control); });
    fprintf(out, "{\n  \"monitor_count\": %u,\n  \"rust_core_abi\": %u,\n", monitorCount, CoreVersion());
    fprintf(out, "  \"conceal_region_max_error\": [%u,%u,%u,%u],\n",
        concealRegion[0], concealRegion[1], concealRegion[2], concealRegion[3]);
    fprintf(out, "  \"conceal_text\": [");
    for (size_t i=0; i<concealText.size(); ++i) {
        const auto& m=concealText[i];
        fprintf(out, "%s{\"words\":%u,\"outside_unchanged\":%u,\"blur_changed\":%u,\"pixelate_changed\":%u,"
            "\"light_edges\":%u,\"strong_edges\":%u,\"erase_max_error\":%u}", i ? "," : "",
            m.words,m.unchanged,m.blurred,m.pixelated,m.lightEdges,m.strongEdges,m.eraseError);
    }
    fprintf(out, "],\n  \"checks\": {\n    ");
    motionParity.Print(out, "shipped_motion_parity_and_idle_timer_release");
    fprintf(out, ",\n    "); nativeDevice.Print(out, "hardware_d3d11");
    fprintf(out, ",\n    "); crop.Print(out, "negative_origin_crop_hex_and_png");
    fprintf(out, ",\n    "); rotation.Print(out, "synthetic_gpu_portrait_rotation");
    fprintf(out, ",\n    "); duplication.Print(out, "dxgi_20_frames_with_reopen");
    fprintf(out, ",\n    "); overlay.Print(out, "dcomp_hidden_commit");
    fprintf(out, ",\n    "); editor.Print(out, "d2d_fixture_and_opaque_pixel");
    fprintf(out, ",\n    "); ocr.Print(out, "ocr_horizontal_and_rotated_fixture");
    fprintf(out, ",\n    "); recording.Print(out, "mf_hardware_h264_aac_4k60");
    fprintf(out, ",\n    "); color.Print(out, "native_four_format_color_picker");
    fprintf(out, ",\n    "); conceal.Print(out, "winrt_text_conceal_and_background_erase");
    fprintf(out, ",\n    "); redactions.Print(out, "flattened_redaction_pixels_and_png_chunks");
    fprintf(out, ",\n    "); wgc.Print(out, "wgc_monitor_gpu_frame");
    fprintf(out, ",\n    "); aspects.Print(out, "recording_13_aspects_and_freeform");
    fprintf(out, ",\n    "); editorTools.Print(out, "d2d_paths_counters_erasers_undo_redo");
    fprintf(out, ",\n    "); composition.Print(out, "d2d_image_layer_spotlight_background_crop");
    fprintf(out, ",\n    "); magnifierPrivacy.Print(out, "d2d_magnifier_does_not_duplicate_redacted_pixels");
    fprintf(out, ",\n    "); imageFiles.Print(out, "wic_image_import_round_trip");
    fprintf(out, ",\n    "); uri.Print(out, "local_edit_and_history_url_routes");
    fprintf(out, ",\n    "); history.Print(out, "local_history_order_and_deduplication");
    fprintf(out, ",\n    "); historyPersistence.Print(out, "HIS-001");
    fprintf(out, ",\n    "); gif.Print(out, "gif_ping_pong_loop_cumulative_delay_and_decode");
    fprintf(out, ",\n    "); videoEdit.Print(out, "video_preview_trim_resolution_fps_and_audio");
    fprintf(out, ",\n    "); selectorGeometry.Print(out, "selector_resize_and_move_across_negative_origin");
    fprintf(out, ",\n    "); selectorActions.Print(out, "selector_action_bar_hit_and_copy");
    fprintf(out, ",\n    "); cardLayout.Print(out, "card_hit_targets_and_recent_swatches");
    fprintf(out, ",\n    "); editorHandles.Print(out, "editor_bend_endpoint_resize_and_hit_testing");
    fprintf(out, ",\n    "); audioMix.Print(out, "recorder_hud_targets_and_saturating_mix");
    fprintf(out, ",\n    "); cardVisual.Print(out, "offscreen_quick_access_and_color_picker");
    fprintf(out, ",\n    "); editorVisual.Print(out, "offscreen_editor_toolbar_and_document");
    fprintf(out, ",\n    "); hudVisual.Print(out, "offscreen_recording_hud");
    fprintf(out, ",\n    "); settings.Print(out, "settings_hotkey_and_filename_template");
    fprintf(out, ",\n    "); settingsVisual.Print(out, "offscreen_general_settings_and_capture_matrix");
    fprintf(out, ",\n    "); historyVisual.Print(out, "history_bulk_selection_and_render");
#ifdef WINSHOT_USE_RUST_CORE
    fprintf(out, ",\n    "); core.Print(out, "rust_scroll_document_webp_gif_bridge");
    fprintf(out, ",\n    "); editableProject.Print(out, "rust_v1_project_editable_round_trip");
    for (const auto& [id,result] : {std::pair{"EDT-005",&wholeErase}, {"EDT-029",&blackout},
         {"EDT-031",&spotlight}, {"EDT-034",&rotate}, {"EDT-066",&flatExport},
         {"EDT-044",&editableProject}, {"OCR-003",&ocr}, {"SET-001",&settingsPersistence},
         {"REC-004",&recordedMp4}, {"VID-004",&trimOnly}, {"EDT-006",&partialErase},
         {"EDT-059",&revisions}, {"EDT-009",&arrowHeads}, {"EDT-037",&importedLayer}, {"PIN-003",&pinLock}}) {
        fprintf(out, ",\n    ");
        result->Print(out, id);
    }
    for (const auto& item : contract) {
        fprintf(out, ",\n    ");
        item.result.Print(out, item.id);
    }
#endif
    for (const auto& item : nativeChecks) {
        fprintf(out, ",\n    ");
        item.result.Print(out,item.id);
    }
    for (const auto& item : cardChecks) {
        fprintf(out,",\n    ");
        item.result.Print(out,item.id);
    }
    for (const auto& item : windowChecks) {
        fprintf(out, ",\n    ");
        item.result.Print(out,item.id);
    }
    for (const auto& item : clipboardChecks) {
        fprintf(out, ",\n    ");
        item.result.Print(out,item.id);
    }
    fprintf(out, "\n  },\n  ");
    Samples(out, "fresh_dxgi_capture_ms", captureSamples);
    fprintf(out, ",\n  "); Samples(out, "reopen_dxgi_duplication_ms", reconnectSamples);
    fprintf(out, ",\n  "); Samples(out, "continuous_fresh_dxgi_ms", uncachedAcquireSamples);
    fprintf(out, ",\n  "); Samples(out, "warm_snapshot_poll_ms", warmFreezeSamples);
    fprintf(out, ",\n  "); Samples(out, "selected_crop_readback_ms", cropSamples);
    fprintf(out, ",\n  "); Samples(out, "hidden_dcomp_commit_ms", overlaySamples);
    fprintf(out, ",\n  \"continuous_fresh_dxgi_timeout_count\": %u,\n  \"warm_snapshot_poll_fresh_count\": %u,"
        "\n  \"first_hidden_dcomp_commit_ms\": %.4f,\n  \"d2d_render_and_pixel_fence_mean_ms\": %.4f,\n",
        waitTimeouts, warmFreshCount, coldOverlayMs, editorMs);
    fprintf(out, "  \"mf_encode\": {\"frames\": %u, \"width\": 3840, \"height\": 2160, \"target_fps\": 60,"
        " \"fps_including_finalize\": %.3f, \"process_cpu_percent_of_one_core\": %.3f, \"hardware_verified\": %s,"
        " \"gpu_fixture_wall_ms\": %.3f, \"gpu_fixture_process_cpu_ms\": %.3f, \"video_submit_wall_ms\": %.3f,"
        " \"audio_submit_wall_ms\": %.3f, \"finalize_wall_ms\": %.3f, \"fps_excluding_finalize\": %.3f,"
        " \"sample_allocate_wall_ms\": %.3f, \"gpu_conversion_submit_wall_ms\": %.3f, \"video_writer_wall_ms\": %.3f}\n}\n",
        encode.frames, encode.fps, encode.cpuPercent, encode.hardware ? "true" : "false",
        encode.fixtureMs, encode.fixtureCpuMs, encode.frameSubmitMs, encode.audioSubmitMs, encode.finalizeMs,
        encode.frameSubmitMs > 0 ? 1000 * encode.frames / (encode.frameSubmitMs + encode.audioSubmitMs) : 0,
        encode.sampleAllocateMs, encode.gpuConversionSubmitMs, encode.videoWriterMs);
    fclose(out);
#ifdef WINSHOT_USE_RUST_CORE
    if (FAILED(core.error) || FAILED(editableProject.error) || FAILED(blackout.error) ||
        FAILED(spotlight.error) || FAILED(wholeErase.error) || FAILED(rotate.error) || FAILED(flatExport.error) ||
        FAILED(settingsPersistence.error) || FAILED(recordedMp4.error) || FAILED(trimOnly.error) ||
        FAILED(partialErase.error) || FAILED(revisions.error) || FAILED(pinLock.error) ||
        FAILED(arrowHeads.error) || FAILED(importedLayer.error)) return 11;
    for (const auto& item : contract) if (FAILED(item.result.error)) return 11;
#endif
    for (const auto& item : nativeChecks) if (FAILED(item.result.error)) return 11;
    for (const auto& item : windowChecks) if (FAILED(item.result.error)) return 11;
    for (const auto& item : cardChecks) if (FAILED(item.result.error)) return 11;
    for (const auto& item : clipboardChecks) if (FAILED(item.result.error)) return 11;
    return FAILED(motionParity.error) || FAILED(nativeDevice.error) || FAILED(duplication.error) || FAILED(overlay.error) || FAILED(crop.error) ||
        FAILED(rotation.error) ||
        FAILED(editor.error) || FAILED(ocr.error) || FAILED(recording.error) ||
        FAILED(color.error) || FAILED(conceal.error) || FAILED(redactions.error) || FAILED(wgc.error) || FAILED(aspects.error) ||
        FAILED(editorTools.error) || FAILED(composition.error) || FAILED(magnifierPrivacy.error) ||
        FAILED(imageFiles.error) || FAILED(uri.error) || FAILED(history.error) || FAILED(historyPersistence.error) || FAILED(gif.error) ||
        FAILED(videoEdit.error) || FAILED(selectorGeometry.error) || FAILED(selectorActions.error) ||
        FAILED(cardLayout.error) || FAILED(editorHandles.error) || FAILED(audioMix.error) ||
        FAILED(cardVisual.error) || FAILED(editorVisual.error) || FAILED(hudVisual.error) || FAILED(settings.error) || FAILED(settingsVisual.error) || FAILED(historyVisual.error) ? 11 : 0;
}
}
