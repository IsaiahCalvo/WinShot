#include <initguid.h>
#include "graphics.hpp"
#include "rust_core.hpp"
#include <d2d1effects.h>
#include <commdlg.h>
#include <windowsx.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <optional>

namespace ws {
namespace {
enum Tool { SelectTool, Pan, Pen, Highlighter, Rectangle, Ellipse, Line, Arrow, Cloud, Text,
    Callout, Step, Blur, Pixelate, Opaque, Crop, Polygon, Polyline, Eraser, PartialEraser,
    Letter, Spotlight, Magnifier, ImageLayer };
constexpr const wchar_t* ToolNames[]{L"Select", L"Pan", L"Pen", L"Highlighter", L"Rectangle", L"Ellipse",
    L"Line", L"Bendable Arrow", L"Revision Cloud", L"Text", L"Callout", L"Numbered Steps",
    L"Redact Blur", L"Redact Pixelate", L"Redact Blackout", L"Crop", L"Polygon", L"Polyline",
    L"Eraser", L"Partial Eraser", L"Letter Counter", L"Spotlight", L"Magnifier", L"Image Layer..."};
constexpr UINT ToolBase = 100;
constexpr UINT CopyId = 201, UndoId = 202, RedoId = 203, PinId = 204, PreviewId = 205, SaveId = 206;
constexpr UINT ShortcutsId = 209, BackgroundId = 210, RemoveBackgroundId = 211;
constexpr UINT HistoryId = 212;
constexpr UINT PaddingBase = 220, AspectBase = 230, ShadowId = 240, GradientId = 241;
constexpr float PaddingValues[]{0, 24, 48, 96};
constexpr float AspectValues[]{0, 1, 4.0f / 3, 16.0f / 9, 9.0f / 16};
#ifdef WINSHOT_USE_RUST_CORE
constexpr UINT WebpId = 207, QrId = 208;
void CopyQr(HWND owner, const Image& image) {
    CoreBuffer text;
    winshot_rect bounds{};
    const auto status = winshot_qr_decode(CoreImage(image), 1, &text.value, &bounds);
    if (status == WINSHOT_NOT_FOUND) {
        MessageBoxW(owner, L"No QR code found in the flattened image.", L"WinShot X", MB_OK);
        return;
    }
    if (status != WINSHOT_OK || !text.value.len || text.value.len > INT_MAX) Check(E_FAIL);
    const auto data = reinterpret_cast<const char*>(text.value.data);
    const auto bytes = static_cast<int>(text.value.len);
    const auto length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, data, bytes, nullptr, 0);
    if (!length) Check(HRESULT_FROM_WIN32(GetLastError()));
    std::wstring decoded(length, L'\0');
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, data, bytes, decoded.data(), length))
        Check(HRESULT_FROM_WIN32(GetLastError()));
    CopyText(owner, decoded);
}
#endif
constexpr wchar_t EditorClass[] = L"WinShotX.Native.Editor";

D2D1_RECT_F Box(D2D1_POINT_2F a, D2D1_POINT_2F b) {
    return {std::min(a.x,b.x), std::min(a.y,b.y), std::max(a.x,b.x), std::max(a.y,b.y)};
}
D2D1_POINT_2F Center(D2D1_RECT_F r) { return {(r.left + r.right) / 2, (r.top + r.bottom) / 2}; }
D2D1_POINT_2F Mid(D2D1_POINT_2F a, D2D1_POINT_2F b) { return {(a.x+b.x)/2, (a.y+b.y)/2}; }
struct Mark {
    Tool tool{};
    std::vector<D2D1_POINT_2F> points;
    std::wstring text;
    int step{};
    ComPtr<ID2D1Bitmap1> bitmap;
    D2D1_RECT_F Bounds() const {
        auto bounds = Box(points.front(), points.back());
        for (auto point : points) {
            bounds.left = std::min(bounds.left, point.x);
            bounds.top = std::min(bounds.top, point.y);
            bounds.right = std::max(bounds.right, point.x);
            bounds.bottom = std::max(bounds.bottom, point.y);
        }
        if (tool == Step || tool == Letter) return {bounds.left-14,bounds.top-14,bounds.right+14,bounds.bottom+14};
        if (tool == Text || tool == Callout) {
            bounds.right = std::max(bounds.right, bounds.left + std::max(92.0f, float(text.size()) * 11));
            bounds.bottom = std::max(bounds.bottom, bounds.top + 32);
        }
        return bounds;
    }
};
struct Document {
    std::vector<Mark> marks;
    std::optional<D2D1_RECT_F> crop;
    struct Background { float padding{}, aspect{}; bool shadow{}, gradient{}; };
    Background background;
};

bool IsRedaction(const Mark& mark) { return mark.tool == Opaque || mark.tool == Blur || mark.tool == Pixelate; }
bool IsPath(Tool tool) { return tool == Polygon || tool == Polyline; }
bool IsInk(Tool tool) { return tool == Pen || tool == Highlighter; }
bool Hit(D2D1_RECT_F r, D2D1_POINT_2F p, float margin) {
    return p.x >= r.left - margin && p.x <= r.right + margin &&
        p.y >= r.top - margin && p.y <= r.bottom + margin;
}
std::wstring CounterLabel(int value, bool letters) {
    if (!letters) return std::to_wstring(value);
    std::wstring result;
    while (value > 0) { --value; result.insert(result.begin(), wchar_t(L'A' + value % 26)); value /= 26; }
    return result;
}

bool EraseAt(Document& doc, D2D1_POINT_2F point, float radius, bool partial) {
    bool changed{};
    std::vector<Mark> next;
    for (const auto& mark : doc.marks) {
        if (!Hit(mark.Bounds(), point, radius) || (partial && !IsInk(mark.tool))) {
            next.push_back(mark);
            continue;
        }
        if (!partial) { changed = true; continue; }
        // Subdivide sparse input so a long segment can be cut between mouse samples.
        Mark piece = mark;
        piece.points.clear();
        auto append = [&](D2D1_POINT_2F p) {
            if (std::hypot(p.x - point.x, p.y - point.y) > radius) piece.points.push_back(p);
            else {
                changed = true;
                if (!piece.points.empty()) next.push_back(piece);
                piece.points.clear();
            }
        };
        append(mark.points.front());
        for (size_t i = 1; i < mark.points.size(); ++i) {
            const auto a = mark.points[i - 1], b = mark.points[i];
            const auto count = std::clamp(int(std::ceil(std::hypot(a.x - b.x, a.y - b.y) / (radius / 3))), 1, 2048);
            for (int step = 1; step <= count; ++step) {
                const auto t = float(step) / count;
                append({std::lerp(a.x, b.x, t), std::lerp(a.y, b.y, t)});
            }
        }
        if (!piece.points.empty()) next.push_back(std::move(piece));
    }
    if (changed) doc.marks = std::move(next);
    return changed;
}

RECT PixelBounds(const Mark& mark, const Image& image, float x, float y) {
    const auto box = mark.Bounds();
    return {std::clamp(LONG(std::floor(box.left - x)), 0L, LONG(image.width)),
        std::clamp(LONG(std::floor(box.top - y)), 0L, LONG(image.height)),
        std::clamp(LONG(std::ceil(box.right - x)), 0L, LONG(image.width)),
        std::clamp(LONG(std::ceil(box.bottom - y)), 0L, LONG(image.height))};
}

void Blackout(Image& image, RECT rect) {
    for (LONG y = rect.top; y < rect.bottom; ++y) {
        auto row = image.pixels.data() + (size_t(y) * image.width + rect.left) * 4;
        for (int x = 0; x < Width(rect); ++x) {
            row[x * 4] = row[x * 4 + 1] = row[x * 4 + 2] = 0;
        }
    }
}

void FilterPixels(Image& image, RECT rect, Tool tool) {
    const int width = Width(rect), height = Height(rect);
    if (width <= 0 || height <= 0) return;
    if (width * int64_t(height) < 2) { Blackout(image, rect); return; }
    const auto pixel = [&](int x, int y) {
        return image.pixels.data() + (size_t(y + rect.top) * image.width + x + rect.left) * 4;
    };
    if (tool == Pixelate) {
        constexpr int cell = 12;
        for (int y = 0; y < height; y += cell) for (int x = 0; x < width; x += cell) {
            const auto right = std::min(x + cell, width), bottom = std::min(y + cell, height);
            const auto count = (right - x) * (bottom - y);
            unsigned sum[3]{};
            for (int j = y; j < bottom; ++j) for (int i = x; i < right; ++i)
                for (int c = 0; c < 3; ++c) sum[c] += pixel(i, j)[c];
            for (int j = y; j < bottom; ++j) for (int i = x; i < right; ++i)
                for (int c = 0; c < 3; ++c) pixel(i, j)[c] = count == 1 ? 0 : BYTE(sum[c] / count);
        }
        return;
    }
    constexpr int radius = 12;
    std::vector<BYTE> horizontal(size_t(width) * height * 3);
    auto temp = [&](int x, int y) { return horizontal.data() + (size_t(y) * width + x) * 3; };
    // Use a separable box blur with a running sum so large selections stay linear.
    auto blur = [&](int rows, int length, auto read, auto write) {
        for (int row = 0; row < rows; ++row) {
            int sum[3]{};
            for (int i = -radius; i < radius; ++i) {
                const auto p = read(row, std::clamp(i, 0, length - 1));
                for (int c = 0; c < 3; ++c) sum[c] += p[c];
            }
            for (int i = 0; i < length; ++i) {
                const auto add = read(row, std::min(i + radius, length - 1));
                const auto drop = read(row, std::max(i - radius, 0));
                const auto output = write(row, i);
                for (int c = 0; c < 3; ++c) {
                    sum[c] += add[c];
                    output[c] = BYTE(sum[c] / (radius * 2 + 1));
                    sum[c] -= drop[c];
                }
            }
        }
    };
    blur(height, width, [&](int y, int x) { return pixel(x, y); }, [&](int y, int x) { return temp(x, y); });
    blur(width, height, temp, pixel);
}

void FlattenRedactions(Image& image, const Document& doc, float x, float y) {
    for (const auto& mark : doc.marks)
        if (mark.tool == Opaque) Blackout(image, PixelBounds(mark, image, x, y));
    for (const auto& mark : doc.marks)
        if (mark.tool == Blur || mark.tool == Pixelate) FilterPixels(image, PixelBounds(mark, image, x, y), mark.tool);
    for (const auto& mark : doc.marks)
        if (mark.tool == Opaque) Blackout(image, PixelBounds(mark, image, x, y));
}

struct Editor {
    explicit Editor(Image source) : image(std::move(source)) {}
    Image image;
    Graphics graphics;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> gpu;
    ComPtr<IDXGISwapChain1> swap;
    ComPtr<ID2D1Bitmap1> source;
    ComPtr<IDWriteTextFormat> annotation;
    HWND window{};
    std::vector<Document> history{Document{}};
    size_t revision{};
    Tool tool{Pen};
    std::optional<Mark> draft;
    std::optional<Document> dragDocument;
    size_t picked{SIZE_MAX};
    bool dragging{}, pinned{}, erased{};
    D2D1_POINT_2F offset{10, 10}, previous{};
    float zoom{1};

    Document const& Current() const { return dragDocument ? *dragDocument : history[revision]; }
    void Save(Document next) {
        history.erase(history.begin() + revision + 1, history.end());
        history.push_back(std::move(next));
        ++revision;
    }
    void Device(ID3D11Device* use = nullptr) {
        if (use) { device = use; device->GetImmediateContext(&gpu); }
        else Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &gpu));
        graphics.Open(device.Get());
        graphics.Text();
        Check(graphics.text->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD,
            DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 20, L"", &annotation));
        Check(annotation->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER));
        source = MakeBitmap(image);
    }
    ComPtr<ID2D1Bitmap1> MakeBitmap(const Image& pixels) {
        const auto props = D2D1::BitmapProperties1(D2D1_BITMAP_OPTIONS_NONE,
            D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED), 96, 96);
        ComPtr<ID2D1Bitmap1> result;
        Check(graphics.draw->CreateBitmap({pixels.width, pixels.height}, pixels.pixels.data(),
            pixels.width * 4, &props, &result));
        return result;
    }
    void WindowSurface() {
        ComPtr<IDXGIDevice> dxgi;
        ComPtr<IDXGIAdapter> adapter;
        ComPtr<IDXGIFactory2> factory;
        Check(device.As(&dxgi));
        Check(dxgi->GetAdapter(&adapter));
        Check(adapter->GetParent(IID_PPV_ARGS(&factory)));
        DXGI_SWAP_CHAIN_DESC1 desc{};
        desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
        desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
        Check(factory->CreateSwapChainForHwnd(device.Get(), window, &desc, nullptr, nullptr, &swap));
    }
    D2D1_RECT_F ContentBounds(const Document& doc) const {
        if (doc.crop) return *doc.crop;
        D2D1_RECT_F bounds{0, 0, float(image.width), float(image.height)};
        for (const auto& mark : doc.marks) {
            const auto r = mark.Bounds();
            bounds = {std::min(bounds.left, r.left - 12), std::min(bounds.top, r.top - 12),
                std::max(bounds.right, r.right + 12), std::max(bounds.bottom, r.bottom + 12)};
        }
        return bounds;
    }
    D2D1_RECT_F Bounds(const Document& doc) const {
        const auto content = ContentBounds(doc);
        const auto& bg = doc.background;
        const auto w = content.right - content.left + bg.padding * 2;
        const auto h = content.bottom - content.top + bg.padding * 2;
        const auto middle = Center(content);
        const auto halfW = (bg.aspect > 0 ? std::max(w, h * bg.aspect) : w) / 2;
        const auto halfH = (bg.aspect > 0 ? std::max(h, w / bg.aspect) : h) / 2;
        return {middle.x - halfW, middle.y - halfH, middle.x + halfW, middle.y + halfH};
    }
    void Background(D2D1_RECT_F bounds, D2D1_RECT_F content, const Document::Background& bg) {
        if (bg.gradient) {
            const D2D1_GRADIENT_STOP stops[]{{0, D2D1::ColorF(0.17f, 0.30f, 0.54f)},
                {1, D2D1::ColorF(0.65f, 0.33f, 0.49f)}};
            ComPtr<ID2D1GradientStopCollection> colors;
            Check(graphics.draw->CreateGradientStopCollection(stops, 2, &colors));
            ComPtr<ID2D1LinearGradientBrush> brush;
            Check(graphics.draw->CreateLinearGradientBrush(
                {{bounds.left, bounds.top}, {bounds.right, bounds.bottom}}, colors.Get(), &brush));
            graphics.draw->FillRectangle(bounds, brush.Get());
        } else graphics.Fill(bounds, D2D1::ColorF(1, 1, 1));
        if (bg.shadow) {
            for (float spread = 12; spread > 0; spread -= 2)
                graphics.Fill({content.left - spread, content.top + 6 - spread, content.right + spread,
                    content.bottom + 6 + spread}, D2D1::ColorF(0, 0, 0, 0.07f));
        }
    }
    void Smooth(ID2D1DeviceContext* draw, const Mark& mark, float thickness) {
        ComPtr<ID2D1Factory> factory;
        ComPtr<ID2D1PathGeometry> path;
        ComPtr<ID2D1GeometrySink> sink;
        draw->GetFactory(&factory);
        Check(factory->CreatePathGeometry(&path));
        Check(path->Open(&sink));
        sink->BeginFigure(mark.points.front(), D2D1_FIGURE_BEGIN_HOLLOW);
        for (size_t i = 1; i + 1 < mark.points.size(); ++i)
            sink->AddQuadraticBezier({mark.points[i], Mid(mark.points[i], mark.points[i + 1])});
        sink->AddLine(mark.points.back());
        sink->EndFigure(D2D1_FIGURE_END_OPEN);
        Check(sink->Close());
        draw->DrawGeometry(path.Get(), graphics.brush.Get(), thickness);
    }
    void Effect(D2D1_RECT_F rect, Tool effect) {
        auto draw = graphics.draw.Get();
        rect.left = std::max(0.0f, rect.left);
        rect.top = std::max(0.0f, rect.top);
        rect.right = std::min(float(image.width), rect.right);
        rect.bottom = std::min(float(image.height), rect.bottom);
        if (rect.right <= rect.left || rect.bottom <= rect.top) return;
        if (effect == Pixelate) {
            constexpr float cell = 10;
            for (float y = rect.top; y < rect.bottom; y += cell) {
                for (float x = rect.left; x < rect.right; x += cell) {
                    const D2D1_RECT_F block{x, y, std::min(x + cell, rect.right), std::min(y + cell, rect.bottom)};
                    const auto mid = Center(block);
                    const auto pixel = D2D1::RectF(std::floor(mid.x), std::floor(mid.y),
                        std::floor(mid.x) + 1, std::floor(mid.y) + 1);
                    draw->DrawBitmap(source.Get(), block, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR, &pixel);
                }
            }
        } else {
            ComPtr<ID2D1Effect> blur;
            Check(draw->CreateEffect(CLSID_D2D1GaussianBlur, &blur));
            blur->SetInput(0, source.Get());
            Check(blur->SetValue(D2D1_GAUSSIANBLUR_PROP_STANDARD_DEVIATION, 7.0f));
            Check(blur->SetValue(D2D1_GAUSSIANBLUR_PROP_BORDER_MODE, D2D1_BORDER_MODE_HARD));
            const D2D1_POINT_2F point{rect.left, rect.top};
            draw->PushAxisAlignedClip(rect, D2D1_ANTIALIAS_MODE_ALIASED);
            draw->DrawImage(blur.Get(), &point, &rect);
            draw->PopAxisAlignedClip();
        }
    }
    void Shape(const Mark& mark) {
        const auto a = mark.points.front(), b = mark.points.back();
        const auto box = Box(a, b);
        const auto middle = Center(box);
        auto draw = graphics.draw.Get();
        auto brush = graphics.brush.Get();
        const D2D1::ColorF accent(0.98f, 0.23f, 0.28f);
        brush->SetColor(accent);
        switch (mark.tool) {
        case Pen: case Highlighter:
            if (mark.tool == Highlighter) brush->SetColor(D2D1::ColorF(1, 0.9f, 0.18f, 0.42f));
            if (mark.points.size() > 1) Smooth(draw, mark, mark.tool == Pen ? 3.0f : 15.0f);
            else draw->FillEllipse({a, 2, 2}, brush);
            break;
        case Rectangle: draw->DrawRectangle(box, brush, 3); break;
        case Ellipse: draw->DrawEllipse({middle, (box.right-box.left)/2, (box.bottom-box.top)/2}, brush, 3); break;
        case Line: draw->DrawLine(a, b, brush, 3); break;
        case Arrow: {
            const auto bend = mark.points.size() > 2 ? mark.points[1] : Mid(a, b);
            Smooth(draw, Mark{Arrow, {a, bend, b}, {}, 0}, 3);
            const float angle = std::atan2(b.y - bend.y, b.x - bend.x);
            for (float sign : {-1.0f, 1.0f}) {
                const float wing = angle + sign * 0.55f;
                draw->DrawLine(b, {b.x - 16 * std::cos(wing), b.y - 16 * std::sin(wing)}, brush, 3);
            }
            break;
        }
        case Cloud: {
            const D2D1_POINT_2F corners[]{{box.left,box.top},{box.right,box.top},
                {box.right,box.bottom},{box.left,box.bottom},{box.left,box.top}};
            ComPtr<ID2D1Factory> factory;
            ComPtr<ID2D1PathGeometry> path;
            ComPtr<ID2D1GeometrySink> sink;
            draw->GetFactory(&factory);
            Check(factory->CreatePathGeometry(&path));
            Check(path->Open(&sink));
            sink->BeginFigure(corners[0], D2D1_FIGURE_BEGIN_HOLLOW);
            for (unsigned edge = 0; edge < 4; ++edge) {
                auto p = corners[edge], q = corners[edge + 1];
                const float dx = q.x-p.x, dy = q.y-p.y;
                const float length = std::hypot(dx, dy);
                const int count = std::max(1, int(length / 17));
                for (int i = 0; i < count; ++i) {
                    const float mid = (i + 0.5f) / count, end = (i + 1.0f) / count;
                    sink->AddQuadraticBezier({{p.x + dx * mid + dy / count / 2, p.y + dy * mid - dx / count / 2},
                        {p.x + dx * end, p.y + dy * end}});
                }
            }
            sink->EndFigure(D2D1_FIGURE_END_CLOSED);
            Check(sink->Close());
            draw->DrawGeometry(path.Get(), brush, 2.5f);
            break;
        }
        case Opaque: graphics.Fill(box, D2D1::ColorF(0, 0, 0, 1)); break;
        case Blur: case Pixelate: Effect(box, mark.tool); break;
        case Callout: {
            auto label = mark.Bounds();
            graphics.Fill(label, D2D1::ColorF(0.15f, 0.2f, 0.29f));
            draw->DrawLine({label.left, label.bottom}, {label.left - 12, label.bottom + 12}, brush, 2);
            label.left += 6;
            graphics.Label(mark.text, label, annotation.Get());
            break;
        }
        case Text: graphics.Label(mark.text, mark.Bounds(), annotation.Get()); break;
        case Step: case Letter:
            draw->FillEllipse({a, 14, 14}, brush);
            annotation->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
            graphics.Label(CounterLabel(mark.step, mark.tool == Letter), {a.x-14,a.y-14,a.x+14,a.y+14}, annotation.Get());
            annotation->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
            break;
        case Polygon: case Polyline:
            for (size_t i = 1; i < mark.points.size(); ++i)
                draw->DrawLine(mark.points[i - 1], mark.points[i], brush, 3);
            if (mark.tool == Polygon && mark.points.size() > 2) draw->DrawLine(b, a, brush, 3);
            break;
        case ImageLayer:
            if (mark.bitmap) draw->DrawBitmap(mark.bitmap.Get(), box);
            break;
        case Crop: draw->DrawRectangle(box, brush, 2); break;
        default: break;
        }
    }
    void DrawMark(const Mark& mark, const Document& doc, D2D1_RECT_F content) {
        const auto box = mark.Bounds();
        if (mark.tool == Spotlight) {
            const auto left = std::clamp(box.left, content.left, content.right);
            const auto right = std::clamp(box.right, content.left, content.right);
            const auto top = std::clamp(box.top, content.top, content.bottom);
            const auto bottom = std::clamp(box.bottom, content.top, content.bottom);
            const auto shade = D2D1::ColorF(0, 0, 0, 0.6f);
            graphics.Fill({content.left, content.top, content.right, top}, shade);
            graphics.Fill({content.left, bottom, content.right, content.bottom}, shade);
            graphics.Fill({content.left, top, left, bottom}, shade);
            graphics.Fill({right, top, content.right, bottom}, shade);
        } else if (mark.tool == Magnifier) {
            const auto center = Center(box);
            const auto w = (box.right - box.left) / 4, h = (box.bottom - box.top) / 4;
            const D2D1_RECT_F sample{std::max(content.left, std::max(0.0f, center.x - w)),
                std::max(content.top, std::max(0.0f, center.y - h)),
                std::min(content.right, std::min(float(image.width), center.x + w)),
                std::min(content.bottom, std::min(float(image.height), center.y + h))};
            const auto obscured = std::any_of(doc.marks.begin(), doc.marks.end(), [&](const Mark& other) {
                if (!IsRedaction(other)) return false;
                const auto r = other.Bounds();
                return r.left < sample.right && r.right > sample.left &&
                    r.top < sample.bottom && r.bottom > sample.top;
            });
            if (!obscured && sample.left < sample.right && sample.top < sample.bottom)
                graphics.draw->DrawBitmap(source.Get(), box, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR, &sample);
            graphics.brush->SetColor(D2D1::ColorF(0.14f, 0.30f, 0.56f));
            graphics.draw->DrawRectangle(box, graphics.brush.Get(), 2);
        } else Shape(mark);
    }
    void Scene(const Document& doc, bool interactive, bool redactions = true) {
        const auto bounds = Bounds(doc);
        const auto content = ContentBounds(doc);
        Background(bounds, content, doc.background);
        graphics.draw->PushAxisAlignedClip(content, D2D1_ANTIALIAS_MODE_ALIASED);
        graphics.Fill(content, D2D1::ColorF(1, 1, 1));
        graphics.draw->DrawBitmap(source.Get());
        for (const auto& mark : doc.marks)
            if (redactions || !IsRedaction(mark)) DrawMark(mark, doc, content);
        if (redactions)
            for (const auto& mark : doc.marks) if (mark.tool == Opaque) Shape(mark);
        graphics.draw->PopAxisAlignedClip();
        if (interactive && draft) DrawMark(*draft, doc, content);
        if (interactive && picked < doc.marks.size()) {
            graphics.brush->SetColor(D2D1::ColorF(0.2f, 0.75f, 1));
            graphics.draw->DrawRectangle(doc.marks[picked].Bounds(), graphics.brush.Get(), 1);
        }
    }
    void Paint() {
        if (!swap) return;
        ComPtr<IDXGISurface> surface;
        Check(swap->GetBuffer(0, IID_PPV_ARGS(&surface)));
        auto draw = graphics.draw.Get();
        auto target = graphics.Bitmap(surface.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
        draw->SetTarget(target.Get());
        draw->BeginDraw();
        draw->Clear(D2D1::ColorF(0.09f, 0.11f, 0.15f));
        draw->SetTransform(D2D1::Matrix3x2F::Scale(zoom, zoom) * D2D1::Matrix3x2F::Translation(offset.x, offset.y));
        Scene(Current(), !pinned);
        draw->SetTransform(D2D1::Matrix3x2F::Identity());
        Check(draw->EndDraw());
        draw->SetTarget(nullptr);
        Check(swap->Present(0, 0));
    }
    Image Flatten() {
        const auto bounds = Bounds(Current());
        const float x = std::floor(bounds.left), y = std::floor(bounds.top);
        const float w = std::ceil(bounds.right) - x, h = std::ceil(bounds.bottom) - y;
        if (w < 1 || h < 1 || w > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
            h > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || w*h > 67108864.0f) Check(E_INVALIDARG);
        auto surface = Texture(device.Get(), UINT(w), UINT(h), DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET);
        auto target = graphics.Bitmap(surface.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
        auto draw = graphics.draw.Get();
        draw->SetTarget(target.Get());
        draw->BeginDraw();
        draw->Clear(D2D1::ColorF(1, 1, 1));
        draw->SetTransform(D2D1::Matrix3x2F::Translation(-x, -y));
        Scene(Current(), false, false);
        Check(draw->EndDraw());
        draw->SetTransform(D2D1::Matrix3x2F::Identity());
        draw->SetTarget(nullptr);
        Image out{UINT(w), UINT(h), std::vector<std::uint8_t>(size_t(w)*size_t(h)*4)};
        auto staging = Texture(device.Get(), out.width, out.height, DXGI_FORMAT_B8G8R8A8_UNORM,
            0, D3D11_USAGE_STAGING, D3D11_CPU_ACCESS_READ);
        gpu->CopyResource(staging.Get(), surface.Get());
        D3D11_MAPPED_SUBRESOURCE data{};
        Check(gpu->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &data));
        for (UINT row = 0; row < out.height; ++row) {
            auto targetRow = out.pixels.data() + size_t(row) * out.width * 4;
            memcpy(targetRow, static_cast<const std::uint8_t*>(data.pData) + size_t(row)*data.RowPitch, out.width*4);
            for (UINT col = 0; col < out.width; ++col) targetRow[col * 4 + 3] = 255;
        }
        gpu->Unmap(staging.Get(), 0);
        FlattenRedactions(out, Current(), x, y);
        return out;
    }
};

Editor* OpenEditor(Image image, bool pin);

void ComposeBackground(HWND hwnd, Editor& e) {
    const auto bg = e.Current().background;
    const auto menu = CreatePopupMenu();
    if (!menu) Check(HRESULT_FROM_WIN32(GetLastError()));
    const wchar_t* padding[]{L"No padding", L"24 px padding", L"48 px padding", L"96 px padding"};
    const wchar_t* aspects[]{L"Original aspect", L"Square", L"4:3", L"16:9", L"9:16"};
    for (UINT i = 0; i < std::size(padding); ++i)
        AppendMenuW(menu, MF_STRING | (bg.padding == PaddingValues[i] ? MF_CHECKED : MF_UNCHECKED), PaddingBase + i, padding[i]);
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    for (UINT i = 0; i < std::size(aspects); ++i)
        AppendMenuW(menu, MF_STRING | (bg.aspect == AspectValues[i] ? MF_CHECKED : MF_UNCHECKED), AspectBase + i, aspects[i]);
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING | (bg.shadow ? MF_CHECKED : MF_UNCHECKED), ShadowId, L"Drop shadow");
    AppendMenuW(menu, MF_STRING | (bg.gradient ? MF_CHECKED : MF_UNCHECKED), GradientId, L"Gradient");
    AppendMenuW(menu, MF_STRING, RemoveBackgroundId, L"Reset background");
    POINT point{12, 0};
    ClientToScreen(hwnd, &point);
    const auto id = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY, point.x, point.y, 0, hwnd, nullptr);
    DestroyMenu(menu);
    if (!id) return;
    auto doc = e.Current();
    if (id >= PaddingBase && id < PaddingBase + std::size(padding)) doc.background.padding = PaddingValues[id - PaddingBase];
    else if (id >= AspectBase && id < AspectBase + std::size(aspects)) doc.background.aspect = AspectValues[id - AspectBase];
    else if (id == ShadowId) doc.background.shadow = !bg.shadow;
    else if (id == GradientId) doc.background.gradient = !bg.gradient;
    else doc.background = {};
    e.Save(std::move(doc));
}

LRESULT CALLBACK EditorProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto e = reinterpret_cast<Editor*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!e) return DefWindowProcW(hwnd, msg, wp, lp);
    auto redraw = [&] { InvalidateRect(hwnd, nullptr, FALSE); };
    auto clientPoint = [&] { return D2D1_POINT_2F{float(GET_X_LPARAM(lp)), float(GET_Y_LPARAM(lp))}; };
    auto point = [&] { auto p = clientPoint(); return D2D1_POINT_2F{(p.x-e->offset.x)/e->zoom,(p.y-e->offset.y)/e->zoom}; };
    auto finish = [&] {
        if (!e->draft) return;
        auto doc = e->Current();
        auto mark = std::move(*e->draft);
        e->draft.reset();
        const auto box = mark.Bounds();
        if (mark.tool == Crop) {
            if (box.right - box.left >= 1 && box.bottom - box.top >= 1) doc.crop = box;
            else return;
        } else {
            if ((mark.tool == Text || mark.tool == Callout) && mark.text.empty()) return;
            if (IsPath(mark.tool) && mark.points.size() < (mark.tool == Polygon ? 3u : 2u)) return;
            doc.marks.push_back(std::move(mark));
        }
        e->Save(std::move(doc));
    };
    try {
        switch (msg) {
        case WM_COMMAND: {
            const auto id = LOWORD(wp);
            if (id >= ToolBase && id < ToolBase + std::size(ToolNames)) {
                finish();
                e->tool = static_cast<Tool>(id - ToolBase);
                e->picked = SIZE_MAX;
                if (e->tool == ImageLayer) {
                    const auto path = PickLocalFile(hwnd, L"Images\0*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.tif;*.tiff;*.webp\0All files\0*.*\0\0");
                    e->tool = SelectTool;
                    if (!path.empty()) {
                        const auto image = DecodeLocalImage(path.c_str());
                        auto doc = e->Current();
                        const auto content = e->ContentBounds(doc);
                        const auto scale = std::min({1.0f, (content.right - content.left) / (2 * image.width),
                            (content.bottom - content.top) / (2 * image.height)});
                        const auto a = Center(content);
                        doc.marks.push_back({ImageLayer, {a, {a.x + image.width * scale, a.y + image.height * scale}},
                            {}, 0, e->MakeBitmap(image)});
                        e->picked = doc.marks.size() - 1;
                        e->Save(std::move(doc));
                    }
                }
                auto menu = GetSubMenu(GetMenu(hwnd), 0);
                CheckMenuRadioItem(menu, ToolBase, ToolBase + static_cast<UINT>(std::size(ToolNames)) - 1,
                    ToolBase + e->tool, MF_BYCOMMAND);
            } else if (id == CopyId) { finish(); CopyImage(hwnd, e->Flatten()); }
            else if (id == UndoId && e->revision) { e->draft.reset(); --e->revision; e->picked = SIZE_MAX; }
            else if (id == RedoId && e->revision + 1 < e->history.size()) { ++e->revision; e->picked = SIZE_MAX; }
            else if (id == PinId) { finish(); OpenEditor(e->Flatten(), true); }
            else if (id == PreviewId) { finish(); QuickAccess(e->Flatten()); }
            else if (id == SaveId) { finish(); SaveFlatImage(hwnd, e->Flatten()); }
            else if (id == BackgroundId) { finish(); ComposeBackground(hwnd, *e); }
            else if (id == HistoryId) ShowHistory(hwnd);
            else if (id == ShortcutsId) {
                MessageBoxW(hwnd, L"Ctrl+C   Copy image\nCtrl+Z   Undo\nCtrl+Y or Ctrl+Shift+Z   Redo\n"
                    L"Ctrl+/   Show shortcuts\nDelete   Remove selection\nEsc   Cancel edit\n"
                    L"Enter or right-click   Finish polygon or polyline\nMouse wheel   Zoom",
                    L"Editor shortcuts", MB_OK);
            }
#ifdef WINSHOT_USE_RUST_CORE
            else if (id == WebpId) { finish(); SaveFlatImage(hwnd, e->Flatten(), true); }
            else if (id == QrId) { finish(); CopyQr(hwnd, e->Flatten()); }
#endif
            redraw();
            return 0;
        }
        case WM_LBUTTONDOWN: {
            if (e->pinned) { ReleaseCapture(); SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0); return 0; }
            const auto screen = clientPoint();
            auto p = point();
            if (IsPath(e->tool)) {
                if (!e->draft) e->draft = Mark{e->tool, {p}, {}, 0, {}};
                else e->draft->points.push_back(p);
                redraw();
                return 0;
            }
            finish();
            e->dragging = true;
            e->previous = screen;
            SetCapture(hwnd);
            if (e->tool == SelectTool) {
                e->picked = SIZE_MAX;
                e->dragDocument = e->Current();
                auto& marks = e->dragDocument->marks;
                for (size_t i = marks.size(); i > 0; --i) {
                    auto r = marks[i - 1].Bounds();
                    if (Hit(r, p, 5)) {
                        e->picked = i - 1;
                        break;
                    }
                }
            } else if (e->tool == Eraser || e->tool == PartialEraser) {
                e->dragDocument = e->Current();
                e->previous = p;
                e->erased = EraseAt(*e->dragDocument, p, 12 / e->zoom, e->tool == PartialEraser);
            } else if (e->tool != Pan) {
                int nextStep = 1;
                if (e->tool == Step || e->tool == Letter)
                    for (const auto& mark : e->Current().marks)
                        if (mark.tool == e->tool) nextStep = std::max(nextStep, mark.step + 1);
                e->draft = Mark{e->tool, {p, p}, {}, nextStep, {}};
            }
            redraw();
            return 0;
        }
        case WM_MOUSEMOVE:
            if (!e->dragging) break;
            if (e->tool == Pan || e->tool == SelectTool) {
                const auto p = clientPoint();
                const auto dx = p.x - e->previous.x, dy = p.y - e->previous.y;
                e->previous = p;
                if (e->tool == Pan) { e->offset.x += dx; e->offset.y += dy; }
                else if (e->dragDocument && e->picked < e->dragDocument->marks.size()) {
                    for (auto& vertex : e->dragDocument->marks[e->picked].points) {
                        vertex.x += dx / e->zoom;
                        vertex.y += dy / e->zoom;
                    }
                }
            } else if (e->tool == Eraser || e->tool == PartialEraser) {
                const auto p = point();
                const float radius = 12 / e->zoom;
                const auto count = std::clamp(int(std::ceil(std::hypot(e->previous.x - p.x, e->previous.y - p.y) / radius)), 1, 512);
                for (int i = 1; i <= count; ++i) {
                    const auto t = float(i) / count;
                    e->erased |= EraseAt(*e->dragDocument,
                        {std::lerp(e->previous.x, p.x, t), std::lerp(e->previous.y, p.y, t)},
                        radius, e->tool == PartialEraser);
                }
                e->previous = p;
            } else if (e->draft) {
                const auto p = point();
                auto& points = e->draft->points;
                if (e->tool == Pen || e->tool == Highlighter) points.push_back(p);
                else if (e->tool == Arrow && points.size() == 2 &&
                    std::hypot(p.x - points.front().x, p.y - points.front().y) > 12) points.push_back(p);
                else points.back() = p;
            }
            redraw();
            return 0;
        case WM_LBUTTONUP:
            if (!e->dragging) break;
            e->dragging = false;
            if (GetCapture() == hwnd) ReleaseCapture();
            if (e->dragDocument) {
                auto doc = std::move(*e->dragDocument);
                e->dragDocument.reset();
                if ((e->tool == SelectTool && e->picked != SIZE_MAX) || e->erased) e->Save(std::move(doc));
                e->erased = false;
            }
            if (e->tool != Text && e->tool != Callout) finish();
            redraw();
            return 0;
        case WM_RBUTTONUP:
            if (IsPath(e->tool)) { finish(); redraw(); return 0; }
            break;
        case WM_CAPTURECHANGED:
            if (e->dragging) {
                e->dragging = e->erased = false;
                e->draft.reset();
                e->dragDocument.reset();
                redraw();
            }
            return 0;
        case WM_CHAR:
            if (e->draft && (e->tool == Text || e->tool == Callout)) {
                if (wp == VK_RETURN) finish();
                else if (wp == VK_BACK && !e->draft->text.empty()) e->draft->text.pop_back();
                else if (wp >= L' ' && e->draft->text.size() < 200) e->draft->text += wchar_t(wp);
                redraw();
                return 0;
            }
            break;
        case WM_KEYDOWN:
            if (wp == VK_ESCAPE) { e->draft.reset(); e->dragDocument.reset(); e->dragging = e->erased = false; ReleaseCapture(); }
            else if (wp == VK_RETURN && IsPath(e->tool)) finish();
            else if (GetKeyState(VK_CONTROL) < 0) {
                if (wp == 'Z') SendMessageW(hwnd, WM_COMMAND, GetKeyState(VK_SHIFT) < 0 ? RedoId : UndoId, 0);
                if (wp == 'Y') SendMessageW(hwnd, WM_COMMAND, RedoId, 0);
                if (wp == 'C') SendMessageW(hwnd, WM_COMMAND, CopyId, 0);
                if (wp == VK_OEM_2) SendMessageW(hwnd, WM_COMMAND, ShortcutsId, 0);
            } else if (wp == VK_DELETE && e->picked < e->Current().marks.size()) {
                auto doc = e->Current();
                doc.marks.erase(doc.marks.begin() + e->picked);
                e->picked = SIZE_MAX;
                e->Save(std::move(doc));
            }
            redraw();
            return 0;
        case WM_MOUSEWHEEL: {
            POINT screen{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
            ScreenToClient(hwnd, &screen);
            const float previous = e->zoom;
            e->zoom = std::clamp(e->zoom * (GET_WHEEL_DELTA_WPARAM(wp) > 0 ? 1.15f : 1.0f/1.15f), 0.1f, 10.0f);
            e->offset.x = float(screen.x) - (float(screen.x)-e->offset.x)*e->zoom/previous;
            e->offset.y = float(screen.y) - (float(screen.y)-e->offset.y)*e->zoom/previous;
            redraw();
            return 0;
        }
        case WM_SIZE:
            if (e->swap && wp != SIZE_MINIMIZED) Check(e->swap->ResizeBuffers(0, 0, 0, DXGI_FORMAT_UNKNOWN, 0));
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            BeginPaint(hwnd, &paint);
            EndPaint(hwnd, &paint);
            e->Paint();
            return 0;
        }
        case WM_ERASEBKGND: return 1;
        case WM_NCDESTROY:
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            delete e;
            break;
        }
    } catch (...) {
        MessageBoxW(hwnd, L"WinShot X could not finish the editor action.", L"WinShot X", MB_OK | MB_ICONERROR);
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

Editor* OpenEditor(Image image, bool pin) {
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{0, EditorProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW), nullptr, nullptr, EditorClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    auto e = std::make_unique<Editor>(std::move(image));
    e->pinned = pin;
    e->Device();
    HMENU menu{};
    if (!pin) {
        menu = CreateMenu();
        auto tools = CreatePopupMenu(), edit = CreatePopupMenu();
        for (UINT i = 0; i < std::size(ToolNames); ++i) AppendMenuW(tools, MF_STRING, ToolBase + i, ToolNames[i]);
        CheckMenuRadioItem(tools, ToolBase, ToolBase + static_cast<UINT>(std::size(ToolNames)) - 1, ToolBase + Pen, MF_BYCOMMAND);
        AppendMenuW(edit, MF_STRING, CopyId, L"Copy image\tCtrl+C");
        AppendMenuW(edit, MF_STRING, UndoId, L"Undo\tCtrl+Z");
        AppendMenuW(edit, MF_STRING, RedoId, L"Redo\tCtrl+Y");
        AppendMenuW(edit, MF_STRING, PinId, L"Pin image");
        AppendMenuW(edit, MF_STRING, PreviewId, L"Quick Access");
        AppendMenuW(edit, MF_STRING, SaveId, L"Save flattened PNG...");
        AppendMenuW(edit, MF_STRING, BackgroundId, L"Background...");
        AppendMenuW(edit, MF_STRING, HistoryId, L"History...");
        AppendMenuW(edit, MF_STRING, ShortcutsId, L"Shortcuts\tCtrl+/");
#ifdef WINSHOT_USE_RUST_CORE
        AppendMenuW(edit, MF_STRING, WebpId, L"Save flattened WebP...");
        AppendMenuW(edit, MF_STRING, QrId, L"Copy QR text");
#endif
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(tools), L"Tools");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(edit), L"Image");
    }
    const int w = std::clamp(int(e->image.width) + 30, 300, pin ? 620 : 1150);
    const int h = std::clamp(int(e->image.height) + 65, 240, pin ? 520 : 850);
    auto window = CreateWindowExW(pin ? WS_EX_TOPMOST | WS_EX_TOOLWINDOW : 0, EditorClass,
        pin ? L"Pinned capture" : L"WinShot X Editor", WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT, w, h, nullptr, menu, instance, nullptr);
    if (!window) {
        if (menu) DestroyMenu(menu);
        Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    e->window = window;
    try { e->WindowSurface(); }
    catch (...) { DestroyWindow(window); throw; }
    RECT client{};
    GetClientRect(window, &client);
    e->zoom = std::min({1.0f, float(client.right - 20)/e->image.width, float(client.bottom - 20)/e->image.height});
    auto result = e.release();
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(result));
    ShowWindow(window, SW_SHOW);
    return result;
}
}
void Edit(Image image) { OpenEditor(std::move(image), false); }
void Pin(Image image) { OpenEditor(std::move(image), true); }
int RunFileEditor(const wchar_t* path) {
    try {
        if (EditMediaFile(path, true)) return 0;
        const auto window = OpenEditor(DecodeLocalImage(path), false)->window;
        RememberLocalFile(path);
        MSG message{};
        while (IsWindow(window)) {
            const auto result = GetMessageW(&message, nullptr, 0, 0);
            if (result <= 0) return result < 0 ? 1 : 0;
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        return 0;
    } catch (...) {
        MessageBoxW(nullptr, L"WinShot X could not open the file.", L"WinShot X", MB_ICONERROR);
        return 1;
    }
}

void TestOcr(ID3D11Device* device) {
    if (!CheckOcr()) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
    Image input{340, 115, std::vector<std::uint8_t>(340 * 115 * 4)};
    for (size_t i = 3; i < input.pixels.size(); i += 4) input.pixels[i] = 255;
    Editor editor(std::move(input));
    editor.Device(device);
    Document fixture;
    fixture.marks = {{Text, {{20,20},{315,66}}, L"WINSHOT NATIVE TEST", 0}};
    editor.Save(std::move(fixture));
    const auto horizontal = editor.Flatten();
    Image vertical{horizontal.height, horizontal.width, std::vector<std::uint8_t>(horizontal.pixels.size())};
    for (UINT y = 0; y < horizontal.height; ++y) for (UINT x = 0; x < horizontal.width; ++x) {
        auto original = horizontal.pixels.data() + (y * horizontal.width + x) * 4;
        auto rotated = vertical.pixels.data() + (x * vertical.width + vertical.width - 1 - y) * 4;
        memcpy(rotated, original, 4);
    }
    for (const auto* image : {&horizontal, static_cast<const Image*>(&vertical)})
        if (Recognize(*image).find(L"NATIVE TEST") == std::wstring::npos) Check(E_FAIL);
}

void TestRedactions(ID3D11Device* device) {
    Image input{36, 14, std::vector<BYTE>(36 * 14 * 4, 255)};
    for (UINT y = 0; y < input.height; ++y) for (UINT x = 0; x < input.width; ++x) {
        auto pixel = input.pixels.data() + (y * input.width + x) * 4;
        pixel[0] = 0;
        pixel[1] = BYTE(x % 2 ? 255 : 0);
        pixel[2] = BYTE(x < 6 ? 255 : 0);
    }
    Editor editor(std::move(input));
    editor.Device(device);
    Document doc;
    doc.crop = D2D1::RectF(1, 1, 35, 13);
    doc.marks = {{Opaque, {{1,1},{6,13}}, {}, 0}, {Blur, {{1,1},{19,13}}, {}, 0},
        {Pixelate, {{19,1},{33,13}}, {}, 0}};
    editor.Save(std::move(doc));
    const auto image = editor.Flatten();
    if (image.width != 34 || image.height != 12) Check(E_FAIL);
    for (UINT y = 0; y < image.height; ++y) for (UINT x = 0; x < image.width; ++x) {
        const auto p = image.pixels.data() + (y * image.width + x) * 4;
        if (p[0] || p[2] || p[3] != 255 || (x < 5 && p[1]) ||
            (x >= 5 && x < 32 && (p[1] == 0 || p[1] == 255))) Check(E_FAIL);
    }
    const auto png = EncodePng(image);
    // Check the serialized output for original-image metadata and trailing payloads.
    bool ended{};
    size_t i = 8;
    for (; i + 12 <= png.size() && !ended;) {
        const auto p = png.data() + i;
        const size_t length = (size_t(p[0]) << 24) | (size_t(p[1]) << 16) | (size_t(p[2]) << 8) | p[3];
        if (length > png.size() - i - 12) Check(E_FAIL);
        const std::string_view type(reinterpret_cast<const char*>(p + 4), 4);
        if (type != "IHDR" && type != "IDAT" && type != "IEND" && type != "sRGB" &&
            type != "gAMA" && type != "cHRM" && type != "pHYs") Check(E_FAIL);
        i += length + 12;
        ended = type == "IEND" && length == 0;
    }
    if (!ended || i != png.size()) Check(E_FAIL);
}

void TestEditorTools(ID3D11Device* device) {
    Image input{96, 72, std::vector<BYTE>(96 * 72 * 4, 255)};
    Editor editor(std::move(input));
    editor.Device(device);
    Document doc;
    doc.crop = D2D1::RectF(0, 0, 96, 72);
    doc.marks = {{Pen, {{5, 25}, {82, 25}}, {}, 0, {}},
        {Polygon, {{25, 35}, {50, 35}, {50, 55}}, {}, 0, {}},
        {Polyline, {{12, 50}, {22, 50}, {22, 65}}, {}, 0, {}},
        {Letter, {{68, 48}}, {}, 27, {}}};
    editor.Save(doc);
    if (!EraseAt(doc, {40, 25}, 9, true) || doc.marks.size() != 5 ||
        doc.marks[0].points.back().x >= 40 || doc.marks[1].points.front().x <= 40 ||
        CounterLabel(27, true) != L"AA" || CounterLabel(4, false) != L"4") Check(E_FAIL);
    if (!EraseAt(doc, {68, 48}, 5, false) || doc.marks.size() != 4) Check(E_FAIL);
    editor.Save(std::move(doc));
    const auto pixels = editor.Flatten();
    const auto red = [&](UINT x, UINT y) {
        const auto p = pixels.pixels.data() + (y * pixels.width + x) * 4;
        return p[2] > p[1] + 60;
    };
    if (!red(12, 25) || red(40, 25) || !red(67, 25) || !red(34, 42) || !red(21, 58)) Check(E_FAIL);
    --editor.revision;
    if (editor.Current().marks[0].points.size() != 2) Check(E_FAIL);
    ++editor.revision;
    if (editor.Current().marks[0].points.size() <= 2) Check(E_FAIL);
}

void TestEditorComposition(ID3D11Device* device) {
    Image input{80, 60, std::vector<BYTE>(80 * 60 * 4, 255)};
    Editor editor(std::move(input));
    editor.Device(device);
    Image layer{1, 1, {250, 0, 20, 255}};
    Document doc;
    doc.marks = {{ImageLayer, {{10, 10}, {20, 20}}, {}, 0, editor.MakeBitmap(layer)},
        {Spotlight, {{5, 5}, {30, 25}}, {}, 0, {}}};
    doc.crop = D2D1::RectF(0, 0, 80, 60);
    doc.background = {10, 1, true, true};
    editor.Save(std::move(doc));
    const auto image = editor.Flatten();
    const auto pixel = [&](UINT x, UINT y) { return image.pixels.data() + (y * image.width + x) * 4; };
    if (image.width != 100 || image.height != 100 || pixel(25, 35)[0] < 230 ||
        pixel(65, 55)[0] > 120 || pixel(1, 1)[0] == 255) Check(E_FAIL);
}

void TestEditorPrivacy(ID3D11Device* device) {
    Image input{80, 60, std::vector<BYTE>(80 * 60 * 4, 255)};
    for (UINT y = 26; y < 35; ++y) for (UINT x = 36; x < 45; ++x) {
        auto p = input.pixels.data() + (y * input.width + x) * 4;
        p[0] = p[1] = 0;
    }
    Editor editor(std::move(input));
    editor.Device(device);
    Document doc;
    doc.marks = {{Opaque, {{36, 26}, {45, 35}}, {}, 0, {}},
        {Magnifier, {{20, 10}, {60, 50}}, {}, 0, {}}};
    editor.Save(std::move(doc));
    const auto image = editor.Flatten();
    for (size_t i = 0; i < image.pixels.size(); i += 4)
        if (image.pixels[i + 2] > 220 && image.pixels[i + 1] < 15) Check(E_FAIL);
}

double TestEditor(ID3D11Device* device) {
    Image input{1920, 1080, std::vector<std::uint8_t>(1920 * 1080 * 4, 255)};
    Editor editor(std::move(input));
    editor.Device(device);
    Document doc;
    doc.marks = {{Highlighter, {{45,45},{160,150},{240,100}}, {}, 0},
        {Cloud, {{400,300},{630,560}}, {}, 0}, {Text, {{120,180},{310,210}}, L"WinShot X", 0},
        {Blur, {{60,450},{200,500}}, {}, 0}, {Pixelate, {{235,480},{325,550}}, {}, 0},
        {Opaque, {{20,20},{120,120}}, {}, 0}};
    editor.Save(std::move(doc));
    auto surface = Texture(device, 1920, 1080, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET);
    auto target = editor.graphics.Bitmap(surface.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
    auto stage = Texture(device, 1, 1, DXGI_FORMAT_B8G8R8A8_UNORM, 0, D3D11_USAGE_STAGING, D3D11_CPU_ACCESS_READ);
    const D3D11_BOX sample{50,50,0,51,51,1};
    auto draw = editor.graphics.draw.Get();
    constexpr int measuredFrames = 20;
    Clock start{};
    for (int frame = -1; frame < measuredFrames; ++frame) {
        if (frame == 0) start = Now();
        draw->SetTarget(target.Get());
        draw->BeginDraw();
        draw->Clear(D2D1::ColorF(1,1,1));
        editor.Scene(editor.Current(), false);
        Check(draw->EndDraw());
        draw->SetTarget(nullptr);
        editor.gpu->CopySubresourceRegion(stage.Get(), 0, 0, 0, 0, surface.Get(), 0, &sample);
        D3D11_MAPPED_SUBRESOURCE data{};
        Check(editor.gpu->Map(stage.Get(), 0, D3D11_MAP_READ, 0, &data));
        const auto pixel = *static_cast<const std::uint32_t*>(data.pData);
        editor.gpu->Unmap(stage.Get(), 0);
        if ((pixel & 0x00ffffffu) != 0) Check(E_FAIL);
    }
    return Milliseconds(start) / measuredFrames;
}
}
