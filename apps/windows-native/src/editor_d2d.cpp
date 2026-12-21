#include <unknwn.h>
#include <initguid.h>
#include "chrome.hpp"
#include "background_fill.hpp"
#include "rust_core.hpp"
#include "settings.hpp"
#include "media_files.hpp"
#include "resource.h"
#include <d2d1effects.h>
#include <dwmapi.h>
#include <commdlg.h>
#include <windowsx.h>
#include <algorithm>
#include <atomic>
#include <thread>
#include <roapi.h>
#include <cmath>
#include <cstring>
#include <optional>
#include <span>
#include <utility>
#ifdef WINSHOT_USE_RUST_CORE
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Json.h>
#endif

namespace ws {
namespace {
enum Tool { SelectTool, Pan, Pen, Highlighter, Rectangle, Ellipse, Line, Arrow, Cloud, Text,
    Callout, Step, Blur, Pixelate, Opaque, Crop, Polygon, Polyline, Eraser, PartialEraser,
    Letter, Spotlight, Magnifier, ImageLayer, EraseRegion, BlurText, EraseText, BlurSecure };
constexpr const wchar_t* ToolNames[]{L"Select", L"Pan", L"Pen", L"Highlighter", L"Rectangle", L"Ellipse",
    L"Line", L"Bendable Arrow", L"Revision Cloud", L"Text", L"Callout", L"Numbered Steps",
    L"Soft Blur (visual effect)", L"Pixelate", L"Blackout", L"Crop", L"Polygon", L"Polyline",
    L"Eraser", L"Partial Eraser", L"Letter Counter", L"Spotlight", L"Magnifier", L"Image Layer...", L"Erase", L"Blur Text", L"Erase Text", L"Mosaic and Blur"};
constexpr float ToolbarHeight = 53, CanvasTop = ToolbarHeight + 6, RailWidth = 48, FooterHeight = 42;
using ui::Icon;
struct Chip { UINT id; Icon icon; D2D1_RECT_F box; bool selected{}, enabled{true}; };
enum EditorGroup { SelectGroup, DrawGroup, ShapesGroup, TextGroup, EffectsGroup, ImageGroup };
constexpr UINT GroupBase = 260, ZoomInId = 270, ZoomOutId = 271, ZoomPercentId = 272, FitId = 273,
    FitWidthId = 274, FitHeightId = 275, ActualSizeId = 276, SnapId = 277, DoneId = 278,
    DragId = 279, RotateId = 280, FitMenuId = 281, MoreId = 282, ZoomCommitId = 283, ZoomCancelId = 284, TextSelectId = 285, LassoId = 286;
constexpr UINT FlipHId=287, FlipVId=288, MarkLockId=289, MarkDuplicateId=290, MarkDeleteId=291,
    MarkBackwardId=292, MarkForwardId=293, MarkBackId=294, MarkFrontId=295, ResizePageId=296, GroupMarksId=297, UngroupMarksId=298, CropPresetBase=300, StrokePatternBase=340, FillBase=344,
    PasteId=350, MarqueeId=351, AddVertexId=352, RemoveVertexId=353, EyedropperId=354,
    CloudIntensityId=356, AddCaptureId=357, CompareGifId=358, MarkAlphaBase=360;
constexpr Tool SelectTools[]{SelectTool};
constexpr Tool DrawTools[]{Pen, Highlighter, Eraser, PartialEraser};
constexpr Tool ShapeTools[]{Rectangle, Ellipse, Polygon, Cloud, Polyline, Line, Arrow, Step, Letter};
constexpr Tool TextTools[]{Text, Callout};
constexpr Tool EffectTools[]{Blur, BlurSecure, BlurText, Pixelate, Opaque, EraseRegion, EraseText, Spotlight, Magnifier};
constexpr Tool ImageTools[]{ImageLayer};
constexpr std::span<const Tool> GroupTools[]{SelectTools, DrawTools, ShapeTools, TextTools, EffectTools, ImageTools};
constexpr Icon ToolIcons[]{Icon::SelectBox, Icon::Pan, Icon::Pen, Icon::Highlighter, Icon::Rect, Icon::Ellipse,
    Icon::Line, Icon::Arrow, Icon::ShapeCloud, Icon::TextBox, Icon::Callout, Icon::Counter, Icon::Pixelate,
    Icon::Pixelate, Icon::Pixelate, Icon::Crop, Icon::Polygon, Icon::Polyline, Icon::Eraser, Icon::Eraser,
    Icon::Counter, Icon::Spotlight, Icon::Magnifier, Icon::AddImage, Icon::Eraser, Icon::TextSelect, Icon::Eraser, Icon::Pixelate};
int GroupFor(Tool tool) {
    for (int i = 0; i < int(std::size(GroupTools)); ++i)
        if (std::find(GroupTools[i].begin(), GroupTools[i].end(), tool) != GroupTools[i].end()) return i;
    return -1;
}
constexpr auto& Palette=AnnotationColors;
constexpr UINT ToolBase = 100;
constexpr UINT CopyId = 201, UndoId = 202, RedoId = 203, PinId = 204, PreviewId = 205, SaveId = 206;
constexpr UINT ShortcutsId = 209, BackgroundId = 210, RemoveBackgroundId = 211;
constexpr UINT HistoryId = 212;
constexpr UINT OpacityId = 213, LockId = 214, ThroughId = 215;
constexpr UINT PaddingBase = 220, AspectBase = 230, ShadowId = 240, GradientId = 241;
constexpr float PaddingValues[]{0, 24, 48, 96};
constexpr float AspectValues[]{0, 1, 4.0f / 3, 16.0f / 9, 9.0f / 16};
#ifdef WINSHOT_USE_RUST_CORE
constexpr UINT WebpId = 207, QrId = 208, ProjectId = 217;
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
constexpr std::array ConcealDegrees{4, 8, 12, 16, 25, 32, 48, 64};
constexpr UINT ConcealTimer = 4;
constexpr UINT ConcealModeBase = 430, ConcealTextToggle = 460;
struct WordRead {
    const Image* source{};
    RECT region{};
    std::atomic<int> status{}; // 0 pending, 1 complete, -1 unavailable
    std::vector<RECT> boxes;
};

struct Mark {
    Tool tool{};
    std::vector<D2D1_POINT_2F> points;
    std::wstring text;
    int step{};
    ComPtr<ID2D1Bitmap1> bitmap;
    uint32_t color{Palette[0]};
    float stroke{};
    int font{20}, radius{12}, head{1};
    std::shared_ptr<Image> layer;
    bool locked{};
    unsigned group{};
    bool textOnly{};
    int strength{45}, seed{};
    std::shared_ptr<WordRead> words;
    bool smooth{true}, filled{};
    unsigned pattern{};
    float opacity{1};
    std::optional<D2D1_POINT_2F> sample;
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
            bounds.right = std::max(bounds.right, bounds.left + std::max(92.0f, float(text.size()) * font * 0.55f));
            bounds.bottom = std::max(bounds.bottom, bounds.top + font + 12);
        }
        return bounds;
    }
};
struct Document {
    std::vector<Mark> marks;
    std::optional<D2D1_RECT_F> crop;
    struct Background { float padding{}, aspect{}; bool shadow{}, gradient{}; };
    Background background;
    unsigned rotation{}, flip{};
    float scaleX{1}, scaleY{1};
    std::shared_ptr<Image> croppedSource;
    ComPtr<ID2D1Bitmap1> croppedBitmap;
    std::shared_ptr<Image> addedCapture;
};

bool IsRedaction(Tool tool) {
    return tool == Opaque || tool == Blur || tool == BlurSecure || tool == Pixelate || tool == EraseRegion || tool == BlurText || tool == EraseText;
}
bool IsRedaction(const Mark& mark) { return IsRedaction(mark.tool); }
bool TextOnly(const Mark& mark) { return mark.textOnly || mark.tool == BlurText || mark.tool == EraseText; }
bool Erases(Tool tool) { return tool == EraseRegion || tool == EraseText; }
bool HasDegree(Tool tool) { return tool == Blur || tool == BlurSecure || tool == BlurText || tool == Pixelate; }
bool SameRect(RECT a, RECT b) { return EqualRect(&a, &b) != FALSE; }
RECT UnclippedBounds(const Mark& mark) {
    const auto box = mark.Bounds();
    const LONG x = std::lround(box.left), y = std::lround(box.top);
    return {x, y, x + std::lround(box.right - box.left), y + std::lround(box.bottom - box.top)};
}
bool WordsMatch(const Mark& mark, const Image& source) {
    return mark.words && mark.words->source == &source && SameRect(mark.words->region, UnclippedBounds(mark));
}
std::vector<RECT> ConcealMasks(const Mark& mark, const Image& source) {
    const RECT region = UnclippedBounds(mark);
    if (!TextOnly(mark) || !WordsMatch(mark, source) || mark.words->status.load() != 1) return {region};
    auto boxes = mark.words->boxes;
    for (auto& box : boxes) OffsetRect(&box, region.left, region.top);
    return boxes;
}
bool IsPath(Tool tool) { return tool == Polygon || tool == Polyline; }
bool IsInk(Tool tool) { return tool == Pen || tool == Highlighter; }
bool CanFill(Tool tool) { return tool==Rectangle || tool==Ellipse || tool==Polygon; }
bool CanPattern(Tool tool) { return CanFill(tool) || tool==Line || tool==Arrow || tool==Polyline; }
bool Hit(D2D1_RECT_F r, D2D1_POINT_2F p, float margin) {
    return p.x >= r.left - margin && p.x <= r.right + margin &&
        p.y >= r.top - margin && p.y <= r.bottom + margin;
}
float SegmentDistance(D2D1_POINT_2F p, D2D1_POINT_2F a, D2D1_POINT_2F b) {
    const float x = b.x-a.x, y = b.y-a.y, length = x*x+y*y;
    const auto t = length ? std::clamp(((p.x-a.x)*x+(p.y-a.y)*y)/length,0.0f,1.0f) : 0.0f;
    return std::hypot(a.x+t*x-p.x,a.y+t*y-p.y);
}
D2D1_POINT_2F BendControl(D2D1_POINT_2F a, D2D1_POINT_2F middle, D2D1_POINT_2F b) {
    return {2*middle.x-(a.x+b.x)/2,2*middle.y-(a.y+b.y)/2};
}
bool PointInRing(std::span<const D2D1_POINT_2F> points,D2D1_POINT_2F p) {
    bool inside{};
    for (size_t i=0,j=points.size()-1;i<points.size();j=i++) {
        const auto a=points[i],b=points[j];
        if ((a.y>p.y)!=(b.y>p.y) && p.x<(b.x-a.x)*(p.y-a.y)/(b.y-a.y)+a.x) inside=!inside;
    }
    return inside;
}
bool HitMark(const Mark& mark, D2D1_POINT_2F p, float tolerance) {
    if (!(mark.points.size()==3 && (mark.tool==Line || mark.tool==Arrow)) &&
        !Hit(mark.Bounds(), p, tolerance)) return false;
    if (mark.tool==Rectangle || mark.tool==Ellipse) {
        const auto box=mark.Bounds();
        const auto edge=tolerance+(mark.stroke>0 ? mark.stroke/2 : 1.5f);
        if (mark.tool==Rectangle)
            return mark.filled || p.x<=box.left+edge || p.x>=box.right-edge ||
                p.y<=box.top+edge || p.y>=box.bottom-edge;
        const auto center=Center(box);
        const float x=(box.right-box.left)/2,y=(box.bottom-box.top)/2;
        if (x<=0 || y<=0) return true;
        const float dx=p.x-center.x,dy=p.y-center.y;
        if (std::hypot(dx/(x+edge),dy/(y+edge))>1) return false;
        return mark.filled || x<=edge || y<=edge || std::hypot(dx/(x-edge),dy/(y-edge))>=1;
    }
    if (!IsInk(mark.tool) && !IsPath(mark.tool) && mark.tool != Line && mark.tool != Arrow) return true;
    const auto& points = mark.points;
    if (mark.tool==Polygon && mark.filled && PointInRing(points,p)) return true;
    tolerance += mark.stroke > 0 ? mark.stroke/2 : (mark.tool == Highlighter ? 7.5f : 1.5f);
    if ((mark.tool==Line || mark.tool==Arrow) && points.size()==3) {
        const auto a=points.front(), b=points.back(), c=BendControl(a,points[1],b);
        auto previous=a;
        for (int i=1;i<=20;++i) {
            const float t=i/20.f, u=1-t;
            const D2D1_POINT_2F next{u*u*a.x+2*u*t*c.x+t*t*b.x,u*u*a.y+2*u*t*c.y+t*t*b.y};
            if (SegmentDistance(p,previous,next)<=tolerance) return true;
            previous=next;
        }
        return false;
    }
    if (points.size() == 1) return SegmentDistance(p, points[0], points[0]) <= tolerance;
    for (size_t i = 1; i < points.size(); ++i)
        if (SegmentDistance(p, points[i-1], points[i]) <= tolerance) return true;
    return mark.tool == Polygon && SegmentDistance(p, points.back(), points.front()) <= tolerance;
}
std::array<D2D1_POINT_2F, 8> MarkHandles(D2D1_RECT_F r) {
    const auto c = Center(r);
    return {{{r.left,r.top},{c.x,r.top},{r.right,r.top},{r.right,c.y},
        {r.right,r.bottom},{c.x,r.bottom},{r.left,r.bottom},{r.left,c.y}}};
}
void ResizeMark(Mark& mark, const Mark& original, int handle, D2D1_POINT_2F p) {
    mark = original;
    if (handle >= 20) {
        mark.points[size_t(handle-20)] = p;
        return;
    }
    if (handle == 11) { mark.sample=p; return; }
    if (handle == 8) {
        if (SegmentDistance(p,mark.points.front(),mark.points.back()) <= 1.5f) {
            if (mark.points.size()>2) mark.points.erase(mark.points.begin()+1);
            return;
        }
        if (mark.points.size() == 2) mark.points.insert(mark.points.begin()+1, p);
        else mark.points[1] = p;
        return;
    }
    if (handle == 9 || handle == 10) {
        mark.points[handle == 9 ? 0 : mark.points.size()-1] = p;
        return;
    }
    const auto box = original.Bounds();
    auto next = box;
    if (handle == 0 || handle >= 6) next.left = std::min(p.x, box.right-1);
    if (handle >= 2 && handle <= 4) next.right = std::max(p.x, box.left+1);
    if (handle <= 2) next.top = std::min(p.y, box.bottom-1);
    if (handle >= 4 && handle <= 6) next.bottom = std::max(p.y, box.top+1);
    for (auto& point : mark.points) {
        if (box.right > box.left) point.x = next.left + (point.x-box.left)*(next.right-next.left)/(box.right-box.left);
        if (box.bottom > box.top) point.y = next.top + (point.y-box.top)*(next.bottom-next.top)/(box.bottom-box.top);
    }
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
        if (mark.locked || !HitMark(mark, point, radius) || (partial && !IsInk(mark.tool))) {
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

void Blackout(Image& image, RECT rect) {
    for (LONG y = rect.top; y < rect.bottom; ++y) {
        auto row = image.pixels.data() + (size_t(y) * image.width + rect.left) * 4;
        for (int x = 0; x < Width(rect); ++x) {
            row[x * 4] = row[x * 4 + 1] = row[x * 4 + 2] = 0;
            row[x * 4 + 3] = 255;
        }
    }
}

void FilterPixels(Image& image, RECT rect, Tool tool, int size,int seed=0) {
    const int width = Width(rect), height = Height(rect);
    if (width <= 0 || height <= 0) return;
    if (width * int64_t(height) < 2) { Blackout(image, rect); return; }
    const auto pixel = [&](int x, int y) {
        return image.pixels.data() + (size_t(y + rect.top) * image.width + x + rect.left) * 4;
    };
    if (tool == Pixelate) {
        const int cell = size;
        const auto hash=uint32_t(seed)*0x9E3779B9u;
        const int offsetX=int((hash&65535)%cell), offsetY=int((hash>>16)%cell);
        for (int y = -offsetY; y < height; y += cell) for (int x = -offsetX; x < width; x += cell) {
            const auto left=std::max(x,0),top=std::max(y,0);
            const auto right=std::min(x+cell,width),bottom=std::min(y+cell,height);
            const auto count=(right-left)*(bottom-top);
            unsigned sum[3]{};
            for (int j=top;j<bottom;++j) for (int i=left;i<right;++i)
                for (int c = 0; c < 3; ++c) sum[c] += pixel(i, j)[c];
            for (int j=top;j<bottom;++j) for (int i=left;i<right;++i)
                for (int c = 0; c < 3; ++c) pixel(i, j)[c] = count == 1 ? 0 : BYTE(sum[c] / count);
        }
        return;
    }
    const int radius = size;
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

std::vector<RECT> EraseMasks(const Document& doc, const Image& source) {
    std::vector<RECT> masks;
    for (const auto& mark : doc.marks) if (Erases(mark.tool)) {
        const auto boxes = ConcealMasks(mark, source);
        masks.insert(masks.end(), boxes.begin(), boxes.end());
    }
    return masks;
}
bool PendingText(const Mark& mark, const Image& source) {
    return TextOnly(mark) && (!WordsMatch(mark, source) || mark.words->status.load() != 1);
}
std::vector<RECT> OpaqueMasks(const Document& doc, const Image& source) {
    std::vector<RECT> masks;
    for (const auto& mark : doc.marks) if (mark.tool == Opaque) {
        const auto boxes = ConcealMasks(mark, source);
        masks.insert(masks.end(), boxes.begin(), boxes.end());
    }
    return masks;
}
Image ConcealTile(const Image& source, RECT box, const Mark& mark, std::span<const RECT> eraseMasks,
    std::span<const RECT> opaqueMasks) {
    auto tile = CropPixels(source, box);
    const RECT local{0, 0, Width(box), Height(box)};
    if (mark.tool == Opaque || PendingText(mark, source)) Blackout(tile, local);
    else if (Erases(mark.tool)) FillBackground(source, box, eraseMasks, tile);
    else {
        for (const auto mask : opaqueMasks) {
            auto overlap = IntersectPixels(mask, box);
            if (!IsRectEmpty(&overlap)) {
                OffsetRect(&overlap, -box.left, -box.top);
                Blackout(tile, overlap);
            }
        }
        if (mark.tool==BlurSecure) FilterPixels(tile,local,Pixelate,std::clamp(mark.radius,4,64),mark.seed);
        FilterPixels(tile,local,mark.tool,std::clamp(mark.radius,mark.tool==Pixelate ? 2 : 1,64),mark.seed);
    }
    for (size_t p = 3; p < tile.pixels.size(); p += 4) tile.pixels[p] = 255;
    return tile;
}
void FlattenRedactions(Image& image, const Image& source, const Document& doc, LONG x, LONG y, bool sanitize) {
    const RECT view{x, y, x + LONG(image.width), y + LONG(image.height)};
    const RECT sourceBounds{0, 0, LONG(source.width), LONG(source.height)};
    const auto opaque = OpaqueMasks(doc, source);
    auto exclusions = EraseMasks(doc, source);
    exclusions.insert(exclusions.end(), opaque.begin(), opaque.end());
    auto render = [&](const Mark& mark) {
        for (const auto box : ConcealMasks(mark, source)) {
            RECT dest = IntersectPixels(box, view);
            if (IsRectEmpty(&dest)) continue;
            OffsetRect(&dest, -x, -y);
            if (sanitize || mark.tool == Opaque || PendingText(mark, source)) {
                Blackout(image, dest);
                continue;
            }
            const auto sample = IntersectPixels(box, sourceBounds);
            const auto visible = IntersectPixels(sample, view);
            if (IsRectEmpty(&visible)) continue;
            const auto tile = ConcealTile(source, sample, mark, exclusions, opaque);
            for (LONG row = visible.top; row < visible.bottom; ++row)
                std::copy_n(tile.pixels.data() + (size_t(row - sample.top) * tile.width + visible.left - sample.left) * 4,
                    size_t(Width(visible)) * 4,
                    image.pixels.data() + (size_t(row - y) * image.width + visible.left - x) * 4);
        }
    };
    for (const auto& mark : doc.marks) if (IsRedaction(mark) && mark.tool != Opaque) render(mark);
    for (const auto& mark : doc.marks) if (mark.tool == Opaque) render(mark);
}

struct Editor {
    explicit Editor(Image source) : image(std::move(source)) {}
    Image image;
    UINT selectionMode{};
    int vertex{-1};
    std::vector<D2D1_POINT_2F> selectionPath;
    Graphics graphics;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> gpu;
    ComPtr<IDXGISwapChain1> swap;
    ComPtr<ID2D1Bitmap1> source;
    ComPtr<IDWriteTextFormat> annotation;
    HWND window{}, zoomEntry{};
    WNDPROC zoomProc{};
    std::vector<Document> history{Document{}};
    size_t revision{};
    Tool tool{SelectTool};
    float cropAspect{};
    HMENU actions{};
    int openGroup{-1};
    bool snapping{}, spacePan{}, temporaryPan{};
    UINT hover{};
    ComPtr<IDWriteTextFormat> chromeText, chromeCenter, chromeBold;
    std::optional<Mark> draft;
    std::optional<Document> dragDocument;
    size_t picked{SIZE_MAX};
    std::vector<size_t> groupDraft;
    size_t editingText{SIZE_MAX};
    bool dragging{}, dragOut{}, pinned{}, erased{}, changed{}, locked{}, passThrough{};
    int handle{-1}, pinOpacity{255};
    uint32_t color{Palette[0]};
    float stroke{};
    Tool defaultRedaction{Opaque};
    bool sanitizedExport{};
    int font{20}, radius{12}, head{1}, counter{1}, concealDegree{12};
    bool pixelateText{}, smoothPen{true}, inverseArrow{}, filled{};
    unsigned pattern{};
    float markOpacity{1};
    ComPtr<IDWriteTextFormat> customAnnotation;
    int customSize{};
    D2D1_POINT_2F offset{10, 10}, previous{};
    float zoom{1};

    ~Editor() { if (actions) DestroyMenu(actions); }
    Document const& Current() const { return dragDocument ? *dragDocument : history[revision]; }
    Mark NewMark(Tool kind, std::vector<D2D1_POINT_2F> points, int step = 0) const {
        Mark mark{kind, std::move(points), {}, step, {}, color, stroke, font,
            HasDegree(kind) ? concealDegree : radius, head};
        mark.textOnly = kind == Pixelate && pixelateText;
        if (kind==Pixelate || kind==BlurSecure) mark.seed=int(Now().LowPart);
        mark.smooth=kind!=Pen || smoothPen;
        mark.filled=CanFill(kind) && filled;
        mark.pattern=CanPattern(kind) ? pattern : 0;
        mark.opacity=markOpacity;
        return mark;
    }
    void Preferences(const NativeSettings& options) {
        constexpr Tool styles[]{Opaque,Blur,Pixelate};
        color=Palette[options.annotateColor];
        stroke=2.f*options.annotateStroke;
        defaultRedaction=styles[options.redactionStyle];
        sanitizedExport=options.sanitizedExport!=0;
        smoothPen=options.smoothPen!=0;
        inverseArrow=options.inverseArrow!=0;
    }
    float StrokeWidth(const Mark& mark) const {
        return mark.stroke > 0 ? mark.stroke : (mark.tool==Highlighter ? 15.f : 3.f);
    }
    const Image& Source(const Document& doc) const { return doc.croppedSource ? *doc.croppedSource : image; }
    void QueueWords(Document& next) {
        const auto& pixels = Source(next);
        for (auto& mark : next.marks) {
            if (!TextOnly(mark) || WordsMatch(mark, pixels)) continue;
            auto reading = std::make_shared<WordRead>();
            reading->source = &pixels;
            reading->region = UnclippedBounds(mark);
            mark.words = reading;
            const auto box = IntersectPixels(reading->region, {0, 0, LONG(pixels.width), LONG(pixels.height)});
            if (IsRectEmpty(&box)) { reading->status = 1; continue; }
            auto crop = CropPixels(pixels, box);
            std::thread([reading, box, crop = std::move(crop)] {
                const auto apartment = RoInitialize(RO_INIT_MULTITHREADED);
                if (FAILED(apartment)) { reading->status = -1; return; }
                try {
                    reading->boxes = ConcealWordBoxes(crop);
                    for (auto& word : reading->boxes)
                        OffsetRect(&word, box.left - reading->region.left, box.top - reading->region.top);
                    reading->status = 1;
                } catch (...) { reading->status = -1; }
                RoUninitialize();
            }).detach();
            if (window) SetTimer(window, ConcealTimer, 120, nullptr);
        }
    }
    void Save(Document next) {
        QueueWords(next);
        groupDraft.clear();
        history.erase(history.begin() + revision + 1, history.end());
        history.push_back(std::move(next));
        ++revision;
    }
    void StepRevision(bool redo, float width, float height) {
        if ((redo && revision+1==history.size()) || (!redo && !revision)) return;
        if (!redo) { draft.reset(); editingText=SIZE_MAX; }
        const auto before=ViewTransform();
        if (redo) ++revision; else --revision;
        if (window) SetTimer(window, ConcealTimer, 120, nullptr);
        picked=SIZE_MAX;
        groupDraft.clear();
        const auto after=ViewTransform();
        if (before._11!=after._11 || before._12!=after._12 || before._21!=after._21 || before._22!=after._22)
            FitView(width,height);
    }
    void TransformPage(UINT id) {
        auto doc=Current();
        if (id==RotateId) {
            doc.rotation=(doc.rotation+1)%4;
            std::swap(doc.scaleX,doc.scaleY);
            doc.flip=((doc.flip&1)<<1)|((doc.flip&2)>>1);
        } else doc.flip^=id==FlipHId ? 1 : 2;
        Save(std::move(doc));
    }
    unsigned SelectedGroup() const {
        return picked<Current().marks.size() ? Current().marks[picked].group : 0;
    }
    void ToggleGroupMember(size_t index) {
        if (index>=Current().marks.size() || Current().marks[index].locked) return;
        const auto group=Current().marks[index].group;
        const bool included=std::find(groupDraft.begin(),groupDraft.end(),index)!=groupDraft.end();
        for (size_t i=0;i<Current().marks.size();++i) {
            if (i!=index && (!group || Current().marks[i].group!=group)) continue;
            std::erase(groupDraft,i);
            if (!included && !Current().marks[i].locked) groupDraft.push_back(i);
        }
        picked=included ? (groupDraft.empty() ? SIZE_MAX : groupDraft.back()) : index;
    }
    void Pick(D2D1_POINT_2F point,bool additive) {
        const auto& marks=Current().marks;
        for (size_t i=marks.size();i>0;--i) {
            if (!HitMark(marks[i-1],point,5/zoom)) continue;
            if (!additive) { picked=i-1; return; }
            if (groupDraft.empty() && picked<marks.size()) {
                if (picked==i-1) { picked=SIZE_MAX; return; }
                ToggleGroupMember(picked);
            }
            ToggleGroupMember(i-1);
            return;
        }
        if (!additive) picked=SIZE_MAX;
    }
    void SelectArea(std::span<const D2D1_POINT_2F> path,bool marquee,bool contained,bool additive) {
        const auto& marks=Current().marks;
        if (!additive) { groupDraft.clear(); picked=SIZE_MAX; }
        else if (groupDraft.empty() && picked<marks.size()) ToggleGroupMember(picked);
        const auto area=Box(path.front(),path.back());
        for (size_t i=0;i<marks.size();++i) {
            const auto b=marks[i].Bounds();
            const bool matches=!marquee ? PointInRing(path,Center(b)) :
                contained ? b.left>=area.left && b.right<=area.right && b.top>=area.top && b.bottom<=area.bottom :
                b.left<=area.right && b.right>=area.left && b.top<=area.bottom && b.bottom>=area.top;
            if (!matches || marks[i].locked) continue;
            if (std::find(groupDraft.begin(),groupDraft.end(),i)==groupDraft.end()) groupDraft.push_back(i);
        }
        if (!groupDraft.empty()) picked=groupDraft.back();
    }
    void InsertLayer(Image pixels) {
        auto layer=std::make_shared<Image>(std::move(pixels));
        auto doc=Current();
        const auto content=ContentBounds(doc);
        const auto scale=std::min({1.f,(content.right-content.left)/(2*layer->width),
            (content.bottom-content.top)/(2*layer->height)});
        const auto a=Center(content);
        doc.marks.push_back({ImageLayer,{a,{a.x+layer->width*scale,a.y+layer->height*scale}},
            {},0,MakeBitmap(*layer)});
        doc.marks.back().layer=std::move(layer);
        picked=doc.marks.size()-1;
        Save(std::move(doc));
    }
    void AddCapture(Image captured, bool expand) {
        auto next=Current();
        auto fresh=std::make_shared<Image>(std::move(captured));
        const auto& original=Source(next);
        if (!expand) {
            const auto view=ContentBounds(next);
            const float x=view.left+std::max(0.f,(view.right-view.left-fresh->width)/2);
            const float y=view.top+std::max(0.f,(view.bottom-view.top-fresh->height)/2);
            next.marks.push_back({ImageLayer,{{x,y},{x+fresh->width,y+fresh->height}},{},0,MakeBitmap(*fresh)});
            next.marks.back().layer=fresh;
            picked=next.marks.size()-1;
        } else {
            const auto base=next.crop.value_or(D2D1::RectF(0,0,float(original.width),float(original.height)));
            const UINT x=UINT(std::ceil(base.right)), y=UINT(std::max(0.f,std::floor(base.top)));
            const UINT width=x+fresh->width, height=std::max(UINT(std::ceil(base.bottom)),y+fresh->height);
            if (width>16384 || height>16384 || uint64_t(width)*height>67108864) Check(E_INVALIDARG);
            auto combined=std::make_shared<Image>(Image{width,height,std::vector<BYTE>(size_t(width)*height*4,255)});
            const UINT left=UINT(std::max(0.f,std::floor(base.left)));
            for (UINT row=y;row<std::min(original.height,UINT(std::ceil(base.bottom)));++row)
                if (left<std::min(x,original.width)) memcpy(combined->pixels.data()+4*(size_t(row)*width+left),
                    original.pixels.data()+4*(size_t(row)*original.width+left),4ull*(std::min(x,original.width)-left));
            for (UINT row=0;row<fresh->height;++row)
                memcpy(combined->pixels.data()+4*(size_t(row+y)*width+x),
                    fresh->pixels.data()+4*size_t(row)*fresh->width,4ull*fresh->width);
            next.croppedSource=combined;
            next.croppedBitmap=MakeBitmap(*combined);
            if (next.crop) next.crop=D2D1::RectF(base.left,base.top,float(width),float(height));
        }
        next.addedCapture=std::move(fresh);
        Save(std::move(next));
    }
    void SaveComparison(PCWSTR path) const {
        const auto& document=Current();
        const auto& pair=document.addedCapture;
        if (!pair) Check(E_INVALIDARG);
        // Use the source from before the current capture was added.
        size_t before=revision;
        while (before && history[before].addedCapture==pair) --before;
        const auto& original=Source(history[before]);
        const UINT w=std::max(original.width,pair->width),h=std::max(original.height,pair->height);
        if (uint64_t(w)*h>67108864) Check(E_INVALIDARG);
        const auto pad=[&](const Image& source) {
            Image result{w,h,std::vector<BYTE>(size_t(w)*h*4,255)};
            for (UINT row=0;row<source.height;++row)
                memcpy(result.pixels.data()+4*size_t(row)*w,source.pixels.data()+4*size_t(row)*source.width,4ull*source.width);
            return result;
        };
        const std::array frames{pad(original),pad(*pair)};
        SaveGifFrames(path,2,2,[&](UINT frame)->const Image& { return frames.at(frame); });
    }
    void SetMarkGroup(bool group) {
        auto doc=Current();
        if (group) {
            if (groupDraft.size()<2) return;
            unsigned id{};
            for (const auto& mark : doc.marks) id=std::max(id,mark.group);
            if (id==UINT_MAX) return;
            for (const auto index : groupDraft) doc.marks[index].group=id+1;
        } else {
            const auto id=SelectedGroup();
            if (!id) return;
            for (auto& mark : doc.marks) if (mark.group==id) mark.group=0;
        }
        Save(std::move(doc));
    }
    void MoveSelection(Document& doc,float dx,float dy) const {
        const auto group=SelectedGroup();
        for (size_t i=0;i<doc.marks.size();++i) {
            auto& mark=doc.marks[i];
            const bool selected=groupDraft.empty() ? i==picked || (group && mark.group==group) :
                std::find(groupDraft.begin(),groupDraft.end(),i)!=groupDraft.end();
            if (mark.locked || !selected) continue;
            for (auto& point : mark.points) { point.x+=dx; point.y+=dy; }
        }
    }
    bool EditableSelection() const {
        return picked<Current().marks.size() && !Current().marks[picked].locked;
    }
    void ChangeMark(UINT id) {
        if (picked>=Current().marks.size() || (id!=MarkLockId && !EditableSelection())) return;
        auto doc=Current();
        auto& marks=doc.marks;
        if (id==MarkLockId) marks[picked].locked=!marks[picked].locked;
        else if (id==MarkDuplicateId) {
            auto copy=marks[picked];
            copy.group=0;
            for (auto& point : copy.points) { point.x+=12; point.y+=12; }
            marks.insert(marks.begin()+picked+1,std::move(copy));
            ++picked;
        } else if (id==MarkDeleteId) {
            marks.erase(marks.begin()+picked);
            picked=SIZE_MAX;
        } else {
            auto destination=picked;
            switch (id) {
            case MarkForwardId: destination=std::min(picked+1,marks.size()-1); break;
            case MarkBackwardId: destination=picked ? picked-1 : 0; break;
            case MarkBackId: destination=0; break;
            case MarkFrontId: destination=marks.size()-1; break;
            }
            if (destination==picked) return;
            auto mark=std::move(marks[picked]);
            marks.erase(marks.begin()+picked);
            marks.insert(marks.begin()+destination,std::move(mark));
            picked=destination;
        }
        Save(std::move(doc));
    }
    IDWriteTextFormat* Font(int size) {
        if (size == 20) return annotation.Get();
        if (size != customSize) {
            Check(graphics.text->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD,
                DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, float(size), L"",
                customAnnotation.ReleaseAndGetAddressOf()));
            Check(customAnnotation->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER));
            customSize = size;
        }
        return customAnnotation.Get();
    }
    void Device(ID3D11Device* use = nullptr) {
        if (use) { device = use; device->GetImmediateContext(&gpu); }
        else Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &gpu));
        graphics.Open(device.Get());
        graphics.Text();
        chromeText = ui::Format(graphics, 12);
        chromeCenter = ui::Format(graphics, 11, true);
        chromeBold = ui::Format(graphics, 13, true, true);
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
        const auto& base=doc.croppedSource ? *doc.croppedSource : image;
        D2D1_RECT_F bounds{0, 0, float(base.width), float(base.height)};
        for (const auto& mark : doc.marks) {
            if (IsRedaction(mark) || mark.tool==Spotlight) continue;
            auto r=mark.Bounds();
            const auto include=[&](D2D1_POINT_2F p) {
                r={std::min(r.left,p.x),std::min(r.top,p.y),std::max(r.right,p.x),std::max(r.bottom,p.y)};
            };
            float ink=0;
            if (IsInk(mark.tool) || CanPattern(mark.tool) || mark.tool==Cloud) ink=StrokeWidth(mark)/2;
            if (mark.tool==Cloud) {
                const auto bump=[&](float side) {
                    return side*mark.radius/(48*std::max(1,int(side/17)));
                };
                const auto x=bump(r.bottom-r.top), y=bump(r.right-r.left);
                r={r.left-x,r.top-y,r.right+x,r.bottom+y};
            }
            if (mark.tool==Arrow || mark.tool==Line) {
                const auto a=mark.points.front(), b=mark.points.back();
                auto control=Mid(a,b);
                if (mark.points.size()>2) {
                    control=BendControl(a,mark.points[1],b);
                    const auto extremum=[](float from,float via,float to) {
                        const auto divisor=from-2*via+to;
                        return divisor ? std::clamp((from-via)/divisor,0.f,1.f) : 0.f;
                    };
                    for (const float t : {extremum(a.x,control.x,b.x),extremum(a.y,control.y,b.y)}) {
                        const auto u=1-t;
                        include({u*u*a.x+2*u*t*control.x+t*t*b.x,u*u*a.y+2*u*t*control.y+t*t*b.y});
                    }
                }
                if (mark.tool==Arrow && mark.head) {
                    const float length=10+2*StrokeWidth(mark);
                    const auto arrowhead=[&](D2D1_POINT_2F end) {
                        const auto angle=std::atan2(end.y-control.y,end.x-control.x);
                        for (float offset : {-.55f,.55f})
                            include({end.x-length*std::cos(angle+offset),end.y-length*std::sin(angle+offset)});
                    };
                    arrowhead(b);
                    if (mark.head==2) arrowhead(a);
                }
            }
            const auto sourceWidth=float(base.width), sourceHeight=float(base.height);
            if (r.left-ink<0) bounds.left=std::min(bounds.left,std::floor(r.left-ink)-16);
            if (r.top-ink<0) bounds.top=std::min(bounds.top,std::floor(r.top-ink)-16);
            if (r.right+ink>sourceWidth) bounds.right=std::max(bounds.right,std::ceil(r.right+ink)+16);
            if (r.bottom+ink>sourceHeight) bounds.bottom=std::max(bounds.bottom,std::ceil(r.bottom+ink)+16);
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
    void Smooth(ID2D1DeviceContext* draw, const Mark& mark, float thickness,ID2D1StrokeStyle* style=nullptr) {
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
        draw->DrawGeometry(path.Get(),graphics.brush.Get(),thickness,style);
    }
    void Shape(const Mark& mark) {
        const auto a = mark.points.front(), b = mark.points.back();
        const auto box = Box(a, b);
        const auto middle = Center(box);
        auto draw = graphics.draw.Get();
        auto brush = graphics.brush.Get();
        const D2D1::ColorF accent(mark.color,mark.opacity);
        const float weight=StrokeWidth(mark);
        brush->SetColor(accent);
        ComPtr<ID2D1StrokeStyle> style;
        if (mark.pattern && CanPattern(mark.tool)) {
            ComPtr<ID2D1Factory> factory;
            draw->GetFactory(&factory);
            const auto dotted=mark.pattern==2;
            auto properties=D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_FLAT,D2D1_CAP_STYLE_FLAT,
                dotted ? D2D1_CAP_STYLE_ROUND : D2D1_CAP_STYLE_FLAT,D2D1_LINE_JOIN_ROUND,10,
                dotted ? D2D1_DASH_STYLE_DOT : D2D1_DASH_STYLE_DASH);
            Check(factory->CreateStrokeStyle(properties,nullptr,0,&style));
        }
        switch (mark.tool) {
        case Pen: case Highlighter:
            if (mark.tool == Highlighter) brush->SetColor(D2D1::ColorF(mark.color == Palette[0] ? 0xFFE62E : mark.color, 0.42f*mark.opacity));
            if (mark.points.size()==1) draw->FillEllipse({a,weight/2,weight/2},brush);
            else if (mark.smooth) Smooth(draw,mark,weight);
            else for (size_t i=1;i<mark.points.size();++i)
                draw->DrawLine(mark.points[i-1],mark.points[i],brush,weight);
            break;
        case Rectangle:
            if (mark.filled) draw->FillRectangle(box,brush);
            draw->DrawRectangle(box,brush,weight,style.Get());
            break;
        case Ellipse: {
            const D2D1_ELLIPSE ellipse{middle,(box.right-box.left)/2,(box.bottom-box.top)/2};
            if (mark.filled) draw->FillEllipse(ellipse,brush);
            draw->DrawEllipse(ellipse,brush,weight,style.Get());
            break;
        }
        case Line: case Arrow: {
            auto bend=Mid(a,b);
            if (mark.points.size()==2) draw->DrawLine(a,b,brush,weight,style.Get());
            else {
                bend=BendControl(a,mark.points[1],b);
                ComPtr<ID2D1Factory> factory;
                ComPtr<ID2D1PathGeometry> path;
                ComPtr<ID2D1GeometrySink> sink;
                draw->GetFactory(&factory);
                Check(factory->CreatePathGeometry(&path));
                Check(path->Open(&sink));
                sink->BeginFigure(a,D2D1_FIGURE_BEGIN_HOLLOW);
                sink->AddQuadraticBezier({bend,b});
                sink->EndFigure(D2D1_FIGURE_END_OPEN);
                Check(sink->Close());
                draw->DrawGeometry(path.Get(),brush,weight,style.Get());
            }
            if (mark.tool==Line) break;
            const auto tip = [&](D2D1_POINT_2F end) {
                const float angle = std::atan2(end.y-bend.y,end.x-bend.x), length = 10 + weight*2;
                for (float sign : {-1.0f, 1.0f}) {
                    const float wing = angle + sign * 0.55f;
                    draw->DrawLine(end, {end.x-length*std::cos(wing),end.y-length*std::sin(wing)}, brush, weight);
                }
            };
            if (mark.head) tip(b);
            if (mark.head == 2) tip(a);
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
                    sink->AddQuadraticBezier({{p.x + dx * mid + dy / count * mark.radius / 24, p.y + dy * mid - dx / count * mark.radius / 24},
                        {p.x + dx * end, p.y + dy * end}});
                }
            }
            sink->EndFigure(D2D1_FIGURE_END_CLOSED);
            Check(sink->Close());
            draw->DrawGeometry(path.Get(), brush, weight);
            break;
        }
        case Callout: {
            auto label = mark.Bounds();
            graphics.Fill(label, D2D1::ColorF(0.15f, 0.2f, 0.29f));
            draw->DrawLine({label.left, label.bottom}, {label.left - 12, label.bottom + 12}, brush, 2);
            label.left += 6;
            graphics.Label(mark.text, label, Font(mark.font));
            break;
        }
        case Text:
            draw->DrawTextW(mark.text.data(), static_cast<UINT32>(mark.text.size()), Font(mark.font),
                mark.Bounds(), brush, D2D1_DRAW_TEXT_OPTIONS_CLIP);
            break;
        case Step: case Letter:
            draw->FillEllipse({a, 14, 14}, brush);
            annotation->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
            graphics.Label(CounterLabel(mark.step, mark.tool == Letter), {a.x-14,a.y-14,a.x+14,a.y+14}, annotation.Get());
            annotation->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
            break;
        case Polygon: case Polyline: {
            ComPtr<ID2D1Factory> factory;
            ComPtr<ID2D1PathGeometry> path;
            ComPtr<ID2D1GeometrySink> sink;
            draw->GetFactory(&factory);
            Check(factory->CreatePathGeometry(&path));
            Check(path->Open(&sink));
            sink->BeginFigure(a,mark.filled ? D2D1_FIGURE_BEGIN_FILLED : D2D1_FIGURE_BEGIN_HOLLOW);
            sink->AddLines(mark.points.data()+1,UINT(mark.points.size()-1));
            sink->EndFigure(mark.tool==Polygon ? D2D1_FIGURE_END_CLOSED : D2D1_FIGURE_END_OPEN);
            Check(sink->Close());
            if (mark.filled) draw->FillGeometry(path.Get(),brush);
            draw->DrawGeometry(path.Get(),brush,weight,style.Get());
            break;
        }
        case ImageLayer:
            if (mark.bitmap) draw->DrawBitmap(mark.bitmap.Get(), box);
            break;
        case Crop: draw->DrawRectangle(box, brush, 2); break;
        default: break;
        }
    }
    void DrawMark(const Mark& mark, const Document& doc, D2D1_RECT_F content) {
        const auto box = mark.Bounds();
        if (IsRedaction(mark)) {
            const auto& pixels = Source(doc);
            const auto opaque = OpaqueMasks(doc, pixels);
            auto exclusions = Erases(mark.tool) ? EraseMasks(doc, pixels) : std::vector<RECT>{};
            if (Erases(mark.tool)) {
                exclusions.insert(exclusions.end(), opaque.begin(), opaque.end());
                const auto extra = ConcealMasks(mark, pixels);
                exclusions.insert(exclusions.end(), extra.begin(), extra.end());
            }
            for (auto mask : ConcealMasks(mark, pixels)) {
                mask = IntersectPixels(mask, {0, 0, LONG(pixels.width), LONG(pixels.height)});
                if (IsRectEmpty(&mask)) continue;
                const D2D1_RECT_F dest{float(mask.left), float(mask.top), float(mask.right), float(mask.bottom)};
                if (mark.tool == Opaque || PendingText(mark, pixels))
                    graphics.Fill(dest, D2D1::ColorF(0, 0, 0, 1));
                else
                    graphics.draw->DrawBitmap(MakeBitmap(ConcealTile(pixels, mask, mark, exclusions, opaque)).Get(),
                        dest, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR);
            }
        } else if (mark.tool == Spotlight) {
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
            const auto& base=doc.croppedSource ? *doc.croppedSource : image;
            const auto bitmap=doc.croppedBitmap ? doc.croppedBitmap.Get() : source.Get();
            const auto center = mark.sample.value_or(Center(box));
            const auto w = (box.right - box.left) / 4, h = (box.bottom - box.top) / 4;
            const D2D1_RECT_F sample{std::max(content.left, std::max(0.0f, center.x - w)),
                std::max(content.top, std::max(0.0f, center.y - h)),
                std::min(content.right, std::min(float(base.width), center.x + w)),
                std::min(content.bottom, std::min(float(base.height), center.y + h))};
            const auto obscured = std::any_of(doc.marks.begin(), doc.marks.end(), [&](const Mark& other) {
                if (!IsRedaction(other)) return false;
                for (const auto r : ConcealMasks(other, base))
                    if (r.left < sample.right && r.right > sample.left &&
                        r.top < sample.bottom && r.bottom > sample.top) return true;
                return false;
            });
            if (!obscured && sample.left < sample.right && sample.top < sample.bottom)
                graphics.draw->DrawBitmap(bitmap, box, 1, D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR, &sample);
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
        graphics.draw->DrawBitmap(doc.croppedBitmap ? doc.croppedBitmap.Get() : source.Get());
        for (size_t i = 0; i < doc.marks.size(); ++i) {
            const auto& mark = doc.marks[i];
            if ((!interactive || i != editingText) && (redactions || !IsRedaction(mark))) DrawMark(mark, doc, content);
        }
        if (redactions)
            for (const auto& mark : doc.marks) if (mark.tool == Opaque) DrawMark(mark, doc, content);
        graphics.draw->PopAxisAlignedClip();
        if (interactive && draft) {
            DrawMark(*draft, doc, content);
            if ((draft->tool == Text || draft->tool == Callout) && !dragging) {
                const auto box = draft->Bounds();
                graphics.brush->SetColor(D2D1::ColorF(0x0A84FF));
                graphics.draw->DrawRectangle(box,graphics.brush.Get(),1/zoom);
                if (draft->text.empty()) graphics.Label(L"Type here",box);
            }
        }
        if (interactive && picked < doc.marks.size()) {
            const auto& mark = doc.marks[picked];
            auto box = mark.Bounds();
            if (mark.group) for (const auto& member : doc.marks) {
                if (member.group!=mark.group) continue;
                const auto area=member.Bounds();
                box={std::min(box.left,area.left),std::min(box.top,area.top),
                    std::max(box.right,area.right),std::max(box.bottom,area.bottom)};
            }
            graphics.brush->SetColor(D2D1::ColorF(0.2f, 0.75f, 1));
            graphics.draw->DrawRectangle(box, graphics.brush.Get(), 1 / zoom);
            const auto dot = [&](D2D1_POINT_2F p, unsigned colorValue) {
                const auto r = 4 / zoom;
                graphics.Round({p.x-r,p.y-r,p.x+r,p.y+r}, 1 / zoom, D2D1::ColorF(colorValue));
            };
            for (const auto index : groupDraft)
                graphics.draw->DrawRectangle(doc.marks[index].Bounds(),graphics.brush.Get(),1/zoom);
            if (mark.group || mark.locked || groupDraft.size()>1) return;
            if (IsPath(mark.tool)) {
                for (size_t i=0;i<mark.points.size();++i)
                    dot(mark.points[i],int(i)==vertex ? 0xF5BC55 : 0x6BB1FF);
                return;
            }
            if (mark.tool==Magnifier) dot(mark.sample.value_or(Center(box)),0xF5BC55);
            if (mark.tool == Arrow || mark.tool == Line) {
                dot(mark.points.front(), 0x6BB1FF);
                dot(mark.points.back(), 0x6BB1FF);
                dot(mark.points.size() == 2 ? Mid(mark.points.front(), mark.points.back()) : mark.points[1], 0xF5BC55);
            } else if (mark.tool != Step && mark.tool != Letter && mark.tool != Text && mark.tool != Callout)
                for (auto p : MarkHandles(box)) dot(p, 0x6BB1FF);
        }
    }
    bool Context() const {
        return picked < Current().marks.size() || (tool != SelectTool && tool != Pan && tool != ImageLayer);
    }
    float CanvasTopEdge() const { return CanvasTop + (Context() ? 34.0f : 0.0f); }
    std::pair<UINT,UINT> PixelSize(const Document& document) const {
        const auto bounds=Bounds(document);
        const auto w=std::ceil(bounds.right)-std::floor(bounds.left), h=std::ceil(bounds.bottom)-std::floor(bounds.top);
        return {UINT(std::lround((document.rotation%2 ? h : w)*document.scaleX)),
            UINT(std::lround((document.rotation%2 ? w : h)*document.scaleY))};
    }
    bool ResizePage(UINT w,UINT h,bool aspectLock) {
        auto document=Current();
        const auto [width,height]=PixelSize(document);
        if (!width || !height || !w || w>16384 || (!aspectLock && (!h || h>16384))) return false;
        if (aspectLock) h=UINT(std::max(1L,std::lround(double(w)*height/width)));
        if (h>16384 || uint64_t(w)*h>67108864) return false;
        document.scaleX*=float(w)/width;
        document.scaleY*=float(h)/height;
        Save(std::move(document));
        return true;
    }
    D2D1::Matrix3x2F ViewTransform() const {
        return D2D1::Matrix3x2F::Rotation(float(Current().rotation)*90) *
            D2D1::Matrix3x2F::Scale(Current().flip&1 ? -Current().scaleX : Current().scaleX,
                Current().flip&2 ? -Current().scaleY : Current().scaleY);
    }
    D2D1_RECT_F ViewBounds() const {
        const auto bounds = Bounds(Current());
        const auto turn = ViewTransform();
        const auto a = turn.TransformPoint({bounds.left,bounds.top}), b = turn.TransformPoint({bounds.right,bounds.bottom});
        return {std::min(a.x,b.x),std::min(a.y,b.y),std::max(a.x,b.x),std::max(a.y,b.y)};
    }
    D2D1_POINT_2F ToDocument(D2D1_POINT_2F screen) const {
        auto inverse = ViewTransform();
        inverse.Invert();
        return inverse.TransformPoint({(screen.x-offset.x)/zoom,(screen.y-offset.y)/zoom});
    }
    void ZoomTo(float value, D2D1_POINT_2F anchor) {
        value = std::clamp(value, .05f, 10.0f);
        offset = {anchor.x - (anchor.x-offset.x)*value/zoom, anchor.y - (anchor.y-offset.y)*value/zoom};
        zoom = value;
    }
    void FitView(float width, float height, UINT mode = FitId) {
        const auto bounds = ViewBounds();
        const float top = CanvasTopEdge(), w = std::max(1.0f, width-RailWidth-32),
            h = std::max(1.0f, height-FooterHeight-top-22);
        const float imageWidth = std::max(1.0f, bounds.right-bounds.left);
        const float imageHeight = std::max(1.0f, bounds.bottom-bounds.top);
        const float horizontal = w/imageWidth, vertical = h/imageHeight;
        zoom = mode == ActualSizeId ? 1.0f : mode == FitWidthId ? horizontal :
            mode == FitHeightId ? vertical : std::min(horizontal, vertical);
        offset = {(width-RailWidth-imageWidth*zoom)/2-bounds.left*zoom,
            (height-FooterHeight+top-imageHeight*zoom)/2-bounds.top*zoom};
    }
    std::vector<Chip> Chips(float width, float height) const {
        const float center = width / 2, rail = width-RailWidth, base = height-FooterHeight;
        const float lowerRail = height-202, groupStart = center+119;
        std::vector<Chip> chips{
            {UndoId,Icon::Undo,{12,11,42,43},false,revision>0},
            {RedoId,Icon::Redo,{45,11,75,43},false,revision+1<history.size()},
            {ToolBase+Crop,Icon::Crop,{89,11,119,43},tool==Crop},
            {RotateId,Icon::Rotate,{121,11,151,43}},
            {ToolBase+Pan,Icon::Pan,{center-189,11,center-159,43},tool==Pan},
            {GroupBase+SelectGroup,Icon::Cursor,{center-155,11,center-125,43},tool==SelectTool},
            {GroupBase+DrawGroup,Icon::DrawGroup,{center-100,11,center-70,43},GroupFor(tool)==DrawGroup},
            {GroupBase+ShapesGroup,Icon::Shapes,{center-57,11,center-27,43},GroupFor(tool)==ShapesGroup},
            {GroupBase+TextGroup,Icon::TextGroup,{center-15,11,center+15,43},GroupFor(tool)==TextGroup},
            {GroupBase+EffectsGroup,Icon::Effects,{center+27,11,center+57,43},GroupFor(tool)==EffectsGroup},
            {GroupBase+ImageGroup,Icon::Photo,{center+70,11,center+100,43},GroupFor(tool)==ImageGroup},
            {ZoomInId,Icon::Plus,{rail+7,lowerRail,rail+41,lowerRail+30}},
            {ZoomPercentId,Icon::Count,{rail+4,lowerRail+30,rail+44,lowerRail+55}},
            {ZoomOutId,Icon::Minus,{rail+7,lowerRail+55,rail+41,lowerRail+85}},
            {FitMenuId,Icon::FitPage,{rail+7,lowerRail+94,rail+41,lowerRail+124}},
            {SnapId,snapping?Icon::Snap:Icon::NoSnap,{rail+7,lowerRail+128,rail+41,lowerRail+158},snapping},
            {SaveId,Icon::Download,{12,base+6,40,height-6}},
            {DoneId,Icon::Count,{46,base+6,118,height-6}},
            {DragId,Icon::Grip,{rail/2-55,base+6,rail/2+55,height-6}},
            {PinId,Icon::Pin,{rail-103,base+6,rail-73,height-6}},
            {CopyId,Icon::Copy,{rail-70,base+6,rail-40,height-6}},
            {FitId,Icon::FitScreen,{rail-37,base+6,rail-7,height-6}},
        };
        const auto group = openGroup == -1 ? GroupFor(tool) : openGroup;
        if (group == SelectGroup) {
            chips.push_back({ToolBase+SelectTool,Icon::SelectBox,{groupStart,11,groupStart+29,43},!selectionMode});
            chips.push_back({LassoId,Icon::Lasso,{groupStart+35,11,groupStart+64,43},selectionMode==LassoId});
            chips.push_back({TextSelectId,Icon::TextSelect,{groupStart+70,11,groupStart+99,43},selectionMode==TextSelectId});
        } else if (group >= 0) {
            float x = groupStart;
            for (const auto item : GroupTools[group]) {
                if (x+62>width-86) break;
                chips.push_back({ToolBase+item,ToolIcons[item],{x,11,x+29,43},tool==item});
                x += 31;
            }
            if (group == ImageGroup) {
                chips.push_back({BackgroundId,Icon::Background,{x,11,x+29,43}});
                x += 31;
            }
            chips.push_back({MoreId,Icon::More,{x,11,x+29,43}});
        }
        const auto extra=group == SelectGroup ? groupStart+110 : width-78;
        if (group!=ImageGroup) chips.push_back({BackgroundId,Icon::Background,{extra,11,extra+30,43}});
        if (group!=ShapesGroup)
            chips.push_back({ToolBase+Step,Icon::Counter,{extra+35,11,extra+65,43},tool==Step});
        return chips;
    }
    void Toolbar(float width, float height) {
        auto& g = graphics;
        const float rail = width-RailWidth, base = height-FooterHeight;
        g.Fill({0,0,width,ToolbarHeight}, ui::Chrome);
        g.Fill({0,ToolbarHeight-1,width,ToolbarHeight}, ui::Hairline);
        g.Fill({81,16,82,37}, ui::Hairline);
        g.Fill({width/2-115,16,width/2-114,37}, ui::Hairline);
        if (openGroup>=0 || GroupFor(tool)>=0)
            g.Fill({width/2+110,16,width/2+111,37},ui::Hairline);
        g.Fill({rail,ToolbarHeight,width,height}, ui::Chrome);
        g.Fill({0,base,rail,height}, ui::Chrome);
        g.Fill({0,base,rail,base+1}, ui::Hairline);
        g.Fill({rail+12,height-112,rail+36,height-111}, ui::Hairline);
        for (const auto& chip : Chips(width,height)) {
            const auto box = chip.box;
            if (chip.id == DoneId) {
                g.Round(box, 7, hover==chip.id ? ui::Accent : ui::Primary);
                ui::Text(g,L"Done",box,chromeBold.Get());
            } else {
                if (chip.selected || hover==chip.id) g.Round(box,6,chip.selected ? ui::Selected : ui::Hairline);
                if (chip.selected) ui::Outline(g,box,6,D2D1::ColorF(0x85858F,.55f));
                if (chip.id == DragId) {
                    ui::Glyph(g,Icon::Grip,{box.left+5,box.top,box.left+26,box.bottom},12);
                    ui::Text(g,L"Drag & Drop",{box.left+28,box.top,box.right,box.bottom},chromeText.Get());
                } else if (chip.id == ZoomPercentId) {
                    ui::Text(g,std::to_wstring(int(std::lround(zoom*100)))+L"%",box,chromeCenter.Get());
                } else ui::Glyph(g,chip.icon,box,16,chip.enabled ? ui::Ink : ui::Disabled);
            }
        }
        if (!Context()) return;
        g.Fill({0,ToolbarHeight,rail,ToolbarHeight+34},ui::Chrome);
        g.Fill({0,ToolbarHeight+33,rail,ToolbarHeight+34},ui::Hairline);
        const auto activeTool = picked < Current().marks.size() ? Current().marks[picked].tool : tool;
        if (IsRedaction(activeTool)) {
            const auto* selected = picked < Current().marks.size() ? &Current().marks[picked] : nullptr;
            const bool text = selected ? TextOnly(*selected) : activeTool == BlurText || activeTool == EraseText ||
                (activeTool == Pixelate && pixelateText);
            const std::wstring name = activeTool == Pixelate && text ? L"Pixelate Text" : ToolNames[activeTool];
            auto field = [&](float left, float right, std::wstring_view label) {
                const D2D1_RECT_F box{left,ToolbarHeight+4,right,ToolbarHeight+31};
                g.Round(box,6,ui::Field);
                ui::Text(g,label,box,chromeCenter.Get());
            };
            field(14,154,name + L"  ?");
            if (HasDegree(activeTool)) {
                field(168,196,L"?");
                field(198,264,std::to_wstring(selected ? selected->radius : concealDegree) + L" px");
                field(266,294,L"+");
            }
            if (activeTool == Pixelate) field(308,408,text ? L"Text only ?" : L"Text only");
            if (selected && text && selected->words && WordsMatch(*selected,Source(Current()))) {
                const auto status = selected->words->status.load();
                const auto notice = status == 0 ? L"Finding text?" : status == -1 ? L"OCR unavailable" :
                    selected->words->boxes.empty() ? L"No text found" : L"";
                ui::Text(g,notice,{424,ToolbarHeight+4,600,ToolbarHeight+31},chromeText.Get());
            }
            return;
        }
        const bool colorable = activeTool != Crop;
        if (colorable) {
            for (size_t i = 0; i < std::size(Palette); ++i) {
                const float x = 14 + 26 * float(i);
                if (color == Palette[i]) ui::Outline(g,{x-3,ToolbarHeight+5,x+23,ToolbarHeight+30},12,ui::Ink);
                g.Round({x,ToolbarHeight+8,x+20,ToolbarHeight+27},10,D2D1::ColorF(Palette[i]));
            }
        }
        const std::wstring props[]{L"Stroke " + (stroke ? std::to_wstring(int(stroke)) : L"Auto"),
            L"Font " + std::to_wstring(font), L"Radius " + std::to_wstring(radius),
            head == 2 ? L"Arrow both" : head ? L"Arrow end" : L"No arrowhead", L"Counter " + std::to_wstring(counter)};
        for (size_t i = 0; i < std::size(props); ++i) {
            if (!PropertyVisible(activeTool,i)) continue;
            const float x = 178 + 90 * float(i);
            g.Round({x,ToolbarHeight+4,x+86,ToolbarHeight+31},6,ui::Field);
            ui::Text(g,props[i],{x+7,ToolbarHeight+4,x+86,ToolbarHeight+31},chromeText.Get());
        }
    }
    static bool PropertyVisible(Tool tool, size_t property) {
        switch (property) {
        case 0: return IsInk(tool) || tool==Rectangle || tool==Ellipse || tool==Line || tool==Arrow ||
            tool==Cloud || IsPath(tool);
        case 1: return tool==Text || tool==Callout;
        case 2: return tool==Blur || tool==Pixelate || tool==Eraser || tool==PartialEraser || tool==Magnifier;
        case 3: return tool==Arrow;
        case 4: return tool==Step || tool==Letter;
        default: return false;
        }
    }
    void View(float width, float height) {
        auto draw = graphics.draw.Get();
        draw->Clear(ui::Canvas);
        draw->PushAxisAlignedClip({0,pinned ? 0.0f : CanvasTopEdge(),
            pinned ? width : width-RailWidth,pinned ? height : height-FooterHeight},D2D1_ANTIALIAS_MODE_ALIASED);
        draw->SetTransform(ViewTransform() * D2D1::Matrix3x2F::Scale(zoom, zoom) * D2D1::Matrix3x2F::Translation(offset.x, offset.y));
        Scene(Current(), !pinned);
        if (!pinned) {
            auto bounds = Bounds(Current());
            const float rule = 1 / zoom;
            ui::Outline(graphics,{bounds.left-rule,bounds.top-rule,bounds.right+rule,bounds.bottom+rule},0,ui::Hairline);
        }
        draw->SetTransform(D2D1::Matrix3x2F::Identity());
        if (selectionPath.size()>1) {
            if (selectionMode==TextSelectId || selectionMode==MarqueeId) {
                const auto a=selectionPath.front(), b=selectionPath.back();
                const D2D1_RECT_F box{std::min(a.x,b.x),std::min(a.y,b.y),std::max(a.x,b.x),std::max(a.y,b.y)};
                graphics.Fill(box,D2D1::ColorF(0x0A84FF,.25f));
                ui::Outline(graphics,box,0,ui::Accent);
            } else {
                graphics.brush->SetColor(ui::Accent);
                for (size_t i=1;i<selectionPath.size();++i)
                    draw->DrawLine(selectionPath[i-1],selectionPath[i],graphics.brush.Get(),1.5f);
            }
        }
        draw->PopAxisAlignedClip();
        if (!pinned) Toolbar(width,height);
    }
    void Paint() {
        if (!swap) return;
        ComPtr<IDXGISurface> surface;
        Check(swap->GetBuffer(0, IID_PPV_ARGS(&surface)));
        auto draw = graphics.draw.Get();
        auto target = graphics.Bitmap(surface.Get(), D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW);
        draw->SetTarget(target.Get());
        draw->BeginDraw();
        const auto size = target->GetSize();
        View(size.width, size.height);
        Check(draw->EndDraw());
        draw->SetTarget(nullptr);
        Check(swap->Present(0, 0));
    }
    Image Flatten(bool sanitize=false,const Document* revisionDoc=nullptr) {
        const auto& doc=revisionDoc ? *revisionDoc : Current();
        const auto bounds = Bounds(doc);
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
        Scene(doc,false,false);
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
        FlattenRedactions(out,Source(doc),doc,LONG(x),LONG(y),sanitize);
        for (unsigned turn = 0; turn < doc.rotation; ++turn) {
            Image rotated{out.height,out.width,std::vector<BYTE>(out.pixels.size())};
            for (UINT y0 = 0; y0 < out.height; ++y0)
                for (UINT x0 = 0; x0 < out.width; ++x0)
                    std::memcpy(rotated.pixels.data()+(size_t(x0)*rotated.width+rotated.width-1-y0)*4,
                        out.pixels.data()+(size_t(y0)*out.width+x0)*4,4);
            out = std::move(rotated);
        }
        if (doc.flip&1)
            for (UINT row=0;row<out.height;++row) for (UINT col=0;col<out.width/2;++col) {
                auto first=out.pixels.begin()+(size_t(row)*out.width+col)*4;
                std::swap_ranges(first,first+4,out.pixels.begin()+(size_t(row+1)*out.width-1-col)*4);
            }
        if (doc.flip&2)
            for (UINT row=0;row<out.height/2;++row) {
                auto first=out.pixels.begin()+size_t(row)*out.width*4;
                std::swap_ranges(first,first+out.width*4,out.pixels.begin()+size_t(out.height-1-row)*out.width*4);
            }
        const auto [width,height]=PixelSize(doc);
        if (!width || !height || width>16384 || height>16384 || uint64_t(width)*height>67108864) Check(E_INVALIDARG);
        if (width==out.width && height==out.height) return out;
        // Nearest sampling keeps sanitized redaction boundaries opaque after enlargement.
        Image resized{width,height,std::vector<BYTE>(size_t(width)*height*4)};
        for (UINT y0=0;y0<height;++y0) for (UINT x0=0;x0<width;++x0)
            memcpy(resized.pixels.data()+(size_t(y0)*width+x0)*4,
                out.pixels.data()+(size_t(uint64_t(y0)*out.height/height)*out.width+uint64_t(x0)*out.width/width)*4,4);
        return resized;
    }
    enum CropResult { InvalidCrop, CropApplied, CropNeedsFlattening };
    CropResult ApplyCrop(D2D1_RECT_F requested,float aspect,bool flatten) {
        auto doc=Current();
        const auto& base=doc.croppedSource ? *doc.croppedSource : image;
        const auto limits=doc.crop.value_or(D2D1_RECT_F{0,0,float(base.width),float(base.height)});
        auto area=D2D1_RECT_F{std::max(limits.left,requested.left),std::max(limits.top,requested.top),
            std::min(limits.right,requested.right),std::min(limits.bottom,requested.bottom)};
        if (area.right<=area.left || area.bottom<=area.top) return InvalidCrop;
        if (aspect>0) {
            const auto w=area.right-area.left, h=area.bottom-area.top;
            const auto middle=Center(area);
            const auto halfW=std::min(w,h*aspect)/2, halfH=std::min(h,w/aspect)/2;
            area={middle.x-halfW,middle.y-halfH,middle.x+halfW,middle.y+halfH};
        }
        area={std::ceil(area.left),std::ceil(area.top),std::floor(area.right),std::floor(area.bottom)};
        if (area.right<=area.left || area.bottom<=area.top) return InvalidCrop;
        bool cutsArtwork{};
        for (const auto& mark : doc.marks) {
            const auto box=mark.Bounds();
            const auto margin=IsRedaction(mark) ? 0.0f : std::max(2.0f,mark.stroke);
            if (box.left-margin<area.left || box.top-margin<area.top || box.right+margin>area.right ||
                box.bottom+margin>area.bottom) { cutsArtwork=true; break; }
        }
        if (cutsArtwork && !flatten) return CropNeedsFlattening;
        doc.crop=area;
        if (cutsArtwork) {
            auto render=doc;
            render.rotation=render.flip=0;
            render.scaleX=render.scaleY=1;
            render.background={};
            auto pixels=std::make_shared<Image>(Flatten(sanitizedExport,&render));
            doc.croppedBitmap=MakeBitmap(*pixels);
            doc.crop=D2D1_RECT_F{0,0,float(pixels->width),float(pixels->height)};
            doc.croppedSource=std::move(pixels);
            doc.marks.clear();
            picked=SIZE_MAX;
        }
        Save(std::move(doc));
        return CropApplied;
    }
};

#ifdef WINSHOT_USE_RUST_CORE
using namespace winrt::Windows::Data::Json;
struct Project {
    winshot_project_handle* value{};
    ~Project() { winshot_project_free(value); }
};
constexpr PCWSTR Kinds[]{L"",L"",L"freehand",L"highlighter",L"rectangle",L"ellipse",L"line",L"curvedArrow",
    L"rectangle",L"text",L"callout",L"counter",L"redact",L"redact",L"redact",L"",
    L"polygon",L"polyline",L"",L"",L"counter",L"spotlight",L"magnifier",L"image",L"redact",L"redact",L"redact",L"redact"};
JsonArray Numbers(std::initializer_list<double> values) {
    JsonArray out;
    for (double value : values) out.Append(JsonValue::CreateNumberValue(value));
    return out;
}
void Number(JsonObject const& out, PCWSTR key, double value) { out.SetNamedValue(key,JsonValue::CreateNumberValue(value)); }
void TextValue(JsonObject const& out, PCWSTR key, winrt::hstring const& value) {
    out.SetNamedValue(key, JsonValue::CreateStringValue(value));
}
void Premultiply(Image& image, bool toStraight) {
    for (size_t i = 0; i < image.pixels.size(); i += 4) {
        auto p = image.pixels.data()+i;
        if (p[3] == 255 || !p[3]) continue;
        for (unsigned c = 0; c < 3; ++c) p[c] = toStraight ?
            BYTE(std::min(255, (p[c]*255 + p[3]/2)/p[3])) : BYTE((p[c]*p[3]+127)/255);
    }
}
Image ProjectImage(Project& project, int index) {
    struct Raster { winshot_raster value{}; ~Raster(){winshot_buffer_free(value.buffer);} } raster;
    if (winshot_project_image(project.value,index,&raster.value) != WINSHOT_OK) Check(E_FAIL);
    const auto& r = raster.value;
    if (r.stride != r.width*4ull || r.buffer.len != r.stride*r.height) Check(E_INVALIDARG);
    Image image{r.width,r.height,{r.buffer.data,r.buffer.data+r.buffer.len}};
    Premultiply(image,false);
    return image;
}
std::vector<std::uint8_t> ProjectBytes(Editor& editor) {
    const auto& doc = editor.Current();
    auto image = doc.croppedSource ? *doc.croppedSource : editor.image;
    Premultiply(image,true);
    Project project;
    if (winshot_project_new(CoreImage(image),&project.value) != WINSHOT_OK) Check(E_FAIL);
    JsonObject root;
    Number(root,L"version",1);
    if (doc.crop) {
        const auto r = *doc.crop;
        root.SetNamedValue(L"nativeCrop",Numbers({r.left,r.top,r.right,r.bottom}));
    }
    Number(root,L"nativeRotation",doc.rotation);
    if (doc.flip) Number(root,L"nativeFlip",doc.flip);
    if (doc.scaleX!=1 || doc.scaleY!=1) root.SetNamedValue(L"nativeScale",Numbers({doc.scaleX,doc.scaleY}));
    root.SetNamedValue(L"nativeBackground",Numbers({doc.background.padding,doc.background.aspect,
        doc.background.shadow ? 1.0 : 0.0,doc.background.gradient ? 1.0 : 0.0}));
    JsonArray annotations;
    for (const auto& mark : doc.marks) {
        JsonObject item;
        TextValue(item,L"type",Kinds[mark.tool]);
        Number(item,L"nativeTool",mark.tool);
        if (mark.locked) item.SetNamedValue(L"locked",JsonValue::CreateBooleanValue(true));
        if (mark.group) Number(item,L"group",mark.group);
        Number(item,L"nativeStroke",mark.stroke);
        Number(item,L"nativeHead",mark.head);
        if (!mark.smooth) item.SetNamedValue(L"nativeSmooth",JsonValue::CreateBooleanValue(false));
        if (mark.filled) item.SetNamedValue(L"nativeFilled",JsonValue::CreateBooleanValue(true));
        if (mark.pattern) Number(item,L"nativePattern",mark.pattern);
        if (mark.opacity!=1) Number(item,L"nativeOpacity",mark.opacity);
        if (mark.sample) item.SetNamedValue(L"nativeSample",Numbers({mark.sample->x,mark.sample->y}));
        Number(item,L"nativeRadius",mark.radius);
        Number(item,L"nativeStep",mark.step);
        Number(item,L"fontSize",mark.font);
        Number(item,L"thickness",mark.stroke ? mark.stroke : (mark.tool == Highlighter ? 15 : 3));
        wchar_t hex[8]{};
        swprintf_s(hex,L"#%06X",mark.color);
        TextValue(item,L"color",hex);
        if (!mark.text.empty()) TextValue(item,L"text",winrt::hstring(mark.text));
        JsonArray points;
        for (auto p : mark.points) points.Append(Numbers({p.x,p.y}));
        item.SetNamedValue(L"points",points);
        const auto r = Box(mark.points.front(),mark.points.back());
        item.SetNamedValue(L"rect",Numbers({r.left,r.top,r.right-r.left,r.bottom-r.top}));
        if (IsRedaction(mark)) {
            const auto effect = mark.tool == Opaque ? L"BlackOut" : mark.tool == Pixelate ? L"Pixelate" :
                Erases(mark.tool) ? L"Erase" : mark.tool==BlurSecure ? L"BlurSecure" : L"Blur";
            const bool textOnly = TextOnly(mark);
            TextValue(item,L"style",textOnly || Erases(mark.tool) ? L"BlackOut" : mark.tool == Blur ? L"BlurSmooth" : effect);
            TextValue(item,L"effect",effect);
            Number(item,L"strength",mark.strength);
            Number(item,L"seed",mark.seed);
            if (HasDegree(mark.tool))
                Number(item,mark.tool == Pixelate ? L"pixelateSize" : L"blurRadius",mark.radius);
            if (textOnly) {
                item.SetNamedValue(L"textOnly",JsonValue::CreateBooleanValue(true));
                if (!PendingText(mark,editor.Source(doc))) {
                    JsonArray boxes;
                    for (const auto box : mark.words->boxes)
                        boxes.Append(Numbers({double(box.left),double(box.top),double(Width(box)),double(Height(box))}));
                    item.SetNamedValue(L"textRects",boxes);
                }
            }
        }
        if (mark.layer) {
            auto layer = *mark.layer;
            Premultiply(layer,true);
            uint32_t index{};
            if (winshot_project_add_image(project.value,CoreImage(layer),&index) != WINSHOT_OK) Check(E_FAIL);
            Number(item,L"image",index);
        }
        annotations.Append(item);
    }
    root.SetNamedValue(L"annotations",annotations);
    const auto json = winrt::to_string(root.Stringify());
    CoreBuffer saved;
    if (winshot_project_set_schema(project.value,reinterpret_cast<const BYTE*>(json.data()),json.size()) != WINSHOT_OK ||
        winshot_project_save(project.value,&saved.value) != WINSHOT_OK) Check(E_FAIL);
    return {saved.value.data,saved.value.data+saved.value.len};
}
void LoadProject(Editor& editor, Project& project) {
    CoreBuffer schema;
    if (winshot_project_schema(project.value,&schema.value) != WINSHOT_OK) Check(E_FAIL);
    const auto root = JsonObject::Parse(winrt::to_hstring(
        std::string_view(reinterpret_cast<const char*>(schema.value.data),schema.value.len)));
    const auto number = [](JsonObject const& object, PCWSTR key, double fallback, double min, double max) {
        const double value = object.GetNamedNumber(key,fallback);
        if (!std::isfinite(value) || value < min || value > max) Check(E_INVALIDARG);
        return value;
    };
    const auto coord = [](JsonArray const& array, uint32_t i) {
        const double value = array.GetNumberAt(i);
        if (!std::isfinite(value) || std::abs(value) > 65536) Check(E_INVALIDARG);
        return float(value);
    };
    Document next;
    next.rotation=unsigned(number(root,L"nativeRotation",0,0,3));
    next.flip=unsigned(number(root,L"nativeFlip",0,0,3));
    if (root.HasKey(L"nativeScale")) {
        const auto scale=root.GetNamedArray(L"nativeScale");
        next.scaleX=coord(scale,0);
        next.scaleY=coord(scale,1);
        if (next.scaleX<=0 || next.scaleY<=0) Check(E_INVALIDARG);
    }
    if (root.HasKey(L"nativeCrop")) {
        const auto r = root.GetNamedArray(L"nativeCrop");
        next.crop = D2D1_RECT_F{coord(r,0),coord(r,1),coord(r,2),coord(r,3)};
        if (next.crop->left >= next.crop->right || next.crop->top >= next.crop->bottom) Check(E_INVALIDARG);
    }
    if (root.HasKey(L"nativeBackground")) {
        const auto b = root.GetNamedArray(L"nativeBackground");
        next.background = {std::clamp(coord(b,0),0.0f,256.0f),std::clamp(coord(b,1),0.0f,4.0f),
            coord(b,2) != 0,coord(b,3) != 0};
    }
    for (const auto& entry : root.GetNamedArray(L"annotations")) {
        const auto item = entry.GetObject();
        const auto name = item.GetNamedString(L"type",L"");
        Tool kind{};
        if (item.HasKey(L"nativeTool"))
            kind = Tool(int(number(item,L"nativeTool",0,2,BlurSecure)));
        else {
            const auto it = std::find_if(std::begin(Kinds),std::end(Kinds),[&](PCWSTR k){return *k && name == k;});
            if (it == std::end(Kinds)) Check(E_NOTIMPL);
            kind = Tool(it-std::begin(Kinds));
        }
        const bool textOnly = item.GetNamedBoolean(L"textOnly",false);
        if (name == L"redact" && (item.HasKey(L"effect") || !item.HasKey(L"nativeTool"))) {
            const auto fallback = item.GetNamedString(L"style",L"BlackOut");
            const auto mode = item.GetNamedString(L"effect",fallback);
            if (mode == L"Pixelate" || mode == L"Mosaic") kind = Pixelate;
            else if (mode == L"Erase") kind = textOnly ? EraseText : EraseRegion;
            else if (mode == L"BlurSecure" && !textOnly) kind=BlurSecure;
            else if (mode == L"Blur" || mode == L"BlurSmooth" || mode == L"BlurSecure") kind = textOnly ? BlurText : Blur;
            else kind = Opaque;
        }
        if (!*Kinds[kind]) Check(E_INVALIDARG);
        Mark mark{kind};
        mark.locked=item.GetNamedBoolean(L"locked",false);
        mark.group=unsigned(number(item,L"group",0,0,UINT_MAX));
        if (item.HasKey(L"points")) for (const auto& p : item.GetNamedArray(L"points")) {
            const auto pair = p.GetArray();
            mark.points.push_back({coord(pair,0),coord(pair,1)});
        }
        if (mark.points.empty() && item.HasKey(L"rect")) {
            const auto r = item.GetNamedArray(L"rect");
            const auto x = coord(r,0), y = coord(r,1);
            mark.points = {{x,y},{x+coord(r,2),y+coord(r,3)}};
        }
        if (mark.points.empty()) Check(E_INVALIDARG);
        if (IsRedaction(kind)) {
            const auto tx = float(number(item,L"tx",0,-65536,65536));
            const auto ty = float(number(item,L"ty",0,-65536,65536));
            for (auto& point : mark.points) { point.x += tx; point.y += ty; }
        }
        mark.text = std::wstring(item.GetNamedString(L"text",L""));
        mark.stroke = float(number(item,L"nativeStroke",item.GetNamedNumber(L"thickness",0),0,100));
        mark.strength = int(number(item,L"strength",45,1,100));
        mark.seed = int(number(item,L"seed",0,INT_MIN,INT_MAX));
        const int legacy = kind == Pixelate ? 2 + int(std::lround(mark.strength * .28)) :
            1 + int(std::lround(mark.strength * .24));
        mark.radius = int(number(item,L"nativeRadius",IsRedaction(kind) ? legacy : 12,1,64));
        if (HasDegree(kind))
            mark.radius = int(number(item,kind == Pixelate ? L"pixelateSize" : L"blurRadius",
                std::max(mark.radius, kind == Pixelate ? 2 : 1),kind == Pixelate ? 2 : 1,64));
        mark.textOnly = textOnly;
        if (TextOnly(mark) && item.HasKey(L"textRects")) {
            mark.words = std::make_shared<WordRead>();
            mark.words->source = &editor.Source(next);
            mark.words->region = UnclippedBounds(mark);
            const RECT region{0,0,Width(mark.words->region),Height(mark.words->region)};
            for (const auto& entryBox : item.GetNamedArray(L"textRects")) {
                const auto array = entryBox.GetArray();
                const LONG x = LONG(coord(array,0)), y = LONG(coord(array,1));
                const RECT box = IntersectPixels({x,y,x+LONG(coord(array,2)),y+LONG(coord(array,3))},region);
                if (!IsRectEmpty(&box)) mark.words->boxes.push_back(box);
            }
            mark.words->status = 1;
        }
        mark.step = int(number(item,L"nativeStep",1,0,999999));
        mark.head = int(number(item,L"nativeHead",1,0,2));
        mark.smooth=item.GetNamedBoolean(L"nativeSmooth",true);
        mark.filled=CanFill(kind) && item.GetNamedBoolean(L"nativeFilled",false);
        mark.pattern=unsigned(number(item,L"nativePattern",0,0,2));
        mark.opacity=float(number(item,L"nativeOpacity",1,0,1));
        if (item.HasKey(L"nativeSample")) {
            const auto sample=item.GetNamedArray(L"nativeSample");
            mark.sample=D2D1_POINT_2F{coord(sample,0),coord(sample,1)};
        }
        mark.font = int(number(item,L"fontSize",20,6,140));
        const auto color = winrt::to_string(item.GetNamedString(L"color",L"#FA3B47"));
        winshot_rgba rgba{};
        if (winshot_color_parse(reinterpret_cast<const BYTE*>(color.data()),color.size(),&rgba) == WINSHOT_OK)
            mark.color = DWORD(rgba.r)<<16 | DWORD(rgba.g)<<8 | rgba.b;
        if (kind == ImageLayer) {
            mark.layer = std::make_shared<Image>(ProjectImage(project,int(number(item,L"image",0,0,9999))));
            mark.bitmap = editor.MakeBitmap(*mark.layer);
        }
        next.marks.push_back(std::move(mark));
    }
    editor.Save(std::move(next));
}
void SaveProject(HWND hwnd, Editor& editor) {
    wchar_t path[32768] = L"WinShot X capture.winshot";
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = hwnd;
    dialog.lpstrFilter = L"WinShot project\0*.winshot\0\0";
    dialog.lpstrFile = path;
    dialog.nMaxFile = static_cast<DWORD>(std::size(path));
    dialog.lpstrDefExt = L"winshot";
    dialog.Flags = OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST;
    if (!GetSaveFileNameW(&dialog)) return;
    const auto bytes = ProjectBytes(editor);
    WriteLocalFile(path,bytes.data(),bytes.size());
    RememberLocalFile(path);
}
#endif
Editor* OpenEditor(Image image, bool pin, bool show = true, bool topmost=false);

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

INT_PTR CALLBACK ResizeDialog(HWND dialog,UINT message,WPARAM wp,LPARAM lp) {
    if (message==WM_INITDIALOG) {
        const auto editor=reinterpret_cast<Editor*>(lp);
        SetWindowLongPtrW(dialog,DWLP_USER,lp);
        const auto [w,h]=editor->PixelSize(editor->Current());
        SetDlgItemInt(dialog,IDC_RESIZE_WIDTH,w,FALSE);
        SetDlgItemInt(dialog,IDC_RESIZE_HEIGHT,h,FALSE);
        CheckDlgButton(dialog,IDC_RESIZE_LOCK,BST_CHECKED);
        EnableWindow(GetDlgItem(dialog,IDC_RESIZE_HEIGHT),FALSE);
        return TRUE;
    }
    if (message!=WM_COMMAND) return FALSE;
    if (LOWORD(wp)==IDCANCEL) { EndDialog(dialog,FALSE); return TRUE; }
    const bool locked=IsDlgButtonChecked(dialog,IDC_RESIZE_LOCK)==BST_CHECKED;
    if (LOWORD(wp)==IDC_RESIZE_LOCK) {
        EnableWindow(GetDlgItem(dialog,IDC_RESIZE_HEIGHT),!locked);
        return TRUE;
    }
    if (LOWORD(wp)!=IDOK) return FALSE;
    const auto editor=reinterpret_cast<Editor*>(GetWindowLongPtrW(dialog,DWLP_USER));
    const auto w=GetDlgItemInt(dialog,IDC_RESIZE_WIDTH,nullptr,FALSE);
    const auto h=GetDlgItemInt(dialog,IDC_RESIZE_HEIGHT,nullptr,FALSE);
    try {
        if (editor->ResizePage(w,h,locked)) { EndDialog(dialog,TRUE); return TRUE; }
    } catch (...) {}
    MessageBoxW(dialog,L"Enter valid pixel dimensions within 16,384 pixels per side and 64 Mi pixels.",
        L"Resize image",MB_ICONINFORMATION);
    return TRUE;
}

LRESULT CALLBACK ZoomEntryProc(HWND control,UINT msg,WPARAM wp,LPARAM lp) {
    const auto owner=GetParent(control);
    const auto editor=reinterpret_cast<Editor*>(GetWindowLongPtrW(owner,GWLP_USERDATA));
    if (!editor) return DefWindowProcW(control,msg,wp,lp);
    if (msg==WM_KEYDOWN && (wp==VK_RETURN || wp==VK_ESCAPE)) {
        SendMessageW(owner,WM_COMMAND,wp==VK_RETURN ? ZoomCommitId : ZoomCancelId,0);
        return 0;
    }
    return CallWindowProcW(editor->zoomProc,control,msg,wp,lp);
}

LRESULT CALLBACK EditorProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto e = reinterpret_cast<Editor*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!e) return DefWindowProcW(hwnd, msg, wp, lp);
    auto redraw = [&] { InvalidateRect(hwnd, nullptr, FALSE); };
    auto clientPoint = [&] { return D2D1_POINT_2F{float(GET_X_LPARAM(lp)), float(GET_Y_LPARAM(lp))}; };
    auto point = [&] { return e->ToDocument(clientPoint()); };
    RECT client{};
    GetClientRect(hwnd,&client);
    const float width = float(client.right), height = float(client.bottom);
    const auto popup = [&](std::initializer_list<std::pair<UINT,PCWSTR>> items, POINT position) {
        const auto menu = CreatePopupMenu();
        for (const auto& [id,label] : items) AppendMenuW(menu,MF_STRING,id,label);
        ClientToScreen(hwnd,&position);
        const auto chosen = TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,position.x,position.y,0,hwnd,nullptr);
        DestroyMenu(menu);
        if (chosen) SendMessageW(hwnd,WM_COMMAND,chosen,0);
    };
    auto finish = [&] {
        if (!e->draft) return;
        auto doc = e->Current();
        auto mark = std::move(*e->draft);
        e->draft.reset();
        const auto editing = std::exchange(e->editingText,SIZE_MAX);
        if (mark.tool==Arrow && editing==SIZE_MAX && e->inverseArrow)
            std::reverse(mark.points.begin(),mark.points.end());
        const auto box = mark.Bounds();
        if (mark.tool == Crop) {
            if (e->ApplyCrop(box,e->cropAspect,false)==Editor::CropNeedsFlattening &&
                MessageBoxW(hwnd,L"This crop cuts through artwork. Apply the crop and flatten its artwork?",
                    L"Crop image",MB_YESNO|MB_DEFBUTTON2|MB_ICONQUESTION)==IDYES)
                e->ApplyCrop(box,e->cropAspect,true);
            return;
        } else {
            if ((mark.tool == Text || mark.tool == Callout) && mark.text.empty()) return;
            if (IsPath(mark.tool) && mark.points.size() < (mark.tool == Polygon ? 3u : 2u)) return;
            const auto pixels = UnclippedBounds(mark);
            if (IsRedaction(mark) && IsRectEmpty(&pixels)) return;
            if (mark.tool==Magnifier && !mark.sample) mark.sample=Center(box);
            if (editing < doc.marks.size()) doc.marks[editing] = std::move(mark);
            else {
                if (IsRedaction(mark)) e->picked = doc.marks.size();
                doc.marks.push_back(std::move(mark));
            }
        }
        e->Save(std::move(doc));
    };
    const auto command = [&](UINT id) { SendMessageW(hwnd, WM_COMMAND, id, 0); };
    const auto selectTool = [&](Tool t) { command(ToolBase+t); };
    const auto stopSelection=[&] {
        auto path=std::move(e->selectionPath);
        e->selectionPath.clear();
        ReleaseCapture();
        if (path.size()<2) return;
        if (e->selectionMode==TextSelectId) {
            const auto flattened=e->Flatten(e->sanitizedExport);
            const auto bounds=e->ViewBounds();
            const auto a=path.front(), b=path.back();
            const auto axis=[&](float value,float view,float origin,UINT limit) {
                return UINT(std::clamp((value-view)/e->zoom-origin,0.0f,float(limit)));
            };
            const auto x=axis(std::min(a.x,b.x),e->offset.x,bounds.left,flattened.width);
            const auto y=axis(std::min(a.y,b.y),e->offset.y,bounds.top,flattened.height);
            const auto w=axis(std::max(a.x,b.x),e->offset.x,bounds.left,flattened.width)-x;
            const auto h=axis(std::max(a.y,b.y),e->offset.y,bounds.top,flattened.height)-y;
            if (!w || !h) return;
            Image crop{w,h,std::vector<BYTE>(size_t(w)*h*4)};
            for (UINT row=0;row<h;++row)
                memcpy(crop.pixels.data()+size_t(row)*w*4,
                    flattened.pixels.data()+(size_t(y+row)*flattened.width+x)*4,size_t(w)*4);
            CopyOcrCapture(hwnd,crop);
        } else {
            const bool marquee=e->selectionMode==MarqueeId;
            const bool contained=path.back().x>=path.front().x;
            for (auto& vertex : path) vertex=e->ToDocument(vertex);
            e->SelectArea(path,marquee,contained,GetKeyState(VK_CONTROL)<0);
            e->selectionMode=0;
        }
    };
    const auto setThrough = [&](bool enabled) {
        e->passThrough = enabled;
        auto style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        if (enabled) style |= WS_EX_TRANSPARENT | WS_EX_LAYERED;
        else {
            style &= ~WS_EX_TRANSPARENT;
            if (e->pinOpacity==255) style &= ~WS_EX_LAYERED;
        }
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style);
        if (style & WS_EX_LAYERED) SetLayeredWindowAttributes(hwnd, 0, BYTE(e->pinOpacity), LWA_ALPHA);
        if (enabled) SetTimer(hwnd, 1, 100, nullptr);
        else {
            KillTimer(hwnd, 1);
            RedrawWindow(hwnd,nullptr,nullptr,RDW_INVALIDATE|RDW_FRAME);
        }
    };
    try {
        switch (msg) {
        case WM_COMMAND: {
            const auto id = LOWORD(wp);
            if (id >= ToolBase && id < ToolBase + std::size(ToolNames)) {
                finish();
                e->selectionMode=0;
                e->tool = static_cast<Tool>(id - ToolBase);
                e->picked = SIZE_MAX;
                e->groupDraft.clear();
                e->vertex=-1;
                e->openGroup = GroupFor(e->tool);
                if (e->tool == ImageLayer) {
                    const auto path = PickLocalFile(hwnd, L"Images\0*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.tif;*.tiff;*.webp\0All files\0*.*\0\0");
                    e->tool = SelectTool;
                    if (!path.empty()) e->InsertLayer(DecodeLocalImage(path.c_str()));
                }
                auto menu = GetSubMenu(e->actions, 0);
                CheckMenuRadioItem(menu, ToolBase, ToolBase + static_cast<UINT>(std::size(ToolNames)) - 1,
                    ToolBase + e->tool, MF_BYCOMMAND);
            } else if (id==AddCaptureId) {
                finish();
                const bool visible=IsWindowVisible(hwnd)!=FALSE;
                if (visible) { ShowWindow(hwnd,SW_HIDE); DwmFlush(); }
                struct Restore { HWND window; bool show; ~Restore() { if (show) ShowWindow(window,SW_SHOW); } }
                    restore{hwnd,visible};
                Desktop desktop;
                desktop.Initialize();
                desktop.Freeze(200,true);
                const auto selection=Select(desktop,Action::Region,{});
                if (selection.action!=Action::None) {
                    const auto& options=Settings();
                    e->AddCapture(desktop.Screenshot(selection.area,options.downscaleHiDpi!=0,options.screenshotCursor!=0),
                        options.autoExpandCanvas!=0);
                    e->FitView(width,height);
                }
            } else if (id==CompareGifId) {
                finish();
                if (!e->Current().addedCapture) return 0;
                if (std::any_of(e->history.begin(),e->history.begin()+e->revision+1,[](const Document& doc) {
                    return std::any_of(doc.marks.begin(),doc.marks.end(),[](const Mark& mark){return IsRedaction(mark);});
                })) {
                    MessageBoxW(hwnd,L"Before/after GIFs use the original captures. Export a sanitized still for redacted artwork.",
                        L"Save comparison",MB_OK|MB_ICONINFORMATION);
                    return 0;
                }
                wchar_t path[32768]=L"WinShot comparison.gif";
                OPENFILENAMEW dialog{sizeof(dialog)};
                dialog.hwndOwner=hwnd;
                dialog.lpstrFile=path;
                dialog.nMaxFile=DWORD(std::size(path));
                dialog.lpstrFilter=L"Animated GIF\0*.gif\0\0";
                dialog.lpstrDefExt=L"gif";
                dialog.Flags=OFN_OVERWRITEPROMPT|OFN_NOCHANGEDIR|OFN_PATHMUSTEXIST;
                if (GetSaveFileNameW(&dialog)) {
                    e->SaveComparison(path);
                    RememberLocalFile(path);
                }
            } else if (id==EyedropperId) {
                finish();
                e->selectionMode=EyedropperId;
            } else if (id==PasteId) {
                finish();
                auto pixels=ReadClipboardImage(hwnd);
                if (!pixels.pixels.empty()) {
                    e->tool=SelectTool;
                    e->InsertLayer(std::move(pixels));
                } else if (auto text=ReadClipboardText(hwnd); !text.empty()) {
                    auto doc=e->Current();
                    auto mark=e->NewMark(Text,{Center(e->ContentBounds(doc))});
                    mark.text=std::move(text);
                    doc.marks.push_back(std::move(mark));
                    e->tool=SelectTool;
                    e->picked=doc.marks.size()-1;
                    e->Save(std::move(doc));
                }
            } else if (id==AddVertexId || id==RemoveVertexId || id==CloudIntensityId ||
                (id>=MarkAlphaBase && id<MarkAlphaBase+4)) {
                if (id>=MarkAlphaBase) e->markOpacity=(id-MarkAlphaBase+1)/4.f;
                if (e->EditableSelection()) {
                    auto doc=e->Current();
                    auto& mark=doc.marks[e->picked];
                    if (id>=MarkAlphaBase) mark.opacity=e->markOpacity;
                    else if (id==CloudIntensityId && mark.tool==Cloud) mark.radius=mark.radius>=32 ? 4 : mark.radius+4;
                    else if (IsPath(mark.tool) && e->vertex>=0 && size_t(e->vertex)<mark.points.size()) {
                        auto& points=mark.points;
                        const auto i=size_t(e->vertex);
                        const auto next=i+1<points.size() ? i+1 : (mark.tool==Polygon ? 0 : i-1);
                        if (id==AddVertexId) {
                            const auto inserted=Mid(points[i],points[next]);
                            e->vertex=int(std::min(i,next)+1);
                            if (!next && mark.tool==Polygon) e->vertex=int(points.size());
                            points.insert(points.begin()+e->vertex,inserted);
                        } else if (points.size()>(mark.tool==Polygon ? 3u : 2u)) {
                            points.erase(points.begin()+i);
                            e->vertex=-1;
                        }
                    }
                    e->Save(std::move(doc));
                }
            } else if ((id>=StrokePatternBase && id<StrokePatternBase+3) || id==FillBase || id==FillBase+1) {
                finish();
                const bool fill=id>=FillBase;
                if (fill) e->filled=id==FillBase+1;
                else e->pattern=id-StrokePatternBase;
                if (e->EditableSelection()) {
                    auto doc=e->Current();
                    auto& mark=doc.marks[e->picked];
                    if (fill && CanFill(mark.tool)) { mark.filled=e->filled; e->Save(std::move(doc)); }
                    if (!fill && CanPattern(mark.tool)) { mark.pattern=e->pattern; e->Save(std::move(doc)); }
                }
            } else if ((id >= ConcealModeBase && id < ConcealModeBase + std::size(ToolNames)) ||
                id == ConcealTextToggle) {
                if (id == ConcealTextToggle && e->picked == SIZE_MAX) e->pixelateText = !e->pixelateText;
                else if (e->EditableSelection()) {
                    auto doc = e->Current();
                    auto& mark = doc.marks[e->picked];
                    if (id == ConcealTextToggle) {
                        mark.textOnly = !mark.textOnly;
                        e->pixelateText = mark.textOnly;
                    } else {
                        mark.tool = Tool(id - ConcealModeBase);
                        mark.textOnly = mark.tool == Pixelate && e->pixelateText;
                        if (HasDegree(mark.tool)) mark.radius = std::clamp(mark.radius,mark.tool == Pixelate ? 2 : 1,64);
                        e->defaultRedaction = mark.tool;
                        if (IsRedaction(e->tool)) { e->tool = mark.tool; e->openGroup = EffectsGroup; }
                    }
                    e->Save(std::move(doc));
                } else if (e->picked == SIZE_MAX && id != ConcealTextToggle) selectTool(Tool(id - ConcealModeBase));
            } else if (id >= GroupBase && id < GroupBase + std::size(GroupTools)) {
                finish();
                const int group = int(id-GroupBase);
                if (group == SelectGroup) selectTool(SelectTool);
                else e->openGroup = e->openGroup == group ? -2 : group;
            } else if (id>=CropPresetBase && id<CropPresetBase+std::size(AspectValues)) {
                selectTool(Crop);
                e->cropAspect=AspectValues[id-CropPresetBase];
            } else if (id == TextSelectId || id == LassoId || id==MarqueeId) {
                selectTool(SelectTool);
                e->selectionMode=id;
            } else if (id == DoneId) {
                finish(); CopyImage(hwnd,e->Flatten(e->sanitizedExport)); DestroyWindow(hwnd); return 0;
            } else if (id == RotateId || id==FlipHId || id==FlipVId) {
                finish();
                e->TransformPage(id);
                e->FitView(width,height);
            } else if (id==ResizePageId) {
                finish();
                if (DialogBoxParamW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_RESIZE_IMAGE),hwnd,
                    ResizeDialog,reinterpret_cast<LPARAM>(e))==TRUE) e->FitView(width,height);
            } else if (id==GroupMarksId || id==UngroupMarksId) {
                finish();
                e->SetMarkGroup(id==GroupMarksId);
            } else if (id>=MarkLockId && id<=MarkFrontId) {
                finish();
                e->ChangeMark(id);
            } else if (id == FitId || id == FitWidthId || id == FitHeightId || id == ActualSizeId) {
                e->FitView(width,height,id);
            } else if (id == ZoomInId || id == ZoomOutId) {
                e->ZoomTo(e->zoom*(id==ZoomInId?1.15f:1/1.15f),{(width-RailWidth)/2,(height-FooterHeight+CanvasTop)/2});
            } else if (id == SnapId) {
                e->snapping = !e->snapping;
            } else if (id == FitMenuId) {
                popup({{FitId,L"Fit page"},{FitWidthId,L"Fit width"},{FitHeightId,L"Fit height"},{ActualSizeId,L"Actual size"}},
                    {LONG(width-RailWidth-100),LONG(height)-112});
            } else if (id == ZoomPercentId && HIWORD(wp)==0 && !e->zoomEntry) {
                const auto value=std::to_wstring(int(std::lround(e->zoom*100)));
                e->zoomEntry=CreateWindowExW(0,L"EDIT",value.c_str(),
                    WS_CHILD|WS_VISIBLE|ES_CENTER|ES_NUMBER|ES_AUTOHSCROLL,
                    int(width-RailWidth+4),int(height-170),40,22,hwnd,
                    reinterpret_cast<HMENU>(UINT_PTR(ZoomPercentId)),GetModuleHandleW(nullptr),nullptr);
                if (!e->zoomEntry) Check(HRESULT_FROM_WIN32(GetLastError()));
                e->zoomProc=reinterpret_cast<WNDPROC>(SetWindowLongPtrW(e->zoomEntry,GWLP_WNDPROC,
                    reinterpret_cast<LONG_PTR>(ZoomEntryProc)));
                SendMessageW(e->zoomEntry,WM_SETFONT,reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)),TRUE);
                SendMessageW(e->zoomEntry,EM_SETLIMITTEXT,4,0);
                SendMessageW(e->zoomEntry,EM_SETSEL,0,-1);
                SetFocus(e->zoomEntry);
            } else if (id == ZoomCommitId || id == ZoomCancelId ||
                (id == ZoomPercentId && HIWORD(wp)==EN_KILLFOCUS)) {
                if (e->zoomEntry) {
                    const auto entry=std::exchange(e->zoomEntry,nullptr);
                    if (id!=ZoomCancelId) {
                        wchar_t value[8]{};
                        GetWindowTextW(entry,value,int(std::size(value)));
                        if (const auto percent=_wtoi(value); percent>0)
                            e->ZoomTo(float(percent)/100,{(width-RailWidth)/2,(height-FooterHeight+CanvasTop)/2});
                    }
                    DestroyWindow(entry);
                }
            } else if (id == CopyId) { finish(); CopyImage(hwnd, e->Flatten(e->sanitizedExport)); }
            else if (id == UndoId || id == RedoId) e->StepRevision(id==RedoId,width,height);
            else if (id == PinId) { finish(); OpenEditor(e->Flatten(e->sanitizedExport), true); }
            else if (id == PreviewId) { finish(); QuickAccess(e->Flatten(e->sanitizedExport)); }
            else if (id == SaveId) { finish(); SaveFlatImage(hwnd, e->Flatten(e->sanitizedExport)); }
            else if (id == BackgroundId) { finish(); ComposeBackground(hwnd, *e); }
            else if (id == HistoryId) ShowHistory(hwnd);
            else if (id == LockId) e->locked = !e->locked;
            else if (id == ThroughId) setThrough(!e->passThrough);
            else if (id == OpacityId) {
                e->pinOpacity = e->pinOpacity <= 105 ? 255 : e->pinOpacity-38;
                auto style=GetWindowLongPtrW(hwnd,GWL_EXSTYLE);
                if (e->pinOpacity<255 || e->passThrough) style|=WS_EX_LAYERED;
                else style&=~WS_EX_LAYERED;
                SetWindowLongPtrW(hwnd,GWL_EXSTYLE,style);
                if (style&WS_EX_LAYERED) SetLayeredWindowAttributes(hwnd,0,BYTE(e->pinOpacity),LWA_ALPHA);
                RedrawWindow(hwnd,nullptr,nullptr,RDW_INVALIDATE|RDW_FRAME);
            }
            else if (id == ShortcutsId) {
                MessageBoxW(hwnd, L"Ctrl+C   Copy image\nCtrl+Z   Undo\nCtrl+Y or Ctrl+Shift+Z   Redo\n"
                    L"Ctrl+/   Show shortcuts\nDelete   Remove selection\nEsc   Cancel edit\n"
                    L"Enter or right-click   Finish polygon or polyline\nMouse wheel   Zoom",
                    L"Editor shortcuts", MB_OK);
            }
#ifdef WINSHOT_USE_RUST_CORE
            else if (id == WebpId) { finish(); SaveFlatImage(hwnd, e->Flatten(e->sanitizedExport), true); }
            else if (id == ProjectId) { finish(); SaveProject(hwnd, *e); }
            else if (id == QrId) { finish(); CopyQr(hwnd, e->Flatten(e->sanitizedExport)); }
#endif
            redraw();
            return 0;
        }
        case WM_MBUTTONDOWN:
        case WM_LBUTTONDOWN: {
            if (e->pinned) {
                if (!e->locked) { ReleaseCapture(); SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0); }
                return 0;
            }
            const auto screen = clientPoint();
            auto p = point();
            for (const auto& chip : e->Chips(width,height)) {
                if (!ui::Contains(chip.box,screen)) continue;
                if (chip.id == DragId) {
                    finish();
                    e->dragOut=true; e->previous=screen; SetCapture(hwnd);
                } else if (chip.id == MoreId) {
                    POINT at{LONG(chip.box.left),LONG(chip.box.bottom)};
                    ClientToScreen(hwnd,&at);
                    const auto group = e->openGroup >= 0 ? e->openGroup : GroupFor(e->tool);
                    const auto menu = CreatePopupMenu();
                    for (const auto item : GroupTools[group]) AppendMenuW(menu,MF_STRING,ToolBase+item,ToolNames[item]);
                    if (group == ImageGroup) AppendMenuW(menu,MF_STRING,BackgroundId,L"Add background");
                    const auto id = TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,at.x,at.y,0,hwnd,nullptr);
                    DestroyMenu(menu);
                    if (id) command(id);
                } else if (chip.enabled) command(chip.id);
                return 0;
            }
            if (screen.y < e->CanvasTopEdge() || screen.x >= width-RailWidth || screen.y >= height-FooterHeight) {
                if (e->Context() && screen.y >= ToolbarHeight && screen.y < ToolbarHeight+34) {
                    const auto activeTool = e->picked < e->Current().marks.size() ?
                        e->Current().marks[e->picked].tool : e->tool;
                    if (IsRedaction(activeTool)) {
                        if (screen.x >= 14 && screen.x < 154) {
                            popup({{ConcealModeBase+Blur,L"Soft Blur (visual effect)"}, {ConcealModeBase+BlurSecure,L"Mosaic and Blur"}, {ConcealModeBase+BlurText,L"Blur Text"},
                                {ConcealModeBase+Pixelate,L"Pixelate"}, {ConcealModeBase+Opaque,L"Blackout"},
                                {ConcealModeBase+EraseRegion,L"Erase"}, {ConcealModeBase+EraseText,L"Erase Text"}},
                                {14,LONG(ToolbarHeight+31)});
                        } else if (activeTool == Pixelate && screen.x >= 308 && screen.x < 408) {
                            command(ConcealTextToggle);
                        } else if (HasDegree(activeTool) && screen.x >= 168 && screen.x < 294 &&
                            (e->picked == SIZE_MAX || e->EditableSelection())) {
                            const int degree = e->EditableSelection() ? e->Current().marks[e->picked].radius : e->concealDegree;
                            auto next = degree;
                            if (screen.x < 196) {
                                auto it = std::lower_bound(ConcealDegrees.begin(), ConcealDegrees.end(), degree);
                                if (it != ConcealDegrees.begin()) next = *std::prev(it);
                            } else if (screen.x >= 266) {
                                auto it = std::upper_bound(ConcealDegrees.begin(), ConcealDegrees.end(), degree);
                                if (it != ConcealDegrees.end()) next = *it;
                            }
                            if (next != degree) {
                                e->concealDegree = next;
                                if (e->EditableSelection()) {
                                    auto doc = e->Current();
                                    doc.marks[e->picked].radius = next;
                                    e->Save(std::move(doc));
                                }
                            }
                        }
                        redraw();
                        return 0;
                    }
                    bool changed = false;
                    if (activeTool != Crop &&
                        screen.x >= 14 && screen.x < 14+std::size(Palette)*26) {
                        e->color = Palette[size_t(screen.x-14)/26];
                        changed = true;
                    } else if (screen.x >= 178) {
                        const auto property = size_t(screen.x-178)/90;
                        changed = e->PropertyVisible(activeTool,property);
                        if (changed) switch (property) {
                        case 0: e->stroke = e->stroke >= 14 ? 0 : e->stroke+2; break;
                        case 1: e->font = e->font >= 36 ? 12 : e->font+4; break;
                        case 2: e->radius = e->radius >= 32 ? 4 : e->radius+4; break;
                        case 3: e->head = (e->head+1)%3; break;
                        case 4: e->counter = e->counter==9 ? 1 : e->counter+1; break;
                        }
                    }
                    if (changed && e->EditableSelection()) {
                        auto next = e->Current();
                        auto& mark = next.marks[e->picked];
                        mark.color=e->color; mark.stroke=e->stroke; mark.font=e->font;
                        mark.radius=e->radius; mark.head=e->head;
                        if (mark.tool==Step || mark.tool==Letter) mark.step=e->counter;
                        e->Save(std::move(next));
                    }
                }
                redraw();
                return 0;
            }
            if (msg==WM_MBUTTONDOWN || e->spacePan || e->tool==Pan) {
                e->temporaryPan=true; e->previous=screen; SetCapture(hwnd);
                return 0;
            }
            if (e->selectionMode==EyedropperId) {
                const auto& source=e->Source(e->Current());
                e->selectionMode=0;
                if (p.x>=0 && p.y>=0 && p.x<source.width && p.y<source.height) {
                    const auto pixel=source.pixels.data()+4*(size_t(p.y)*source.width+size_t(p.x));
                    e->color=DWORD(pixel[2])<<16 | DWORD(pixel[1])<<8 | pixel[0];
                    if (e->EditableSelection() && !IsRedaction(e->Current().marks[e->picked])) {
                        auto doc=e->Current();
                        doc.marks[e->picked].color=e->color;
                        e->Save(std::move(doc));
                    }
                }
                redraw();
                return 0;
            }
            if (e->selectionMode) {
                e->selectionPath={screen,screen};
                SetCapture(hwnd);
                redraw();
                return 0;
            }
            if (e->snapping && GetKeyState(VK_MENU)>=0) {
                p.x=std::round(p.x/8)*8; p.y=std::round(p.y/8)*8;
            }
            if (IsPath(e->tool)) {
                if (!e->draft) e->draft = e->NewMark(e->tool, {p});
                else e->draft->points.push_back(p);
                redraw();
                return 0;
            }
            finish();
            if (e->tool==SelectTool && (wp&MK_CONTROL)) {
                e->Pick(p,true);
                redraw();
                return 0;
            }
            e->dragging = true;
            e->changed = false;
            e->handle = -1;
            e->previous = screen;
            SetCapture(hwnd);
            if (e->tool == SelectTool) {
                e->dragDocument = e->Current();
                auto& marks = e->dragDocument->marks;
                if (e->EditableSelection() && !e->SelectedGroup() && e->groupDraft.size()<=1) {
                    const auto& mark = marks[e->picked];
                    const auto closeTo = [&](D2D1_POINT_2F location) {
                        return std::hypot(location.x-p.x,location.y-p.y) <= 8 / e->zoom;
                    };
                    if (mark.tool == Arrow || mark.tool == Line) {
                        if (closeTo(mark.points.front())) e->handle = 9;
                        else if (closeTo(mark.points.back())) e->handle = 10;
                        else if (closeTo(mark.points.size() == 2 ? Mid(mark.points.front(),mark.points.back()) : mark.points[1]))
                            e->handle = 8;
                    } else if (IsPath(mark.tool)) {
                        for (size_t i=0;i<mark.points.size();++i) {
                            if (closeTo(mark.points[i])) { e->vertex=int(i); e->handle=20+e->vertex; break; }
                        }
                    } else if (mark.tool==Magnifier && closeTo(mark.sample.value_or(Center(mark.Bounds())))) {
                        e->handle=11;
                    } else if (mark.tool != Step && mark.tool != Letter && mark.tool != Text && mark.tool != Callout) {
                        const auto handles = MarkHandles(mark.Bounds());
                        for (size_t i = 0; i < handles.size(); ++i)
                            if (closeTo(handles[i])) { e->handle = int(i); break; }
                    }
                }
                if (e->handle<0) {
                    e->Pick(p,false); e->vertex=-1;
                    if (std::find(e->groupDraft.begin(),e->groupDraft.end(),e->picked)==e->groupDraft.end())
                        e->groupDraft.clear();
                }
                if (e->picked < marks.size()) {
                    const auto& m = marks[e->picked];
                    e->color = m.color; e->stroke = m.stroke; e->font = m.font;
                    e->radius = m.radius; e->head = m.head;
                    e->filled=m.filled; e->pattern=m.pattern; e->markOpacity=m.opacity;
                }
            } else if (e->tool == Eraser || e->tool == PartialEraser) {
                e->dragDocument = e->Current();
                e->previous = p;
                e->erased = EraseAt(*e->dragDocument, p, 12 / e->zoom, e->tool == PartialEraser);
            } else if (e->tool != Pan) {
                int nextStep = e->counter;
                if (e->tool == Step || e->tool == Letter)
                    for (const auto& mark : e->Current().marks)
                        if (mark.tool == e->tool) nextStep = std::max(nextStep, mark.step + 1);
                e->draft = e->NewMark(e->tool, {p,p}, nextStep);
            }
            redraw();
            return 0;
        }
        case WM_LBUTTONDBLCLK:
            if (e->tool == SelectTool && e->EditableSelection()) {
                const auto& mark = e->Current().marks[e->picked];
                if (mark.tool == Text || mark.tool == Callout) {
                    e->draft = mark;
                    e->editingText = e->picked;
                    redraw();
                    return 0;
                }
            }
            break;
        case WM_CTLCOLOREDIT: return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp),true));
        case WM_MOUSELEAVE: e->hover = 0; redraw(); return 0;
        case WM_MOUSEMOVE:
            if (!e->pinned) {
                const auto screen = clientPoint();
                if (!e->selectionPath.empty()) {
                    if (e->selectionMode!=LassoId) e->selectionPath.back()=screen;
                    else e->selectionPath.push_back(screen);
                    redraw(); return 0;
                }
                if (e->temporaryPan) {
                    e->offset.x += screen.x-e->previous.x;
                    e->offset.y += screen.y-e->previous.y;
                    e->previous=screen; redraw(); return 0;
                }
                if (e->dragOut) {
                    if (std::abs(screen.x-e->previous.x)>=GetSystemMetrics(SM_CXDRAG) ||
                        std::abs(screen.y-e->previous.y)>=GetSystemMetrics(SM_CYDRAG)) {
                        e->dragOut=false; ReleaseCapture();
                        SYSTEMTIME now{}; GetLocalTime(&now);
                        BeginPngDrag(e->Flatten(e->sanitizedExport),CaptureFilename(Settings().name,L"capture",L".png",now));
                    }
                    return 0;
                }
                UINT hit{};
                for (const auto& chip : e->Chips(width,height))
                    if (ui::Contains(chip.box,screen)) { hit=chip.id; break; }
                if (e->hover!=hit) { e->hover=hit; redraw(); }
                TRACKMOUSEEVENT tracking{sizeof(tracking),TME_LEAVE,hwnd,0};
                TrackMouseEvent(&tracking);
            }
            if (!e->dragging) break;
            if (e->tool == Pan || e->tool == SelectTool) {
                const auto p = clientPoint();
                const auto current=e->ToDocument(p), start=e->ToDocument(e->previous);
                const auto dx=current.x-start.x, dy=current.y-start.y;
                e->previous=p;
                if (e->dragDocument && e->EditableSelection()) {
                    auto& mark = e->dragDocument->marks[e->picked];
                    e->changed |= dx != 0 || dy != 0;
                    if (e->handle >= 0) ResizeMark(mark, e->history[e->revision].marks[e->picked], e->handle, point());
                    else e->MoveSelection(*e->dragDocument,dx,dy);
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
                else if ((e->tool==Rectangle || e->tool==Ellipse) && GetKeyState(VK_SHIFT)<0) {
                    const auto a=points.front();
                    const float side=std::max(std::abs(p.x-a.x),std::abs(p.y-a.y));
                    points.back()={a.x+std::copysign(side,p.x-a.x),a.y+std::copysign(side,p.y-a.y)};
                } else points.back() = p;
            }
            redraw();
            return 0;
        case WM_MBUTTONUP:
        case WM_LBUTTONUP:
            if (!e->selectionPath.empty()) {
                e->selectionPath.back()=clientPoint();
                stopSelection(); redraw(); return 0;
            }
            if (e->temporaryPan) { e->temporaryPan=false; ReleaseCapture(); return 0; }
            if (e->dragOut) { e->dragOut=false; ReleaseCapture(); return 0; }
            if (!e->dragging) break;
            e->dragging = false;
            if (GetCapture() == hwnd) ReleaseCapture();
            if (e->dragDocument) {
                auto doc = std::move(*e->dragDocument);
                e->dragDocument.reset();
                if (e->changed || e->erased) e->Save(std::move(doc));
                e->erased = false;
            }
            if (e->tool != Text && e->tool != Callout) finish();
            redraw();
            return 0;
        case WM_RBUTTONUP:
            if (e->pinned) {
                auto menu = CreatePopupMenu();
                AppendMenuW(menu, MF_STRING, OpacityId, L"Change opacity");
                AppendMenuW(menu, MF_STRING | (e->locked ? MF_CHECKED : 0), LockId, L"Lock position and zoom");
                AppendMenuW(menu, MF_STRING, ThroughId, L"Click through (hold Ctrl to restore)");
                POINT p{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
                ClientToScreen(hwnd, &p);
                const auto id = TrackPopupMenu(menu,TPM_RETURNCMD|TPM_RIGHTBUTTON,p.x,p.y,0,hwnd,nullptr);
                DestroyMenu(menu);
                if (id) command(id);
                return 0;
            }
            if (IsPath(e->tool) && e->draft) { finish(); redraw(); return 0; }
            if (e->actions) {
                POINT at{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
                ClientToScreen(hwnd,&at);
                const auto id = TrackPopupMenu(GetSubMenu(e->actions,1),TPM_RETURNCMD|TPM_RIGHTBUTTON,
                    at.x,at.y,0,hwnd,nullptr);
                if (id) command(id);
                return 0;
            }
            break;
        case WM_CAPTURECHANGED:
            if (!e->selectionPath.empty()) { e->selectionPath.clear(); redraw(); }
            e->temporaryPan=false;
            e->dragOut=false;
            if (e->dragging) {
                e->dragging = e->erased = false;
                e->draft.reset();
                e->editingText = SIZE_MAX;
                e->dragDocument.reset();
                redraw();
            }
            return 0;
        case WM_CHAR:
            if (e->draft && (e->draft->tool == Text || e->draft->tool == Callout)) {
                if (wp == VK_RETURN) finish();
                else if (wp == VK_BACK && !e->draft->text.empty()) e->draft->text.pop_back();
                else if (wp >= L' ' && e->draft->text.size() < 200) e->draft->text += wchar_t(wp);
                redraw();
                return 0;
            }
            break;
        case WM_KEYUP:
            if (wp==VK_SPACE) e->spacePan=false;
            break;
        case WM_KEYDOWN:
            if (wp==VK_SPACE && !(e->draft && (e->draft->tool==Text || e->draft->tool==Callout))) {
                e->spacePan=true; return 0;
            }
            if (wp == VK_ESCAPE) {
                e->draft.reset(); e->editingText = SIZE_MAX; e->dragDocument.reset(); e->selectionMode=0;
                e->dragging = e->erased = false; ReleaseCapture();
            }
            else if (wp == VK_RETURN && IsPath(e->tool)) finish();
            else if (GetKeyState(VK_CONTROL) < 0) {
                if (wp == 'Z') SendMessageW(hwnd, WM_COMMAND, GetKeyState(VK_SHIFT) < 0 ? RedoId : UndoId, 0);
                if (wp == 'Y') SendMessageW(hwnd, WM_COMMAND, RedoId, 0);
                if (wp == 'C') command(CopyId);
                if (wp == 'V') command(PasteId);
                if (wp == 'S') command(SaveId);
                if (wp == 'D') command(MarkDuplicateId);
                if (wp == 'G') command(GetKeyState(VK_SHIFT)<0 ? UngroupMarksId : GroupMarksId);
                if (wp >= '0' && wp <= '3') {
                    constexpr UINT fit[]{ActualSizeId,FitId,FitWidthId,FitHeightId};
                    command(fit[wp-'0']);
                }
                if (wp == VK_OEM_2) SendMessageW(hwnd, WM_COMMAND, ShortcutsId, 0);
            } else if (wp == VK_DELETE) command(MarkDeleteId);
            else if (e->tool==SelectTool && e->EditableSelection() && wp>=VK_LEFT && wp<=VK_DOWN) {
                const float step=GetKeyState(VK_SHIFT)<0 ? 10.f : 1.f;
                auto doc=e->Current();
                e->MoveSelection(doc,wp==VK_LEFT ? -step : wp==VK_RIGHT ? step : 0,
                    wp==VK_UP ? -step : wp==VK_DOWN ? step : 0);
                e->Save(std::move(doc));
            }
            else if (!e->draft) {
                const bool shift = GetKeyState(VK_SHIFT)<0;
                switch (wp) {
                case 'M': selectTool(shift ? Magnifier : Pan); break;
                case 'V': if (shift) command(TextSelectId); else selectTool(SelectTool); break;
                case 'P': selectTool(Pen); break;
                case 'H': selectTool(Highlighter); break;
                case 'E': selectTool(shift ? PartialEraser : Eraser); break;
                case 'R': selectTool(Rectangle); break;
                case 'O': selectTool(Ellipse); break;
                case 'G': selectTool(Polygon); break;
                case 'K': selectTool(Polyline); break;
                case 'L': selectTool(Line); break;
                case 'A': selectTool(Arrow); break;
                case 'C': selectTool(shift ? Crop : Step); break;
                case 'T': selectTool(Text); break;
                case 'Q': selectTool(Callout); break;
                case 'X': selectTool(e->defaultRedaction); break;
                case 'B': command(BackgroundId); break;
                case 'I': selectTool(ImageLayer); break;
                case 'S': if (shift) command(SnapId); break;
                }
            }
            redraw();
            return 0;
        case WM_MOUSEWHEEL: {
            if (e->locked || (!e->pinned && !(GET_KEYSTATE_WPARAM(wp)&MK_CONTROL))) return 0;
            POINT screen{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
            ScreenToClient(hwnd, &screen);
            const auto target=std::clamp(e->zoom*(GET_WHEEL_DELTA_WPARAM(wp)>0 ? 1.15f : 1.f/1.15f),.1f,10.f);
            e->ZoomTo(target,{float(screen.x),float(screen.y)});
            redraw();
            return 0;
        }
        case WM_TIMER:
            if (wp == ConcealTimer) {
                const auto& marks = e->Current().marks;
                if (std::none_of(marks.begin(),marks.end(),[](const Mark& mark) {
                    return TextOnly(mark) && mark.words && mark.words->status.load() == 0;
                })) {
                    KillTimer(hwnd, ConcealTimer);
                    redraw();
                }
                return 0;
            }
            if (e->passThrough && GetAsyncKeyState(VK_CONTROL) < 0) setThrough(false);
            return 0;
        case WM_NCHITTEST:
            if (e->passThrough) return HTTRANSPARENT;
            if (e->locked) return HTCLIENT;
            break;
        case WM_SIZE:
            if (e->zoomEntry) MoveWindow(e->zoomEntry,int(width-RailWidth+4),int(height-170),40,22,TRUE);
            if (e->swap && wp != SIZE_MINIMIZED) Check(e->swap->ResizeBuffers(0, 0, 0, DXGI_FORMAT_UNKNOWN, 0));
            return 0;
        case WM_GETMINMAXINFO:
            if (!e->pinned) {
                auto minmax = reinterpret_cast<MINMAXINFO*>(lp);
                minmax->ptMinTrackSize = {980,520};
                return 0;
            }
            break;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            const auto dc = BeginPaint(hwnd, &paint);
            if (e->pinned) {
                FillRect(dc,&paint.rcPaint,static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
                BITMAPINFO bitmap{};
                bitmap.bmiHeader = {sizeof(BITMAPINFOHEADER),LONG(e->image.width),-LONG(e->image.height),1,32,BI_RGB};
                SetStretchBltMode(dc,HALFTONE);
                StretchDIBits(dc,int(e->offset.x),int(e->offset.y),int(e->image.width*e->zoom),
                    int(e->image.height*e->zoom),0,0,e->image.width,e->image.height,e->image.pixels.data(),&bitmap,
                    DIB_RGB_COLORS,SRCCOPY);
            }
            EndPaint(hwnd, &paint);
            if (!e->pinned) e->Paint();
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

Editor* OpenEditor(Image image, bool pin, bool show, bool topmost) {
    const auto instance = GetModuleHandleW(nullptr);
    const WNDCLASSW cls{CS_DBLCLKS, EditorProc, 0, 0, instance, nullptr, LoadCursorW(nullptr, IDC_ARROW), nullptr, nullptr, EditorClass};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    auto e = std::make_unique<Editor>(std::move(image));
    e->pinned = pin;
    if (!pin) e->Preferences(Settings());
    if (!pin) e->Device();
    HMENU menu{};
    if (!pin) {
        menu = CreateMenu();
        auto tools = CreatePopupMenu(), edit = CreatePopupMenu();
        for (UINT i = 0; i < std::size(ToolNames); ++i) AppendMenuW(tools, MF_STRING, ToolBase + i, ToolNames[i]);
        CheckMenuRadioItem(tools, ToolBase, ToolBase + static_cast<UINT>(std::size(ToolNames)) - 1, ToolBase + Pen, MF_BYCOMMAND);
        AppendMenuW(edit, MF_STRING, CopyId, L"Copy image\tCtrl+C");
        AppendMenuW(edit, MF_STRING, PasteId, L"Paste image or text\tCtrl+V");
        AppendMenuW(edit, MF_STRING, MarqueeId, L"Select with marquee");
        AppendMenuW(edit, MF_STRING, LassoId, L"Select with lasso");
        AppendMenuW(edit, MF_STRING, EyedropperId, L"Sample source color");
        AppendMenuW(edit, MF_STRING, AddCaptureId, L"Add region capture...");
        AppendMenuW(edit, MF_STRING, CompareGifId, L"Save before/after GIF...");
        AppendMenuW(edit, MF_STRING, UndoId, L"Undo\tCtrl+Z");
        AppendMenuW(edit, MF_STRING, RedoId, L"Redo\tCtrl+Y");
        AppendMenuW(edit, MF_STRING, PinId, L"Pin image");
        AppendMenuW(edit, MF_STRING, PreviewId, L"Quick Access");
        AppendMenuW(edit, MF_STRING, SaveId, L"Save flattened PNG...");
        AppendMenuW(edit, MF_STRING, BackgroundId, L"Background...");
        AppendMenuW(edit, MF_STRING, FlipHId, L"Flip horizontally");
        AppendMenuW(edit, MF_STRING, FlipVId, L"Flip vertically");
        AppendMenuW(edit, MF_STRING, ResizePageId, L"Resize image...");
        const auto crops=CreatePopupMenu();
        constexpr PCWSTR cropLabels[]{L"Freeform",L"Square",L"4:3",L"16:9",L"9:16"};
        for (UINT i=0;i<std::size(cropLabels);++i) AppendMenuW(crops,MF_STRING,CropPresetBase+i,cropLabels[i]);
        AppendMenuW(edit,MF_POPUP,reinterpret_cast<UINT_PTR>(crops),L"Crop aspect");
        const auto marks=CreatePopupMenu();
        AppendMenuW(marks,MF_STRING,GroupMarksId,L"Group Ctrl-clicked marks");
        AppendMenuW(marks,MF_STRING,UngroupMarksId,L"Ungroup");
        AppendMenuW(marks,MF_STRING,MarkLockId,L"Lock or unlock");
        AppendMenuW(marks,MF_STRING,MarkDuplicateId,L"Duplicate");
        AppendMenuW(marks,MF_STRING,MarkDeleteId,L"Delete");
        AppendMenuW(marks,MF_STRING,AddVertexId,L"Insert vertex");
        AppendMenuW(marks,MF_STRING,RemoveVertexId,L"Remove vertex");
        AppendMenuW(marks,MF_STRING,CloudIntensityId,L"Change cloud bump size");
        AppendMenuW(marks,MF_STRING,MarkBackwardId,L"Send backward");
        AppendMenuW(marks,MF_STRING,MarkBackId,L"Send to back");
        AppendMenuW(marks,MF_STRING,MarkForwardId,L"Bring forward");
        AppendMenuW(marks,MF_STRING,MarkFrontId,L"Bring to front");
        AppendMenuW(edit,MF_POPUP,reinterpret_cast<UINT_PTR>(marks),L"Selected mark");
        const auto styles=CreatePopupMenu();
        AppendMenuW(styles,MF_STRING,StrokePatternBase,L"Solid stroke");
        AppendMenuW(styles,MF_STRING,StrokePatternBase+1,L"Dashed stroke");
        AppendMenuW(styles,MF_STRING,StrokePatternBase+2,L"Dotted stroke");
        AppendMenuW(styles,MF_SEPARATOR,0,nullptr);
        AppendMenuW(styles,MF_STRING,FillBase,L"No shape fill");
        AppendMenuW(styles,MF_STRING,FillBase+1,L"Solid shape fill");
        AppendMenuW(styles,MF_SEPARATOR,0,nullptr);
        for (UINT i=0;i<4;++i) {
            const auto label=L"Opacity "+std::to_wstring((i+1)*25)+L"%";
            AppendMenuW(styles,MF_STRING,MarkAlphaBase+i,label.c_str());
        }
        AppendMenuW(edit,MF_POPUP,reinterpret_cast<UINT_PTR>(styles),L"Line and shape style");
        AppendMenuW(edit, MF_STRING, HistoryId, L"History...");
        AppendMenuW(edit, MF_STRING, ShortcutsId, L"Shortcuts\tCtrl+/");
#ifdef WINSHOT_USE_RUST_CORE
        AppendMenuW(edit, MF_STRING, ProjectId, L"Save editable project...");
        AppendMenuW(edit, MF_STRING, WebpId, L"Save flattened WebP...");
        AppendMenuW(edit, MF_STRING, QrId, L"Copy QR text");
#endif
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(tools), L"Tools");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(edit), L"Image");
    }
    const int w = std::clamp(int(e->image.width) + 30, pin ? 300 : 980, pin ? 620 : 1303);
    const int h = std::clamp(int(e->image.height) + 65, pin ? 240 : 520, pin ? 520 : 850);
    const DWORD style=(pin ? WS_EX_TOOLWINDOW : 0)|((pin || topmost) ? WS_EX_TOPMOST : 0);
    auto window = CreateWindowExW(style, EditorClass,
        pin ? L"Pinned capture" : L"WinShot X Editor", WS_OVERLAPPEDWINDOW|WS_CLIPCHILDREN,
        CW_USEDEFAULT, CW_USEDEFAULT, w, h, nullptr, nullptr, instance, nullptr);
    if (!window) {
        if (menu) DestroyMenu(menu);
        Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    SetAppWindowIcons(window);
    e->window = window;
    ui::DarkTitle(window);
    try { if (!pin) e->WindowSurface(); }
    catch (...) { DestroyWindow(window); throw; }
    RECT client{};
    GetClientRect(window, &client);
    e->actions = menu;
    if (!pin) e->FitView(float(client.right),float(client.bottom));
    auto result = e.release();
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(result));
    if (show && pin) {
        if (!SetWindowPos(window,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE|SWP_SHOWWINDOW)) {
            const auto error=GetLastError();
            DestroyWindow(window);
            Check(HRESULT_FROM_WIN32(error ? error : ERROR_INVALID_STATE));
        }
    } else if (show) ShowWindow(window,SW_SHOW);
    return result;
}
}
void ApplyEditorTopmost(bool enabled) {
    EnumThreadWindows(GetCurrentThreadId(),[](HWND window,LPARAM value)->BOOL {
        wchar_t name[64]{};
        GetClassNameW(window,name,int(std::size(name)));
        if (wcscmp(name,EditorClass)) return TRUE;
        const auto editor=reinterpret_cast<Editor*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        if (editor && !editor->pinned)
            SetWindowPos(window,value ? HWND_TOPMOST : HWND_NOTOPMOST,0,0,0,0,
                SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE|SWP_NOOWNERZORDER);
        return TRUE;
    },LPARAM(enabled));
}
void Edit(Image image) { OpenEditor(std::move(image),false,true,Settings().editorTopmost!=0); }
void Pin(Image image) { OpenEditor(std::move(image), true); }
static std::vector<HWND> PinWindows() {
    std::vector<HWND> windows;
    EnumThreadWindows(GetCurrentThreadId(), [](HWND window, LPARAM argument)->BOOL {
        wchar_t name[64]{};
        if (!GetClassNameW(window,name,int(std::size(name))) || wcscmp(name,EditorClass)) return TRUE;
        const auto editor=reinterpret_cast<const Editor*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        if (editor && editor->pinned) reinterpret_cast<std::vector<HWND>*>(argument)->push_back(window);
        return TRUE;
    },reinterpret_cast<LPARAM>(&windows));
    return windows;
}
void TogglePins() {
    const auto windows=PinWindows();
    const bool visible=std::any_of(windows.begin(),windows.end(),[](HWND window) { return IsWindowVisible(window); });
    for (const auto window : windows) ShowWindow(window,visible ? SW_HIDE : SW_SHOWNOACTIVATE);
}
void ClosePins() {
    for (const auto window : PinWindows()) DestroyWindow(window);
}
void TestPinnedImage(const Image& image) {
    const auto windows=PinWindows();
    struct Cleanup { ~Cleanup() { ClosePins(); } } cleanup;
    if (windows.size()!=1 || !IsWindowVisible(windows.front()) ||
        !(GetWindowLongPtrW(windows.front(),GWL_EXSTYLE)&WS_EX_TOPMOST)) Check(E_FAIL);
    const auto editor=reinterpret_cast<const Editor*>(GetWindowLongPtrW(windows.front(),GWLP_USERDATA));
    if (editor->image.width!=image.width || editor->image.height!=image.height ||
        editor->image.pixels!=image.pixels) Check(E_FAIL);
}
void TestPinVisibility() {
    const Image image{2,1,{3,10,20,255,4,12,25,255}};
    struct Cleanup { ~Cleanup() { ClosePins(); } } cleanup;
    const auto a=OpenEditor(image,true,true)->window;
    const auto b=OpenEditor(image,true,true)->window;
    if (!IsWindowVisible(a) || !IsWindowVisible(b)) Check(HRESULT_FROM_WIN32(ERROR_INVALID_STATE));
    TogglePins();
    if (IsWindowVisible(a) || IsWindowVisible(b) || !IsWindow(a) || !IsWindow(b))
        Check(HRESULT_FROM_WIN32(ERROR_INVALID_WINDOW_HANDLE));
    TogglePins();
    if (!IsWindowVisible(a) || !IsWindowVisible(b)) Check(HRESULT_FROM_WIN32(ERROR_NOT_READY));
    ClosePins();
    if (IsWindow(a) || IsWindow(b) || !PinWindows().empty()) Check(HRESULT_FROM_WIN32(ERROR_BUSY));
}
HWND PinScreenshot(const Image& image,bool enabled,bool show) {
    return enabled ? OpenEditor(image,true,show)->window : nullptr;
}
void TestScreenshotPin(PCWSTR base) {
    const auto path=std::wstring(base)+L".pin.ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    const Image image{2,1,{3,10,20,255,4,12,25,255}};
    auto settings=DefaultSettings();
    for (const auto enabled : {0u,1u}) {
        settings.screenshotPin=enabled;
        WriteSettingsFile(path,settings);
        const auto reopened=ReadSettingsFile(path);
        const auto window=PinScreenshot(image,reopened.screenshotPin!=0,false);
        struct Close { HWND value; ~Close() { if (value) DestroyWindow(value); } } close{window};
        if (bool(window)!=bool(enabled) || reopened.screenshotPin!=enabled) Check(E_FAIL);
        if (!window) continue;
        const auto pin=reinterpret_cast<Editor*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        if (!(GetWindowLongPtrW(window,GWL_EXSTYLE)&WS_EX_TOPMOST) || !pin || !pin->pinned ||
            pin->image.pixels!=image.pixels) Check(E_FAIL);
    }
}
HWND OpenImageFile(const wchar_t* path, bool show) {
#ifdef WINSHOT_USE_RUST_CORE
    const std::wstring_view value(path);
    if (value.size() >= 8 && !_wcsicmp(path+value.size()-8,L".winshot")) {
        Handle file(CreateFileW(path,GENERIC_READ,FILE_SHARE_READ,nullptr,OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr));
        LARGE_INTEGER length{};
        if (!file || !GetFileSizeEx(file.value,&length) || length.QuadPart < 1 || length.QuadPart > 256*1024*1024)
            Check(E_INVALIDARG);
        std::vector<BYTE> bytes(static_cast<size_t>(length.QuadPart));
        DWORD got{};
        if (!ReadFile(file.value,bytes.data(),DWORD(bytes.size()),&got,nullptr) || got != bytes.size()) Check(E_FAIL);
        Project project;
        if (winshot_project_load(bytes.data(),bytes.size(),&project.value) != WINSHOT_OK) Check(E_FAIL);
        auto editor = OpenEditor(ProjectImage(project,-1),false,show,Settings().editorTopmost!=0);
        try { LoadProject(*editor,project); }
        catch (...) { DestroyWindow(editor->window); throw; }
        editor->history.erase(editor->history.begin());
        editor->revision = 0;
        InvalidateRect(editor->window,nullptr,FALSE);
        return editor->window;
    }
#endif
    return OpenEditor(DecodeLocalImage(path),false,show,Settings().editorTopmost!=0)->window;
}
void TestEditorOpenFile(PCWSTR base) {
    const Image input{16,10,std::vector<BYTE>(16*10*4,255)};
    const auto verify=[&](std::wstring path, const std::vector<BYTE>& encoded, bool valid) {
        struct Cleanup { const wchar_t* path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
        WriteLocalFile(path.c_str(),encoded.data(),encoded.size());
        HWND window{};
        try { window=OpenImageFile(path.c_str(),false); }
        catch (HRESULT error) {
            if (!valid && (error==WINCODEC_ERR_COMPONENTNOTFOUND || error==WINCODEC_ERR_BADIMAGE ||
                error==WINCODEC_ERR_UNKNOWNIMAGEFORMAT)) return;
            throw;
        }
        struct Close { HWND window; ~Close() { if (window) DestroyWindow(window); } } close{window};
        const auto editor=reinterpret_cast<Editor*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        if (!valid || !editor || editor->image.width!=input.width || editor->image.height!=input.height ||
            editor->image.pixels!=input.pixels) Check(E_FAIL);
    };
    verify(std::wstring(base)+L".open.png",EncodePng(input),true);
    verify(std::wstring(base)+L".open.jpg",EncodeJpeg(input),true);
    verify(std::wstring(base)+L".open.invalid",{0,1,2,3},false);
}
int RunFileEditor(const wchar_t* path) {
    try {
        if (EditMediaFile(path, true)) return 0;
        const auto window = OpenImageFile(path);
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

void TestMarkCommands(unsigned control) {
    Editor editor({1,1,{0,0,0,255}});
    Document document;
    document.marks={{Rectangle,{{1,2},{8,9}},L"",1},{Pen,{{40,60},{50,70}},L"",2},{Opaque,{{2,4},{5,7}},L"",3}};
    editor.Save(std::move(document));
    editor.picked=1;
    const auto order=[&](int a,int b,int c) {
        const auto& marks=editor.Current().marks;
        if (marks.size()!=3 || marks[0].step!=a || marks[1].step!=b || marks[2].step!=c) Check(E_FAIL);
    };
    if (control==52) {
        const auto firstColor=editor.Current().marks[0].color;
        editor.ToggleGroupMember(0);
        editor.ToggleGroupMember(2);
        editor.SetMarkGroup(true);
        order(1,2,3);
        const auto group=editor.SelectedGroup();
        if (!group || editor.Current().marks[0].group!=group || editor.Current().marks[1].group) Check(E_FAIL);
        editor.picked=0;
        auto moved=editor.Current();
        editor.MoveSelection(moved,4,8);
        if (moved.marks[0].points[0].x!=5 || moved.marks[2].points[0].y!=12 || moved.marks[1].points[0].x!=40)
            Check(E_FAIL);
        editor.Save(std::move(moved));
        editor.SetMarkGroup(false);
        order(1,2,3);
        if (editor.Current().marks[0].group || editor.Current().marks[2].group ||
            editor.Current().marks[0].color!=firstColor || editor.Current().marks[0].points[0].x!=5) Check(E_FAIL);
    } else if (control==54) {
        editor.ChangeMark(MarkForwardId); order(1,3,2);
        editor.ChangeMark(MarkBackwardId); order(1,2,3);
        editor.ChangeMark(MarkBackId); order(2,1,3);
        editor.ChangeMark(MarkFrontId); order(1,3,2);
    } else if (control==53) {
        editor.ChangeMark(MarkLockId);
        if (editor.EditableSelection() || !editor.Current().marks[1].locked) Check(E_FAIL);
        auto current=editor.Current();
        if (EraseAt(current,{40,60},.1f,false) || current.marks.size()!=3) Check(E_FAIL);
        editor.ChangeMark(MarkDeleteId); order(1,2,3);
        editor.ChangeMark(MarkLockId);
        current=editor.Current();
        if (!editor.EditableSelection() || !EraseAt(current,{40,60},.1f,false)) Check(E_FAIL);
    } else {
        editor.ChangeMark(MarkDuplicateId);
        const auto& marks=editor.Current().marks;
        if (editor.picked!=2 || marks.size()!=4 || marks[1].points[0].x!=40 ||
            marks[2].points[0].x!=52 || marks[2].points[0].y!=72 || marks[2].color!=marks[1].color) Check(E_FAIL);
        editor.ChangeMark(MarkDeleteId); order(1,2,3);
        editor.picked=1;
        editor.ChangeMark(MarkLockId);
        editor.ChangeMark(MarkDuplicateId); order(1,2,3);
        editor.ChangeMark(MarkDeleteId); order(1,2,3);
    }
}
void TestEditorCrop(ID3D11Device* device) {
    Image pattern{8,6,std::vector<BYTE>(8*6*4,255)};
    for (UINT i=0;i<48;++i) pattern.pixels[i*4]=BYTE(i);
    Editor editor(std::move(pattern));
    editor.Device(device);
    if (editor.ApplyCrop({1,0,7,6},2,false)!=Editor::CropApplied) Check(E_FAIL);
    auto cropped=editor.Flatten();
    if (cropped.width!=6 || cropped.height!=2 || cropped.pixels[(6+5)*4]!=30) Check(E_FAIL);
    Editor artwork({64,48,std::vector<BYTE>(64*48*4,255)});
    artwork.Device(device);
    Document artworkDoc;
    artworkDoc.marks={{Opaque,{{10,10},{40,20}}}};
    artwork.Save(std::move(artworkDoc));
    if (artwork.ApplyCrop({15,0,40,25},0,false)!=Editor::CropNeedsFlattening ||
        artwork.Current().crop || artwork.Current().marks.size()!=1) Check(E_FAIL);
    if (artwork.ApplyCrop({15,0,40,25},0,true)!=Editor::CropApplied || !artwork.Current().marks.empty()) Check(E_FAIL);
    cropped=artwork.Flatten();
    if (cropped.width!=25 || cropped.height!=25 || cropped.pixels[(14*25)*4] || cropped.pixels[0]!=255) Check(E_FAIL);
    artwork.StepRevision(false,980,650);
    if (artwork.Current().marks.size()!=1 || artwork.Current().croppedSource) Check(E_FAIL);
}
void TestEditorResize(ID3D11Device* device) {
    Editor editor({64,48,std::vector<BYTE>(64*48*4,255)});
    editor.Device(device);
    Document doc;
    doc.crop=D2D1_RECT_F{0,0,64,48};
    doc.marks={{Opaque,{{10,12},{30,30}}}};
    editor.Save(std::move(doc));
    if (!editor.ResizePage(32,0,true)) Check(E_FAIL);
    auto pixels=editor.Flatten();
    if (pixels.width!=32 || pixels.height!=24) Check(E_FAIL);
    const auto bounds=editor.Current().marks[0].Bounds();
    const auto mark=editor.ViewTransform().TransformPoint({bounds.left,bounds.top});
    if (mark.x!=5 || mark.y!=6 || pixels.pixels[(6*32+5)*4]) Check(E_FAIL);
    if (!editor.ResizePage(32,48,false)) Check(E_FAIL);
    pixels=editor.Flatten();
    if (pixels.width!=32 || pixels.height!=48 || pixels.pixels[(29*32+14)*4] ||
        pixels.pixels[(29*32+15)*4]!=255 || editor.ResizePage(32768,48,false)) Check(E_FAIL);
    editor.StepRevision(false,980,650);
    if (editor.Flatten().height!=24) Check(E_FAIL);
}
void TestEditorFlip(ID3D11Device* device) {
    Image source{48,40,std::vector<BYTE>(48*40*4,255)};
    for (UINT y=0;y<source.height;++y) for (UINT x=0;x<source.width;++x)
        source.pixels[(size_t(y)*source.width+x)*4]=BYTE(x*3+y*2);
    Editor editor(std::move(source));
    editor.Device(device);
    Document document;
    document.marks={{Opaque,{{13,14},{22,21}}}};
    editor.Save(std::move(document));
    editor.TransformPage(RotateId);
    const auto baseline=editor.Flatten();
    editor.TransformPage(FlipHId);
    for (bool vertical : {false,true}) {
        if (vertical) editor.TransformPage(FlipVId);
        const auto result=editor.Flatten();
        if (result.width!=baseline.width || result.height!=baseline.height) Check(E_FAIL);
        for (UINT y=0;y<result.height;++y) for (UINT x=0;x<result.width;++x)
            if (memcmp(result.pixels.data()+(size_t(y)*result.width+x)*4,
                baseline.pixels.data()+(size_t(vertical ? result.height-1-y : y)*result.width+result.width-1-x)*4,4)) Check(E_FAIL);
        const auto mark=editor.Current().marks.front().points.front();
        const auto shown=editor.ViewTransform().TransformPoint(mark);
        const auto restored=editor.ToDocument({shown.x+editor.offset.x,shown.y+editor.offset.y});
        if (std::hypot(restored.x-mark.x,restored.y-mark.y)>.01f) Check(E_FAIL);
    }
}

void TestEditorTopmost(PCWSTR base) {
    const auto path=std::wstring(base)+L".editor.ini";
    struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
    auto settings=DefaultSettings();
    for (const auto enabled : {1u,0u}) {
        settings.editorTopmost=enabled;
        WriteSettingsFile(path,settings);
        const auto reopened=ReadSettingsFile(path);
        const auto editor=OpenEditor({16,12,std::vector<BYTE>(16*12*4,255)},false,false,reopened.editorTopmost!=0);
        const auto styles=GetWindowLongPtrW(editor->window,GWL_EXSTYLE);
        DestroyWindow(editor->window);
        if (bool(styles&WS_EX_TOPMOST)!=bool(enabled) || reopened.editorTopmost!=enabled) Check(E_FAIL);
    }
}
Image OcrFixture(ID3D11Device* device,PCWSTR firstLine) {
    Image input{420, 168, std::vector<BYTE>(420 * 168 * 4, 255)};
    Editor editor(std::move(input));
    editor.Device(device);
    Document fixture;
    fixture.marks = {{Text, {{20,20},{400,68}}, firstLine, 0, {}, 0, 0, 28},
        {Text, {{20,92},{400,140}}, L"READ THE SECOND LINE", 0, {}, 0, 0, 28}};
    editor.Save(std::move(fixture));
    return editor.Flatten();
}
void TestOcr(ID3D11Device* device,PCWSTR base,unsigned control) {
    if (!CheckOcr()) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
    constexpr PCWSTR url=L"https://example.com";
    auto oriented=OcrFixture(device,control==99 ? url : L"WINSHOT NATIVE TEST");
    if (control) {
        const auto path=std::wstring(base)+L".ocr.ini";
        struct Delete { PCWSTR path; ~Delete() { DeleteFileW(path); } } remove{path.c_str()};
        auto settings=DefaultSettings();
        auto languages=OcrLanguages();
        if (languages.empty()) Check(E_FAIL);
        const auto english=std::find_if(languages.begin(),languages.end(),[](const auto& tag) { return tag.starts_with(L"en"); });
        settings.ocrLanguage=english==languages.end() ? languages.front() : *english;
        constexpr auto lines=L"WINSHOT NATIVE TEST\nREAD THE SECOND LINE";
        constexpr auto joined=L"WINSHOT NATIVE TEST READ THE SECOND LINE";
        if (control==99) {
            for (const auto enabled : {0u,1u}) {
                settings.ocrDetectLinks=enabled;
                WriteSettingsFile(path,settings);
                const auto reopened=ReadSettingsFile(path);
                if (reopened.ocrDetectLinks!=enabled) Check(E_FAIL);
                const auto text=Recognize(oriented,reopened.ocrLanguage);
                if (!text.starts_with(url)) Check(E_FAIL);
                TestOcrLinkMenu(text,reopened.ocrDetectLinks!=0,url);
            }
        } else if (control==39) {
            for (const auto join : {0u,1u}) {
                settings.ocrJoin=join;
                WriteSettingsFile(path,settings);
                const auto reopened=ReadSettingsFile(path);
                if (reopened.ocrJoin!=join || Recognize(oriented,reopened.ocrLanguage,reopened.ocrJoin!=0)!=
                    (join ? joined : lines)) Check(E_FAIL);
            }
        } else {
            WriteSettingsFile(path,settings);
            const auto chosen=ReadSettingsFile(path);
            if (chosen.ocrLanguage!=settings.ocrLanguage || Recognize(oriented,chosen.ocrLanguage)!=lines) Check(E_FAIL);
            settings.ocrLanguage.clear();
            WriteSettingsFile(path,settings);
            const auto automatic=ReadSettingsFile(path);
            if (!automatic.ocrLanguage.empty() || Recognize(oriented,automatic.ocrLanguage)!=lines) Check(E_FAIL);
            if (control==2) {
                try { Recognize(oriented,L"qaa"); }
                catch (HRESULT hr) {
                    if (hr==HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) return;
                    throw;
                }
                Check(E_FAIL);
            }
        }
        return;
    }
    for (unsigned turn = 0; turn < 4; ++turn) {
        if (Recognize(oriented) != L"WINSHOT NATIVE TEST\nREAD THE SECOND LINE")
            Check(HRESULT_FROM_WIN32(ERROR_BAD_FORMAT+turn));
        if (turn == 3) break;
#ifdef WINSHOT_USE_RUST_CORE
        winshot_raster raster{};
        if (winshot_pixels_transform(CoreImage(oriented),{0,0,int(oriented.width),int(oriented.height)},
            0,0,1,0,&raster) != WINSHOT_OK) Check(E_FAIL);
        CoreBuffer rotated;
        rotated.value = raster.buffer;
        oriented = {raster.width,raster.height,{rotated.value.data,rotated.value.data+rotated.value.len}};
#else
        Image rotated{oriented.height,oriented.width,std::vector<BYTE>(oriented.pixels.size())};
        for (UINT y = 0; y < oriented.height; ++y) for (UINT x = 0; x < oriented.width; ++x)
            memcpy(rotated.pixels.data()+(size_t(x)*rotated.width+rotated.width-1-y)*4,
                oriented.pixels.data()+(size_t(y)*oriented.width+x)*4,4);
        oriented = std::move(rotated);
#endif
    }
}

void TestConceal(ID3D11Device* device, std::array<ConcealMetrics, 2>& text, std::array<unsigned, 4>& region) {
    const auto background = [](UINT width, UINT height, unsigned pattern) {
        Image image{width,height,std::vector<BYTE>(size_t(width)*height*4,255)};
        for (UINT y = 0; y < height; ++y) for (UINT x = 0; x < width; ++x) {
            const unsigned v = pattern == 1 ? 123 + x/4 : pattern == 2 ? 50 + (y/4%10)*19 :
                pattern == 3 ? 50 + (x/4%10)*19 : 210;
            auto pixel = image.pixels.data() + (size_t(y)*width+x)*4;
            pixel[0] = BYTE(v+7); pixel[1] = BYTE(v+3); pixel[2] = BYTE(v);
        }
        return image;
    };
    const auto diff = [](const Image& a, const Image& b, size_t pa, size_t pb) {
        unsigned max{};
        for (size_t c = 0; c < 3; ++c) max = std::max(max,unsigned(std::abs(a.pixels[pa+c]-b.pixels[pb+c])));
        return max;
    };
    for (unsigned pattern = 0; pattern < region.size(); ++pattern) {
        auto clean = background(100,100,pattern);
        Editor editor(clean);
        editor.Device(device);
        const RECT box{28,26,68,66};
        Blackout(editor.image,box);
        editor.source = editor.MakeBitmap(editor.image);
        Document doc;
        doc.marks = {{EraseRegion, {{28,26},{68,66}}}};
        editor.Save(std::move(doc));
        const auto flat = editor.Flatten();
        for (size_t i = 0; i < flat.pixels.size(); i += 4)
            region[pattern] = std::max(region[pattern],diff(clean,flat,i,i));
        if (region[pattern] > 1) Check(E_FAIL);
    }
    for (unsigned pattern = 0; pattern < text.size(); ++pattern) {
        auto clean = background(400,140,pattern);
        for (UINT y = 17; y <= 117; ++y) for (UINT x = 17; x <= 377; ++x)
            if (x == 17 || x == 377 || y == 17 || y == 117) {
                auto p = clean.pixels.data() + (size_t(y)*clean.width+x)*4;
                p[0] = 100; p[1] = 15; p[2] = 15;
            }
        Editor fixture(clean);
        fixture.Device(device);
        Document ink;
        ink.marks = {{Text, {{54,48},{355,98}}, L"PRIVATE NOTES", 0, {}, 0, 0, 28}};
        fixture.Save(std::move(ink));
        Editor editor(fixture.Flatten());
        editor.Device(device);
        Mark blur{BlurText,{{12,12},{384,124}}};
        blur.radius = 4;
        Document doc;
        doc.marks.push_back(blur);
        editor.Save(doc);
        // Wait for the same asynchronous OCR the editor uses, with a bounded deadline.
        const auto reading = editor.Current().marks.front().words;
        const auto deadline = GetTickCount64() + 15000;
        while (!reading->status.load() && GetTickCount64() < deadline) Sleep(10);
        auto& metric = text[pattern];
        if (reading->status.load() != 1) Check(E_FAIL);
        metric.words = unsigned(reading->boxes.size());
        if (metric.words != 2) Check(E_FAIL);
        const auto light = editor.Flatten();
        auto run = [&](Tool mode, int degree, bool textOnly = false) {
            auto next = editor.Current();
            next.marks.front().tool = mode;
            next.marks.front().radius = degree;
            next.marks.front().textOnly = textOnly;
            editor.Save(std::move(next));
            return editor.Flatten();
        };
        const auto strong = run(BlurText,64);
        const auto mosaic = run(Pixelate,16,true);
        const auto erased = run(EraseText,12);
        const auto sanitized = editor.Flatten(true);
        const auto boxes = ConcealMasks(editor.Current().marks.front(),editor.image);
        for (UINT y = 0; y < clean.height; ++y) for (UINT x = 0; x < clean.width; ++x) {
            const auto at = (size_t(y)*clean.width+x)*4;
            const auto word = std::find_if(boxes.begin(),boxes.end(),
                [&](const auto& box) { return PtInRect(&box, {LONG(x),LONG(y)}); });
            if (word == boxes.end()) {
                if (diff(editor.image,light,at,at) || diff(editor.image,strong,at,at) ||
                    diff(editor.image,mosaic,at,at) || diff(editor.image,erased,at,at) ||
                    diff(editor.image,sanitized,at,at) || diff(clean,editor.image,at,at)) Check(E_FAIL);
                ++metric.unchanged;
            } else {
                metric.blurred += diff(editor.image,strong,at,at) > 0;
                metric.pixelated += diff(editor.image,mosaic,at,at) > 0;
                metric.eraseError = std::max(metric.eraseError,diff(clean,erased,at,at));
                if (sanitized.pixels[at] || sanitized.pixels[at+1] ||
                    sanitized.pixels[at+2] || sanitized.pixels[at+3] != 255) Check(E_FAIL);
                if (LONG(x) > word->left) {
                    metric.lightEdges += diff(light,light,at-4,at);
                    metric.strongEdges += diff(strong,strong,at-4,at);
                }
            }
        }
        if (!metric.blurred || !metric.pixelated || metric.strongEdges >= metric.lightEdges || metric.eraseError > 1)
            Check(E_FAIL);
        editor.StepRevision(false,980,650);
        if (editor.Flatten().pixels != mosaic.pixels) Check(E_FAIL);
        editor.StepRevision(true,980,650);
        if (editor.Flatten().pixels != erased.pixels) Check(E_FAIL);
#ifdef WINSHOT_USE_RUST_CORE
        const auto bytes = ProjectBytes(editor);
        Project saved;
        if (winshot_project_load(bytes.data(),bytes.size(),&saved.value) != WINSHOT_OK) Check(E_FAIL);
        Editor reopened(ProjectImage(saved,-1));
        reopened.Device(device);
        LoadProject(reopened,saved);
        const auto& mark = reopened.Current().marks.front();
        if (mark.tool != EraseText || mark.words->boxes.size() != metric.words ||
            reopened.Flatten().pixels != erased.pixels) Check(E_FAIL);
#endif
    }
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

void TestEditorViewport(unsigned control) {
    for (const auto wide : {false,true}) {
        const auto w=wide ? 1200u : 200u,h=wide ? 160u : 950u;
        Image image{w,h,std::vector<BYTE>(size_t(w)*h*4,255)};
        for (UINT y=h/2-8;y<h/2+8;++y) for (UINT x=w/2-8;x<w/2+8;++x) {
            auto pixel=image.pixels.data()+(size_t(y)*w+x)*4;
            pixel[0]=30; pixel[1]=108; pixel[2]=243;
        }
        const auto editor=OpenEditor(std::move(image),false,false);
        const auto window=editor->window;
        struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{window};
        RECT client{};
        GetClientRect(window,&client);
        const auto pixels=[&] {
            return RenderPixels(editor->graphics,editor->device.Get(),UINT(client.right),UINT(client.bottom),
                [&] { editor->View(float(client.right),float(client.bottom)); });
        };
        const auto verifyMarker=[&](const Image& drawn,POINT p) {
            if (p.x<0 || p.y<0 || UINT(p.x)>=drawn.width || UINT(p.y)>=drawn.height) Check(E_FAIL);
            const auto pixel=drawn.pixels.data()+(size_t(p.y)*drawn.width+p.x)*4;
            if (pixel[2]<210 || pixel[1]>150 || pixel[0]>70) Check(E_FAIL);
        };
        const POINT center{(client.right-LONG(RailWidth))/2,
            (client.bottom-LONG(FooterHeight)+LONG(CanvasTop))/2};
        if (control==61) {
            const float horizontal=float(client.right-LONG(RailWidth)-32)/w;
            const float vertical=float(client.bottom-LONG(FooterHeight)-LONG(CanvasTop)-22)/h;
            const std::pair<UINT,float> modes[]{{ActualSizeId,1.0f},{FitId,std::min(horizontal,vertical)},
                {FitWidthId,horizontal},{FitHeightId,vertical}};
            for (const auto [id,scale] : modes) {
                SendMessageW(window,WM_COMMAND,id,0);
                if (abs(editor->zoom-scale)>.001f) Check(E_FAIL);
                verifyMarker(pixels(),center);
            }
        } else {
            const auto before=editor->ToDocument({float(center.x),float(center.y)});
            POINT point=center;
            ClientToScreen(window,&point);
            SendMessageW(window,WM_MOUSEWHEEL,MAKEWPARAM(MK_CONTROL,WHEEL_DELTA),MAKELPARAM(point.x,point.y));
            const auto after=editor->ToDocument({float(center.x),float(center.y)});
            if (std::hypot(after.x-before.x,after.y-before.y)>.002f) Check(E_FAIL);
            verifyMarker(pixels(),center);
            const POINT target{center.x+29,center.y+17};
            SendMessageW(window,WM_MBUTTONDOWN,MK_MBUTTON,MAKELPARAM(center.x,center.y));
            SendMessageW(window,WM_MOUSEMOVE,MK_MBUTTON,MAKELPARAM(target.x,target.y));
            SendMessageW(window,WM_MBUTTONUP,0,MAKELPARAM(target.x,target.y));
            verifyMarker(pixels(),target);
            if (editor->revision || !editor->Current().marks.empty()) Check(E_FAIL);
        }
    }
}
void TestDrawingPreference(PCWSTR base,unsigned control) {
    const auto path=std::wstring(base)+L".drawing.ini";
    auto options=DefaultSettings();
    const auto prior=Settings();
    struct Cleanup {
        PCWSTR path;
        NativeSettings prior;
        ~Cleanup() { Settings()=std::move(prior); DeleteFileW(path); }
    } cleanup{path.c_str(),prior};
    const auto pixel=[](const Image& image,unsigned x,unsigned y) {
        return image.pixels[(size_t(y)*image.width+x)*4+1];
    };
    for (unsigned setting=0;setting<(control==7 ? 3u : 2u);++setting) {
        if (control==3 || control==42) options.smoothPen=setting;
        if (control==43) options.inverseArrow=setting;
        WriteSettingsFile(path,options);
        Settings()=ReadSettingsFile(path);
        if (Settings().smoothPen!=options.smoothPen || Settings().inverseArrow!=options.inverseArrow) Check(E_FAIL);
        Image image{128,128,std::vector<BYTE>(128*128*4,255)};
        const auto editor=OpenEditor(std::move(image),false,false);
        struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
        editor->offset={240,230};
        editor->zoom=1;
        const auto command=[&](UINT id) { SendMessageW(close.window,WM_COMMAND,id,0); };
        const auto move=[&](UINT message,int x,int y) {
            SendMessageW(close.window,message,message==WM_LBUTTONUP ? 0 : MK_LBUTTON,MAKELPARAM(240+x,230+y));
        };
        const auto tool=control==43 ? Arrow : control==7 ? Line :
            control==11 ? Rectangle : control==12 ? Ellipse : Pen;
        command(ToolBase+tool);
        if (control==7) {
            command(StrokePatternBase+setting);
            editor->stroke=4;
            editor->color=0x0845EE;
        }
        if (control==11 || control==12) command(FillBase+setting);
        move(WM_LBUTTONDOWN,20,50);
        if (tool==Pen) {
            move(WM_MOUSEMOVE,20,50);
            move(WM_MOUSEMOVE,60,100);
        }
        move(WM_MOUSEMOVE,100,50+(CanFill(tool) ? 50 : 0));
        move(WM_LBUTTONUP,100,50+(CanFill(tool) ? 50 : 0));
        if (editor->Current().marks.size()!=1) Check(E_FAIL);
        if (control==12) {
            auto doc=editor->Current();
            const auto original=doc.marks.front();
            ResizeMark(doc.marks.front(),original,4,{84,114});
            editor->Save(std::move(doc));
        }
        const auto& mark=editor->Current().marks.front();
        const auto flat=editor->Flatten();
        if (tool==Line) {
            unsigned ink{}, gaps{};
            for (unsigned x=22;x<98;++x) {
                const auto p=flat.pixels.data()+(size_t(50)*flat.width+x)*4;
                if (p[0]>p[2]+100) ++ink;
                if (p[0]==255 && p[1]==255 && p[2]==255) ++gaps;
            }
            if (ink<12 || (gaps>10)!=bool(setting) || mark.pattern!=setting ||
                pixel(flat,60,44)<250 || pixel(flat,12,50)<250) Check(E_FAIL);
        } else if (CanFill(tool)) {
            const auto center=tool==Rectangle ? D2D1_POINT_2F{60,75} : D2D1_POINT_2F{52,82};
            if ((pixel(flat,UINT(center.x),UINT(center.y))<200)!=bool(setting) ||
                HitMark(mark,center,1)!=bool(setting) || pixel(flat,UINT(center.x),50)>170 ||
                (tool==Ellipse && pixel(flat,52,114)>190)) Check(E_FAIL);
        } else if (tool==Arrow) {
            if (mark.points.back().x!=(setting ? 20 : 100) ||
                (pixel(flat,90,55)<190)==bool(setting) ||
                (pixel(flat,30,55)<190)!=bool(setting)) Check(E_FAIL);
        } else if ((pixel(flat,60,98)<190)==bool(setting) || pixel(flat,24,55)>245) Check(E_FAIL);
    }
}
void TestRound11Editor(unsigned control) {
    Image source{140,128,std::vector<BYTE>(140*128*4,255)};
    if ((control>=26 && control<=28) || control==32 || control==109)
        for (UINT y=0;y<source.height;++y) for (UINT x=0;x<source.width;++x) {
            auto pixel=source.pixels.data()+4*(size_t(y)*source.width+x);
            pixel[0]=BYTE(x); pixel[1]=BYTE(y); pixel[2]=48;
        }
    const auto editor=OpenEditor(source,false,false,false);
    struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
    editor->offset={240,230};
    editor->zoom=1;
    const auto command=[&](UINT id) { SendMessageW(close.window,WM_COMMAND,id,0); };
    const auto mouse=[&](UINT message,int x,int y) {
        SendMessageW(close.window,message,message==WM_LBUTTONUP ? 0 : MK_LBUTTON,MAKELPARAM(240+x,230+y));
    };
    const auto click=[&](int x,int y){ mouse(WM_LBUTTONDOWN,x,y); mouse(WM_LBUTTONUP,x,y); };
    const auto drag=[&](int x,int y,int endX,int endY) {
        mouse(WM_LBUTTONDOWN,x,y); mouse(WM_MOUSEMOVE,endX,endY); mouse(WM_LBUTTONUP,endX,endY);
    };
    const auto pixel=[](const Image& image,unsigned x,unsigned y,unsigned channel=1) {
        if (x>=image.width || y>=image.height) Check(E_BOUNDS);
        return image.pixels[(size_t(y)*image.width+x)*4+channel];
    };
    const auto ink=[&](const Image& image,unsigned x,unsigned y) { return pixel(image,x,y)<180; };
    const auto current=[&]() -> const Mark& {
        if (editor->Current().marks.empty()) Check(E_FAIL);
        return editor->Current().marks.front();
    };
    const auto reload=[&] {
#ifdef WINSHOT_USE_RUST_CORE
        const auto bytes=ProjectBytes(*editor);
        Project project;
        if (winshot_project_load(bytes.data(),bytes.size(),&project.value)!=WINSHOT_OK) Check(E_FAIL);
        const auto before=editor->Flatten();
        LoadProject(*editor,project);
        const auto after=editor->Flatten();
        if (before.width!=after.width || before.height!=after.height || before.pixels!=after.pixels) Check(E_FAIL);
#endif
    };
    if (control==8 || control==10) {
        command(ToolBase+(control==8 ? Line : Arrow));
        drag(25,50,105,50);
        command(ToolBase+SelectTool);
        click(48,50);
        drag(65,50,65,80);
        if (current().points.size()!=3 || !ink(editor->Flatten(),65,80) || ink(editor->Flatten(),65,51)) Check(E_FAIL);
        reload();
        if (control==10) {
            editor->picked=0;
            drag(65,80,65,90);
            if (!ink(editor->Flatten(),65,90) || ink(editor->Flatten(),65,80)) Check(E_FAIL);
        } else {
            drag(65,80,65,51);
            if (current().points.size()!=2 || !ink(editor->Flatten(),65,50)) Check(E_FAIL);
        }
    } else if (control==13 || control==14) {
        command(ToolBase+(control==13 ? Polygon : Polyline));
        command(FillBase+1);
        click(25,30); click(100,30); click(100,90); click(25,90);
        SendMessageW(close.window,WM_KEYDOWN,VK_RETURN,0);
        auto image=editor->Flatten();
        if (ink(image,25,60)!=(control==13) || ink(image,56,56)!=(control==13) || !ink(image,100,60)) Check(E_FAIL);
        command(ToolBase+SelectTool);
        click(60,30);
        drag(25,30,25,20);
        command(AddVertexId);
        if (current().points.size()!=5 || !ink(editor->Flatten(),25,20)) Check(E_FAIL);
        command(RemoveVertexId);
        image=editor->Flatten();
        if (current().points.size()!=4 || ink(image,25,58)!=(control==13) || !ink(image,25,20)) Check(E_FAIL);
    } else if (control==16 || control==17) {
        command(ToolBase+Cloud);
        drag(30,30,104,85);
        const auto before=editor->Flatten();
        command(ToolBase+SelectTool);
        click(70,52);
        command(CloudIntensityId);
        const auto after=editor->Flatten();
        if (current().radius!=16 || before.pixels==after.pixels || ink(after,70,52)) Check(E_FAIL);
        reload();
        if (control==17) {
            command(ToolBase+Line);
            std::array<Image,3> patterns;
            for (unsigned i=0;i<patterns.size();++i) {
                command(StrokePatternBase+i);
                drag(30,102,105,102);
                patterns[i]=editor->Flatten();
                command(UndoId);
            }
            if (patterns[0].pixels==patterns[1].pixels || patterns[1].pixels==patterns[2].pixels ||
                !ink(patterns[0],60,102) || !ink(patterns[0],77,102)) Check(E_FAIL);
        }
    } else if (control==18) {
        command(ToolBase+Rectangle);
        drag(26,30,100,92);
        const auto before=editor->Flatten();
        command(ToolBase+SelectTool);
        click(60,30);
        command(MarkAlphaBase+1);
        SendMessageW(close.window,WM_LBUTTONDOWN,MK_LBUTTON,MAKELPARAM(202,66));
        const auto after=editor->Flatten();
        if (current().opacity!=.5f || current().stroke!=2) Check(E_INVALIDARG);
        if (pixel(before,60,30)>90 || pixel(after,60,30)<145 || pixel(after,60,30)>180) Check(E_BOUNDS);
        if (pixel(before,60,28)==pixel(after,60,28)) Check(E_UNEXPECTED);
        reload();
    } else if (control>=26 && control<=28) {
        const auto tool=control==26 ? Pixelate : control==27 ? BlurSecure : Blur;
        command(ToolBase+tool);
        drag(24,23,93,95);
        const auto before=editor->Flatten();
        const auto verifyOutside=[&](const Image& image,RECT rect) {
            if (image.width!=source.width || image.height!=source.height) Check(E_FAIL);
            for (UINT y=0;y<image.height;++y) for (UINT x=0;x<image.width;++x) {
                if (PtInRect(&rect,{LONG(x),LONG(y)})) continue;
                const auto i=(size_t(y)*image.width+x)*4;
                if (memcmp(image.pixels.data()+i,source.pixels.data()+i,4)) Check(E_FAIL);
            }
        };
        verifyOutside(before,{24,23,93,95});
        if (before.pixels==source.pixels || current().tool!=tool) Check(E_FAIL);
        const auto seed=current().seed;
        if (control==26) {
            command(ToolBase+SelectTool);
            click(50,60);
            drag(50,60,60,60);
            drag(103,95,118,104);
            const auto after=editor->Flatten();
            verifyOutside(after,{34,23,118,104});
            if (after.pixels==before.pixels || current().seed!=seed ||
                current().Bounds().right!=118 || current().Bounds().bottom!=104) Check(E_FAIL);
            reload();
            if (current().seed!=seed) Check(E_FAIL);
        } else if (control==27) {
            auto doc=editor->Current();
            doc.marks.front().tool=Blur;
            if (editor->Flatten(false,&doc).pixels==before.pixels) Check(E_FAIL);
            reload();
            if (current().tool!=BlurSecure) Check(E_FAIL);
        } else {
            const auto grid=editor->Flatten(true);
            if (pixel(grid,50,60)!=0 || pixel(before,50,60)==0 || !std::wstring_view(ToolNames[Blur]).ends_with(L"(visual effect)"))
                Check(E_FAIL);
        }
    } else if (control==32) {
        command(ToolBase+Magnifier);
        drag(40,40,80,80);
        command(ToolBase+SelectTool);
        click(46,55);
        drag(50,48,80,48);
        const auto moved=editor->Flatten();
        if (!current().sample || current().sample->x!=60 || current().Bounds().left!=70 ||
            abs(int(pixel(moved,90,60,0))-60)>1 || abs(int(pixel(moved,90,60))-60)>1) Check(E_FAIL);
        drag(60,60,35,35);
        const auto resampled=editor->Flatten();
        if (current().Bounds().left!=70 || abs(int(pixel(resampled,90,60,0))-35)>1 ||
            abs(int(pixel(resampled,90,60))-35)>1 || resampled.pixels==moved.pixels) Check(E_FAIL);
        reload();
    } else if (control==40 || control==41) {
        command(ToolBase+Rectangle);
        command(FillBase+1);
        drag(-18,-12,28,32);
        drag(120,110,154,142);
        const auto before=editor->Flatten();
        const auto bounds=editor->ContentBounds(editor->Current());
        if (bounds.left!=-36 || bounds.top!=-30 || bounds.right!=172 || bounds.bottom!=160 ||
            before.width!=208 || before.height!=190 || pixel(before,2,2)!=255 ||
            !ink(before,25,24) || !ink(before,175,157)) Check(E_FAIL);
        command(ToolBase+SelectTool);
        click(128,119); command(MarkDeleteId);
        if (editor->Flatten().width!=176) Check(E_FAIL);
        command(UndoId);
        if (editor->Flatten().pixels!=before.pixels) Check(E_FAIL);
        if (control==41) for (const auto zoom : {.75f,1.5f}) {
            editor->zoom=zoom;
            const auto footer=editor->PixelSize(editor->Current());
            const auto view=editor->ViewBounds();
            if (footer!=std::pair{before.width,before.height} ||
                view.right-view.left!=float(footer.first) || editor->Flatten().pixels!=before.pixels) Check(E_FAIL);
            const auto preview=RenderPixels(editor->graphics,editor->device.Get(),850,520,[&] { editor->View(850,520); });
            if (pixel(preview,unsigned(240-25*zoom),unsigned(230-25*zoom))!=255) Check(E_FAIL);
        }
    } else if (control==45 || control==46 || control==47 || control==49) {
        command(ToolBase+Rectangle);
        command(FillBase+1);
        drag(12,24,44,55); drag(36,43,64,74); drag(80,65,106,94);
        command(ToolBase+SelectTool);
        const auto original=editor->Flatten();
        if (control==45) {
            click(40,50);
            if (editor->picked!=1) Check(E_FAIL);
            editor->Pick({13,25},true);
            if (editor->groupDraft.size()!=2) Check(E_FAIL);
            editor->Pick({40,50},true);
            if (editor->groupDraft!=std::vector<size_t>{0} || editor->picked!=0) Check(E_FAIL);
        } else if (control==46) {
            command(MarqueeId); drag(10,18,48,64);
            if (editor->groupDraft!=std::vector<size_t>{0}) Check(E_FAIL);
            command(MarqueeId); drag(48,18,10,64);
            if (editor->groupDraft!=std::vector<size_t>{0,1}) Check(E_FAIL);
        } else if (control==47) {
            command(LassoId);
            mouse(WM_LBUTTONDOWN,7,18); mouse(WM_MOUSEMOVE,42,18); mouse(WM_MOUSEMOVE,42,45);
            mouse(WM_MOUSEMOVE,75,45); mouse(WM_MOUSEMOVE,65,84); mouse(WM_MOUSEMOVE,7,72);
            mouse(WM_LBUTTONUP,7,18);
            if (editor->groupDraft!=std::vector<size_t>{0,1}) Check(E_FAIL);
            const D2D1_POINT_2F extra[]{{76,63},{110,63},{110,105},{76,105}};
            editor->SelectArea(extra,false,false,true);
            if (editor->groupDraft!=std::vector<size_t>{0,1,2}) Check(E_FAIL);
        } else {
            click(24,34);
            drag(24,34,6,34);
            editor->zoom=.8f;
            SendMessageW(close.window,WM_KEYDOWN,VK_LEFT,0);
            const auto result=editor->Flatten();
            if (current().points.front().x!=-7 || result.width!=165 ||
                !ink(result,22,35) || ink(result,62,24)) Check(E_FAIL);
            return;
        }
        if (editor->Flatten().pixels!=original.pixels) Check(E_FAIL);
        const auto preview=RenderPixels(editor->graphics,editor->device.Get(),850,510,[&] { editor->View(850,510); });
        if (!ink(preview,272,270) || !ink(preview,336,310)) Check(E_FAIL);
    } else if (control==109) {
        command(ToolBase+Rectangle);
        command(FillBase+1);
        drag(55,55,101,97);
        command(ToolBase+SelectTool);
        click(70,70);
        command(EyedropperId);
        click(30,40);
        if (current().color!=0x30281e) Check(E_FAIL);
        const auto flat=editor->Flatten();
        if (pixel(flat,76,70,0)!=30 || pixel(flat,76,70)!=40 || pixel(flat,55,72,2)!=48) Check(E_FAIL);
        reload();
    }
}
void TestEditorPaste(HWND owner) {
    const auto editor=OpenEditor({100,100,std::vector<BYTE>(100*100*4,255)},false,false,false);
    struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
    auto doc=editor->Current();
    doc.marks={{Rectangle,{{20,20},{35,35}}}};
    editor->Save(std::move(doc));
    const Image fixture{2,2,{255,0,0,255,0,255,0,255,0,0,255,255,0,0,0,255}};
    CopyImage(owner,fixture);
    SendMessageW(close.window,WM_COMMAND,PasteId,0);
    const auto& image=editor->Current().marks.back();
    if (editor->Current().marks.size()!=2 || !image.layer || image.layer->pixels!=fixture.pixels) Check(E_FAIL);
    CopyText(owner,L"Editable clipboard text");
    SendMessageW(close.window,WM_COMMAND,PasteId,0);
    const auto& marks=editor->Current().marks;
    if (marks.size()!=3 || marks[0].tool!=Rectangle || marks[1].tool!=ImageLayer ||
        marks[2].text!=L"Editable clipboard text") Check(E_FAIL);
    SendMessageW(close.window,WM_COMMAND,UndoId,0);
    if (editor->Current().marks.size()!=2 || editor->Current().marks[1].layer->pixels!=fixture.pixels) Check(E_FAIL);
}
void TestEditorTopmostLive(PCWSTR base) {
    const auto path=std::wstring(base)+L".topmost-live.ini";
    struct Remove { PCWSTR path; ~Remove() { DeleteFileW(path); } } remove{path.c_str()};
    const Image image{20,20,std::vector<BYTE>(20*20*4,255)};
    const auto window=OpenEditor(image,false,false,false)->window;
    const auto pin=OpenEditor(image,true,false,false)->window;
    struct Close { HWND a,b; ~Close() { DestroyWindow(a); DestroyWindow(b); } } close{window,pin};
    const auto foreground=GetForegroundWindow();
    auto options=DefaultSettings();
    for (const auto enabled : {true,false}) {
        options.editorTopmost=enabled;
        WriteSettingsFile(path,options);
        const auto reopened=ReadSettingsFile(path);
        ApplyEditorTopmost(reopened.editorTopmost!=0);
        if (bool(reopened.editorTopmost)!=enabled || bool(GetWindowLongPtrW(window,GWL_EXSTYLE)&WS_EX_TOPMOST)!=enabled ||
            !(GetWindowLongPtrW(pin,GWL_EXSTYLE)&WS_EX_TOPMOST) || GetForegroundWindow()!=foreground)
            Check(E_FAIL);
    }
}

void TestAddCapture(ID3D11Device* device,PCWSTR base,bool gif) {
    Image source{32,20,std::vector<BYTE>(32*20*4,255)};
    Image fresh{20,32,std::vector<BYTE>(20*32*4,0)};
    for (size_t i=0;i<fresh.pixels.size();i+=4) { fresh.pixels[i]=255; fresh.pixels[i+3]=255; }
    const auto path=std::wstring(base)+(gif ? L".capture-pair.gif" : L".expand.ini");
    struct Remove { PCWSTR path; ~Remove() { DeleteFileW(path); } } remove{path.c_str()};
    Editor editor(source);
    editor.Device(device);
    if (gif) {
        editor.AddCapture(fresh,false);
        editor.SaveComparison(path.c_str());
        GifFile result(path.c_str());
        if (result.Count()!=2) Check(E_FAIL);
        for (UINT i=0;i<2;++i) {
            const auto frame=result.Frame(i);
            if (frame.width!=32 || frame.height!=32 || frame.pixels[1]!=(i==0 ? 255 : 0) ||
                frame.pixels[0]!=255 || result.Delay(i)!=50) Check(E_FAIL);
        }
        return;
    }
    auto prefs=DefaultSettings();
    for (unsigned expand=0;expand<2;++expand) {
        prefs.autoExpandCanvas=expand;
        WriteSettingsFile(path,prefs);
        const auto reopened=ReadSettingsFile(path);
        if (reopened.autoExpandCanvas!=expand) Check(E_FAIL);
        editor.AddCapture(fresh,reopened.autoExpandCanvas!=0);
        if (expand) {
            const auto combined=editor.Flatten();
            if (combined.width!=52 || combined.height!=32 || !editor.Current().marks.empty() ||
                combined.pixels[1]!=255 || combined.pixels[4*33+1]!=0) Check(E_FAIL);
        } else if (editor.Source(editor.Current()).pixels!=source.pixels || editor.Current().marks.size()!=1 ||
            editor.Current().marks.front().layer->pixels!=fresh.pixels) Check(E_FAIL);
        editor.StepRevision(false,980,550);
        if (editor.Flatten().pixels!=source.pixels) Check(E_FAIL);
    }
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

void TestEditorPixels(ID3D11Device* device, bool blackout) {
    const Image source{32,24,std::vector<BYTE>(32*24*4,255)};
    Editor editor(source);
    editor.Device(device);
    Document doc;
    doc.crop = D2D1::RectF(0,0,32,24);
    doc.marks = {{blackout ? Opaque : Spotlight, {{4,6},{15,17}}}};
    editor.Save(doc);
    const auto result = editor.Flatten();
    if (result.width != 32 || result.height != 24) Check(E_FAIL);
    for (UINT y = 0; y < result.height; ++y) for (UINT x = 0; x < result.width; ++x) {
        const bool inside = x>=4 && x<15 && y>=6 && y<17;
        const BYTE level = blackout ? (inside ? 0 : 255) : (inside ? 255 : 102);
        const BYTE expected[]{level,level,level,255};
        if (memcmp(result.pixels.data()+(size_t(y)*32+x)*4,expected,4)) Check(E_FAIL);
    }
}

void TestWholeInkErase(ID3D11Device* device) {
    Editor editor({64,48,std::vector<BYTE>(64*48*4,255)});
    editor.Device(device);
    Document doc;
    doc.crop = D2D1::RectF(0,0,64,48);
    doc.marks = {{Pen,{{5,13},{50,13}},L"",0,{},0x1639C0,6},
        {Pen,{{5,30},{50,30}},L"",0,{},0xB02017,4}};
    editor.Save(doc);
    const auto before = editor.Flatten();
    const BYTE blue[]{192,57,22,255}, red[]{23,32,176,255}, white[]{255,255,255,255};
    const auto different = [](const Image& image, UINT y, const BYTE* color) {
        return memcmp(image.pixels.data() + (size_t(y)*image.width+26)*4,color,4) != 0;
    };
    if (different(before,13,blue) || different(before,30,red)) Check(E_FAIL);
    if (!EraseAt(doc,{26,13},3,false) || doc.marks.size() != 1) Check(E_FAIL);
    editor.Save(std::move(doc));
    const auto erased = editor.Flatten();
    if (different(erased,13,white) || different(erased,30,red)) Check(E_FAIL);
    editor.StepRevision(false,980,520);
    if (editor.Flatten().pixels != before.pixels) Check(E_FAIL);
}

void TestPinLock() {
    const auto pin=OpenEditor({16,12,std::vector<BYTE>(16*12*4,255)},true,false);
    const auto window=pin->window;
    struct Close { HWND value; ~Close() { DestroyWindow(value); } } close{window};
    if (IsWindowVisible(window) || !(GetWindowLongPtrW(window,GWL_EXSTYLE)&WS_EX_TOPMOST)) Check(E_FAIL);
    RECT frame{};
    if (!GetWindowRect(window,&frame)) Check(E_FAIL);
    const auto point=MAKELPARAM(frame.left+1,(frame.top+frame.bottom)/2);
    const auto unlocked=SendMessageW(window,WM_NCHITTEST,0,point);
    const auto zoom=pin->zoom;
    SendMessageW(window,WM_COMMAND,LockId,0);
    if (!pin->locked || SendMessageW(window,WM_NCHITTEST,0,point)!=HTCLIENT) Check(E_FAIL);
    SendMessageW(window,WM_MOUSEWHEEL,MAKEWPARAM(0,WHEEL_DELTA),point);
    if (pin->zoom!=zoom) Check(E_FAIL);
    SendMessageW(window,WM_COMMAND,LockId,0);
    SendMessageW(window,WM_MOUSEWHEEL,MAKEWPARAM(0,WHEEL_DELTA),point);
    if (pin->locked || pin->zoom<=zoom || SendMessageW(window,WM_NCHITTEST,0,point)!=unlocked) Check(E_FAIL);
}

void TestArrowHeads(ID3D11Device* device) {
    Editor editor({80,48,std::vector<BYTE>(80*48*4,255)});
    editor.Device(device);
    Document doc;
    doc.crop=D2D1::RectF(0,0,80,48);
    doc.marks={{Arrow,{{12,24},{68,24}},L"",0,{},0x1234AF,4}};
    for (int heads=0;heads<=2;++heads) {
        doc.marks.front().head=heads;
        editor.Save(doc);
        const auto image=editor.Flatten();
        const auto pen=[&](UINT x,UINT y) {
            const auto* p=image.pixels.data()+(size_t(y)*image.width+x)*4;
            return p[0]==175 && p[1]==52 && p[2]==18 && p[3]==255;
        };
        if (!pen(40,22) || !pen(40,25) || pen(40,21) || pen(40,26) ||
            pen(8,24) || pen(71,24)) Check(E_FAIL);
        for (UINT y : {17u,31u})
            if (pen(56,y)!=(heads>=1) || pen(24,y)!=(heads==2)) Check(E_FAIL);
    }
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
void TestEditorHandles() {
    Mark arrow{Arrow, {{5,10},{85,10}}};
    Mark moved;
    ResizeMark(moved, arrow, 8, {40,35});
    if (moved.points.size() != 3 || moved.points[1].y != 35 || !HitMark(moved,{40,35},1) ||
        HitMark(moved,{60,12},1)) Check(E_FAIL);
    Mark rectangle{Rectangle, {{10,10},{30,40}}};
    ResizeMark(moved, rectangle, 4, {50,70});
    if (moved.Bounds().right != 50 || moved.Bounds().bottom != 70 || moved.Bounds().left != 10) Check(E_FAIL);
}
#ifdef WINSHOT_USE_RUST_CORE
void TestImportedLayer(ID3D11Device* device, PCWSTR base) {
    const Image pixels{2,2,{0,0,255,128, 0,255,0,255, 255,0,0,255, 0,0,0,0}};
    const auto png=EncodePng(pixels);
    const auto path=std::wstring(base)+L".layer.png";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    WriteLocalFile(path.c_str(),png.data(),png.size());
    auto decoded=std::make_shared<Image>(DecodeLocalImage(path.c_str()));
    if (decoded->width!=2 || decoded->height!=2 || decoded->pixels[2]!=128 || decoded->pixels[3]!=128) Check(E_FAIL);
    Editor editor({48,36,std::vector<BYTE>(48*36*4,255)});
    editor.Device(device);
    Document doc;
    doc.crop=D2D1::RectF(0,0,48,36);
    Mark mark{ImageLayer,{{6,6},{8,8}},L"",0,editor.MakeBitmap(*decoded)};
    mark.layer=decoded;
    doc.marks={mark};
    editor.Save(doc);
    const auto first=editor.Flatten();
    const auto match=[](const Image& image,UINT x,UINT y, BYTE r, BYTE g, BYTE b) {
        const auto* p=image.pixels.data()+(size_t(y)*image.width+x)*4;
        return p[0]==b && p[1]==g && p[2]==r && p[3]==255;
    };
    if (!match(first,6,6,255,127,127) || !match(first,7,6,0,255,0) || !match(first,7,7,255,255,255))
        Check(E_FAIL);
    for (auto& point : mark.points) { point.x+=12; point.y+=8; }
    ResizeMark(doc.marks.front(),mark,4,{30,26});
    if (doc.marks.front().layer!=decoded) Check(E_FAIL);
    editor.Save(doc);
    const auto moved=editor.Flatten();
    if (!match(moved,6,6,255,255,255) || !match(moved,19,15,255,127,127) ||
        !match(moved,28,15,0,255,0) || !match(moved,28,24,255,255,255)) Check(E_FAIL);
}
void TestEditorExport(ID3D11Device* device, bool rotate) {
    Image source{24,16,std::vector<BYTE>(24*16*4,255)};
    for (UINT y = 0; y < source.height; ++y) for (UINT x = 0; x < source.width; ++x) {
        auto* pixel = source.pixels.data()+(size_t(y)*source.width+x)*4;
        pixel[0] = BYTE(x*7); pixel[1] = BYTE(y*11); pixel[2] = 187;
    }
    Editor editor(source);
    editor.Device(device);
    Document doc;
    doc.crop = D2D1::RectF(2,3,20,13);
    doc.marks = {{Opaque,{{9,6},{13,10}}}};
    editor.Save(doc);
    const auto flat = editor.Flatten();
    if (flat.width != 18 || flat.height != 10) Check(E_FAIL);
    const BYTE black[]{0,0,0,255};
    for (UINT y=0;y<flat.height;++y) for (UINT x=0;x<flat.width;++x) {
        const auto* expected = x>=7 && x<11 && y>=3 && y<7 ? black :
            source.pixels.data()+(size_t(y+3)*source.width+x+2)*4;
        if (memcmp(flat.pixels.data()+(size_t(y)*flat.width+x)*4,expected,4)) Check(E_FAIL);
    }
    if (rotate) {
        for (unsigned turn=1;turn<=4;++turn) {
            doc.rotation=turn%4;
            editor.Save(doc);
            const auto actual=editor.Flatten();
            winshot_raster expected{};
            if (winshot_pixels_transform(CoreImage(flat),{0,0,18,10},0,0,turn%4,0,&expected) != WINSHOT_OK)
                Check(E_FAIL);
            CoreBuffer owner;
            owner.value=expected.buffer;
            if (actual.width!=expected.width || actual.height!=expected.height ||
                actual.pixels.size()!=expected.buffer.len ||
                memcmp(actual.pixels.data(),expected.buffer.data,actual.pixels.size())) Check(E_FAIL);
        }
        return;
    }
    // A picked mark has selection handles in the interactive scene only.
    editor.picked=0;
    const auto selected=editor.Flatten();
    if (selected.pixels!=flat.pixels) Check(E_FAIL);
    const auto png=EncodePng(selected);
    CoreBuffer webp;
    if (winshot_pixels_encode(CoreImage(selected),WINSHOT_LOSSLESS_WEBP,&webp.value)!=WINSHOT_OK) Check(E_FAIL);
    for (const auto [data,len,format] : {std::tuple{png.data(),png.size(),WINSHOT_PNG},
         std::tuple{static_cast<const BYTE*>(webp.value.data),webp.value.len,WINSHOT_LOSSLESS_WEBP}}) {
        winshot_raster decoded{};
        if (winshot_pixels_decode(data,len,format,&decoded)!=WINSHOT_OK) Check(E_FAIL);
        CoreBuffer owner;
        owner.value=decoded.buffer;
        if (decoded.width!=flat.width || decoded.height!=flat.height || decoded.buffer.len!=flat.pixels.size() ||
            memcmp(decoded.buffer.data,flat.pixels.data(),flat.pixels.size())) Check(E_FAIL);
    }
}

void TestEditorHistory(ID3D11Device* device) {
    Editor editor({64,48,std::vector<BYTE>(64*48*4,255)});
    editor.Device(device);
    Document doc;
    doc.crop = D2D1::RectF(0,0,64,48);
    doc.marks = {{Pen,{{5,20},{55,20}},L"",0,{},0x1639C0,6}};
    editor.Save(doc);
    const auto before=editor.Flatten();
    if (!EraseAt(doc,{28,20},6,true) || doc.marks.size()!=2) Check(E_FAIL);
    editor.Save(doc);
    const auto partial=editor.Flatten();
    const auto pixel=[&](const Image& image,UINT x) { return image.pixels[(size_t(20)*image.width+x)*4+2]; };
    if (pixel(before,28)!=22 || pixel(partial,28)!=255 || pixel(partial,12)!=22 || pixel(partial,48)!=22)
        Check(E_FAIL);
    const auto bytes=ProjectBytes(editor);
    Project project;
    if (winshot_project_load(bytes.data(),bytes.size(),&project.value)!=WINSHOT_OK) Check(E_FAIL);
    Editor reopened(ProjectImage(project,-1));
    reopened.Device(device);
    LoadProject(reopened,project);
    if (reopened.Current().marks.size()!=2 || reopened.Flatten().pixels!=partial.pixels) Check(E_FAIL);
}

void TestEditorRevisions(ID3D11Device* device) {
    Editor editor({64,48,std::vector<BYTE>(64*48*4,255)});
    editor.Device(device);
    Document doc;
    doc.marks={{Pen,{{16,20},{44,20}},L"",0,{},0x1639C0,4}};
    std::array<Image,4> snapshots;
    editor.Save(doc); snapshots[0]=editor.Flatten();
    doc.crop=D2D1::RectF(6,8,55,34);
    editor.Save(doc); snapshots[1]=editor.Flatten();
    doc.marks.front().stroke=8;
    doc.marks.front().color=0xB47632;
    editor.Save(doc); snapshots[2]=editor.Flatten();
    doc.rotation=1;
    editor.Save(doc); snapshots[3]=editor.Flatten();
    const auto expect=[&](const Image& expected) {
        const auto image=editor.Flatten();
        if (image.width!=expected.width || image.height!=expected.height || image.pixels!=expected.pixels) Check(E_FAIL);
    };
    if (snapshots[0].width!=64 || snapshots[1].width!=49 || snapshots[2].pixels==snapshots[1].pixels ||
        snapshots[3].width!=26 || snapshots[3].height!=49) Check(E_FAIL);
    for (int index=2;index>=0;--index) {
        editor.StepRevision(false,980,520);
        expect(snapshots[index]);
    }
    for (int index=1;index<=3;++index) {
        editor.StepRevision(true,980,520);
        expect(snapshots[index]);
    }
}

void TestEditableProject(ID3D11Device* device) {
    const Image original{24,24,std::vector<BYTE>(24*24*4,255)};
    Editor source(original);
    source.Device(device);
    Document doc;
    doc.background = {4,1,true,true};
    doc.marks = {{Arrow,{{4,4},{12,10},{19,16}}}, {Text,{{5,8}},L"Example"},
        {Opaque,{{4,4},{8,8}}}};
    doc.marks[0].color = 0x2926FE;
    doc.marks[0].stroke = 6;
    auto layer = std::make_shared<Image>(Image{2,2,std::vector<BYTE>(16,220)});
    doc.marks.push_back({ImageLayer,{{10,10},{14,14}}, {}, 0, source.MakeBitmap(*layer)});
    doc.marks.back().layer = layer;
    source.Save(std::move(doc));
    std::vector<BYTE> bytes;
    try { bytes = ProjectBytes(source); }
    catch (const winrt::hresult_error& error) { Check(error.code()); }
    Project project;
    if (winshot_project_load(bytes.data(),bytes.size(),&project.value) != WINSHOT_OK) Check(STG_E_INVALIDHEADER);
    const auto image = ProjectImage(project,-1);
    if (image.pixels != original.pixels) Check(STG_E_READFAULT);
    Editor target(image);
    target.Device(device);
    try { LoadProject(target,project); }
    catch (const winrt::hresult_error& error) { Check(error.code()); }
    const auto& reopened = target.Current();
    if (reopened.marks.size() != 4 || reopened.marks[0].points.size() != 3 ||
        reopened.marks[0].color != 0x2926FE || reopened.marks[0].stroke != 6 ||
        reopened.marks[1].text != L"Example" || reopened.marks[2].tool != Opaque ||
        !reopened.marks[3].bitmap || reopened.background.padding != 4 || reopened.background.aspect != 1 ||
        !reopened.background.shadow || !reopened.background.gradient ||
        target.Flatten().pixels != source.Flatten().pixels) Check(E_UNEXPECTED);
}
#endif
Image EditorVisual(ID3D11Device* device) {
    Graphics fixture;
    fixture.Open(device);
    fixture.Text();
    auto sample = RenderPixels(fixture,device,1041,659,[&] {
        fixture.draw->Clear(D2D1::ColorF(0x2E466E));
        for (int column=0; column<15; ++column)
            fixture.Fill({float(column*69),0,float(column*69+2.5f),659},D2D1::ColorF(0xE8E8E8));
        auto title = ui::Format(fixture,42);
        ui::Text(fixture,L"Capture",{42,25,400,110},title.Get());
    });
    Editor editor(std::move(sample));
    editor.Device(device);
    editor.offset={99,67};
    editor.tool=SelectTool;
    return RenderPixels(editor.graphics,device,1288,783,[&] { editor.View(1288,783); });
}
}
