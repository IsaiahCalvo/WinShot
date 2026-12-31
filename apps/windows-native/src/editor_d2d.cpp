#include "motion.hpp"
#include <unknwn.h>
#include <initguid.h>
#include "chrome.hpp"
#include "layered_ui.hpp"
#include "background_fill.hpp"
#include "rust_core.hpp"
#include "settings.hpp"
#include "media_files.hpp"
#include "resource.h"
#include <d2d1effects.h>
#include <d2d1_3.h>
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
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Json.h>

namespace ws {
namespace {
enum Tool { SelectTool, Pan, Pen, Highlighter, Rectangle, Ellipse, Line, Arrow, Cloud, Text,
    Callout, Step, Blur, Pixelate, Opaque, Crop, Polygon, Polyline, Eraser, PartialEraser,
    Letter, Spotlight, Magnifier, ImageLayer, EraseRegion, BlurText, EraseText, BlurSecure, Emoji };
constexpr const wchar_t* ToolNames[]{L"Select", L"Pan", L"Pen", L"Highlighter", L"Rectangle", L"Ellipse",
    L"Line", L"Bendable Arrow", L"Revision Cloud", L"Text", L"Callout", L"Numbered Steps",
    L"Soft Blur (visual effect)", L"Pixelate", L"Blackout", L"Crop", L"Polygon", L"Polyline",
    L"Eraser", L"Partial Eraser", L"Letter Counter", L"Spotlight", L"Magnifier", L"Image Layer...", L"Erase", L"Blur Text", L"Erase Text", L"Mosaic and Blur", L"Emoji"};
constexpr float ToolbarHeight = 53, CanvasTop = ToolbarHeight + 6, RailWidth = 48, FooterHeight = 42;
constexpr float ArrowPropertiesWidth=436, ArrowStrokeX=178, ArrowHeadX=268, ArrowPatternX=358;
float ArrowPropertiesOffset(float rail) { return std::max(0.f,(rail-ArrowPropertiesWidth)/2); }
using ui::Icon;
struct Chip { UINT id; Icon icon; D2D1_RECT_F box; bool selected{}, enabled{true}; };
enum EditorGroup { SelectGroup, DrawGroup, ShapesGroup, TextGroup, EffectsGroup, ImageGroup };
constexpr UINT GroupBase = 260, ZoomInId = 270, ZoomOutId = 271, ZoomPercentId = 272, FitId = 273,
    FitWidthId = 274, FitHeightId = 275, ActualSizeId = 276, SnapId = 277, DoneId = 278,
    DragId = 279, RotateId = 280, FitMenuId = 281, MoreId = 282, ZoomCommitId = 283, ZoomCancelId = 284, TextSelectId = 285, LassoId = 286;
constexpr UINT FlipHId=287, FlipVId=288, MarkLockId=289, MarkDuplicateId=290, MarkDeleteId=291,
    MarkBackwardId=292, MarkForwardId=293, MarkBackId=294, MarkFrontId=295, ResizePageId=296, GroupMarksId=297, UngroupMarksId=298, CropPresetBase=300, StrokePatternBase=340, FillBase=344,
    PasteId=350, MarqueeId=351, AddVertexId=352, RemoveVertexId=353, EyedropperId=354,
    CloudIntensityId=356, AddCaptureId=357, CompareGifId=358, MarkAlphaBase=360,
    TextFamilyBase=400, TextBoldId=404, TextItalicId=405, TextUnderlineId=406, TextStrikeId=407,
    TextAlignBase=408, TextVerticalBase=411, TextFillId=414, TextColorId=415,
    CounterPointerId=416, BgSolidId=420, BgWallpaperId=421, BgColorId=422,
    BgFrameId=423, BgInsetId=424, TextClearFillId=425, CurvePolylineId=426,
    SeriesBase=470, SeriesRenumberId=474, SeriesStartBase=480, RedactWordsId=490, ContextStyleId=491,
    DefaultRedactionId=492, FavoriteId=493, DockLeftId=494, DockRightId=495,
    CopyMarksId=496, CutMarksId=497, EditPinnedId=498;
constexpr Tool SelectTools[]{SelectTool};
constexpr Tool DrawTools[]{Pen, Highlighter, Eraser, PartialEraser};
constexpr Tool ShapeTools[]{Rectangle, Ellipse, Polygon, Cloud, Polyline, Line, Arrow, Step, Letter};
constexpr Tool TextTools[]{Text, Callout, Emoji};
constexpr Tool EffectTools[]{Blur, BlurSecure, BlurText, Pixelate, Opaque, EraseRegion, EraseText, Spotlight, Magnifier};
constexpr Tool ImageTools[]{ImageLayer};
constexpr std::span<const Tool> GroupTools[]{SelectTools, DrawTools, ShapeTools, TextTools, EffectTools, ImageTools};
constexpr Icon ToolIcons[]{Icon::SelectBox, Icon::Pan, Icon::Pen, Icon::Highlighter, Icon::Rect, Icon::Ellipse,
    Icon::Line, Icon::Arrow, Icon::ShapeCloud, Icon::TextBox, Icon::Callout, Icon::Counter, Icon::Pixelate,
    Icon::Pixelate, Icon::Pixelate, Icon::Crop, Icon::Polygon, Icon::Polyline, Icon::Eraser, Icon::Eraser,
    Icon::Counter, Icon::Spotlight, Icon::Magnifier, Icon::AddImage, Icon::Eraser, Icon::TextSelect, Icon::Eraser, Icon::Pixelate, Icon::TextBox};
int GroupFor(Tool tool) {
    for (int i = 0; i < int(std::size(GroupTools)); ++i)
        if (std::find(GroupTools[i].begin(), GroupTools[i].end(), tool) != GroupTools[i].end()) return i;
    return -1;
}
constexpr auto& Palette=AnnotationColors;
constexpr UINT ToolBase = 100;
constexpr UINT CopyId = 201, UndoId = 202, RedoId = 203, PinId = 204, PreviewId = 205, SaveId = 206;
constexpr int TangentHandleBase=0x10000000;
constexpr UINT ShortcutsId = 209, BackgroundId = 210, RemoveBackgroundId = 211;
constexpr UINT HistoryId = 212;
constexpr UINT LockId = 214, ClosePinId = 215;
constexpr UINT PaddingBase = 220, AspectBase = 230, ShadowId = 240, GradientId = 241;
constexpr unsigned ShiftKey=0x100;
struct EditorBinding { UINT id; unsigned key; PCWSTR label; };
constexpr EditorBinding EditorBindings[]{
    {ToolBase+SelectTool,'V',L"Select"},{TextSelectId,ShiftKey|'V',L"Select text"},
    {ToolBase+Pan,'M',L"Pan"},{ToolBase+Magnifier,ShiftKey|'M',L"Magnifier"},
    {ToolBase+Pen,'P',L"Pen"},{ToolBase+Highlighter,'H',L"Highlighter"},
    {ToolBase+Eraser,'E',L"Eraser"},{ToolBase+PartialEraser,ShiftKey|'E',L"Partial eraser"},
    {ToolBase+Rectangle,'R',L"Rectangle"},{ToolBase+Ellipse,'O',L"Ellipse"},
    {ToolBase+Polygon,'G',L"Polygon"},{ToolBase+Polyline,'K',L"Polyline"},
    {ToolBase+Line,'L',L"Line"},{ToolBase+Arrow,'A',L"Arrow"},
    {ToolBase+Step,'C',L"Number counter"},{ToolBase+Crop,ShiftKey|'C',L"Crop"},
    {ToolBase+Text,'T',L"Text"},{ToolBase+Callout,'Q',L"Callout"},
    {DefaultRedactionId,'X',L"Redaction"},{BackgroundId,'B',L"Background"},
    {ToolBase+ImageLayer,'I',L"Image layer"},{SnapId,ShiftKey|'S',L"Object snapping"},
    {ToolBase+Emoji,0,L"Emoji"},{ToolBase+Letter,0,L"Letter counter"}
};
struct EditorPreferences {
    std::array<unsigned,std::size(EditorBindings)> keys{};
    unsigned favorites{};
    bool dockRight{};
    EditorPreferences() {
        for (size_t i=0;i<keys.size();++i) keys[i]=EditorBindings[i].key;
    }
};
std::wstring EditorPreferencesPath() { return SettingsFolder()+L"\\editor.ini"; }
std::wstring BindingKeyName(size_t i) { return std::to_wstring(EditorBindings[i].id); }
EditorPreferences ReadEditorPreferences() {
    EditorPreferences prefs;
    if (SettingsFolder().empty()) return prefs;
    const auto path=EditorPreferencesPath();
    for (size_t i=0;i<prefs.keys.size();++i) {
        const auto key=GetPrivateProfileIntW(L"shortcuts",BindingKeyName(i).c_str(),int(prefs.keys[i]),path.c_str());
        if (!key || ((key&~ShiftKey)>='A' && (key&~ShiftKey)<='Z')) prefs.keys[i]=key;
    }
    prefs.favorites=GetPrivateProfileIntW(L"dock",L"favorites",0,path.c_str());
    prefs.dockRight=GetPrivateProfileIntW(L"dock",L"right",Settings().editorDockRight,path.c_str())!=0;
    return prefs;
}
void StoreEditorPreferences(const EditorPreferences& prefs) {
    const auto folder=SettingsFolder();
    if (folder.empty()) Check(E_FAIL);
    if (!CreateDirectoryW(folder.c_str(),nullptr) && GetLastError()!=ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto path=EditorPreferencesPath();
    const auto write=[&](PCWSTR section,PCWSTR key,unsigned value) {
        if (!WritePrivateProfileStringW(section,key,std::to_wstring(value).c_str(),path.c_str()))
            Check(HRESULT_FROM_WIN32(GetLastError()));
    };
    for (size_t i=0;i<prefs.keys.size();++i) write(L"shortcuts",BindingKeyName(i).c_str(),prefs.keys[i]);
    write(L"dock",L"favorites",prefs.favorites);
    write(L"dock",L"right",prefs.dockRight);
}
std::wstring EditorKeyLabel(unsigned key) {
    if (!key) return L"";
    return std::wstring(key&ShiftKey ? L"Shift+" : L"")+wchar_t(key&~ShiftKey);
}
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

constexpr PCWSTR TextFamilies[]{L"Segoe UI", L"Arial", L"Georgia", L"Consolas"};
struct TextStyle {
    unsigned family{}, flags{}, horizontal{}, vertical{2};
    std::optional<uint32_t> fill;
};
bool HasText(Tool kind) { return kind==Text || kind==Callout || kind==Emoji; }
std::optional<uint32_t> ChooseRgb(HWND owner, uint32_t initial) {
    COLORREF custom[16]{};
    CHOOSECOLORW options{sizeof(options)};
    options.hwndOwner=owner;
    options.lpCustColors=custom;
    options.rgbResult=RGB((initial>>16)&255,(initial>>8)&255,initial&255);
    options.Flags=CC_RGBINIT|CC_FULLOPEN;
    if (!ChooseColorW(&options)) return {};
    const auto c=options.rgbResult;
    return uint32_t(GetRValue(c))<<16 | uint32_t(GetGValue(c))<<8 | GetBValue(c);
}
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
    unsigned fillPattern{};
    TextStyle textStyle;
    bool fixedTextBox{};
    std::optional<D2D1_POINT_2F> tip, knee;
    unsigned series{};
    float angle{};
    std::vector<D2D1_BEZIER_SEGMENT> curves;
    D2D1_RECT_F LabelBounds() const {
        auto bounds=Box(points.front(),points.back());
        if (!fixedTextBox) {
            bounds.right=std::max(bounds.right,bounds.left+std::max(92.0f,float(text.size())*font*.55f));
            bounds.bottom=std::max(bounds.bottom,bounds.top+font+12);
        }
        return bounds;
    }
    D2D1_POINT_2F CalloutTip() const {
        const auto box=LabelBounds();
        return tip.value_or(D2D1_POINT_2F{box.left-24,box.bottom+24});
    }
    D2D1_POINT_2F CalloutKnee() const {
        const auto box=LabelBounds();
        return knee.value_or(D2D1_POINT_2F{box.left-12,Center(box).y});
    }
    D2D1_POINT_2F CalloutConnection() const {
        const auto box=LabelBounds();
        const auto bend=CalloutKnee(), middle=Center(box);
        const float dx=bend.x-middle.x, dy=bend.y-middle.y;
        const auto scale=std::max(std::abs(dx)/((box.right-box.left)/2),
            std::abs(dy)/((box.bottom-box.top)/2));
        return scale>0 ? D2D1_POINT_2F{middle.x+dx/scale,middle.y+dy/scale} :
            D2D1_POINT_2F{box.left,middle.y};
    }
    D2D1_RECT_F LocalBounds() const {
        auto bounds = Box(points.front(), points.back());
        for (auto point : points) {
            bounds.left = std::min(bounds.left, point.x);
            bounds.top = std::min(bounds.top, point.y);
            bounds.right = std::max(bounds.right, point.x);
            bounds.bottom = std::max(bounds.bottom, point.y);
        }
        for (const auto& curve : curves) for (const auto point : {curve.point1,curve.point2}) {
            bounds={std::min(bounds.left,point.x),std::min(bounds.top,point.y),
                std::max(bounds.right,point.x),std::max(bounds.bottom,point.y)};
        }
        if (tool == Step || tool == Letter) {
            bounds={bounds.left-14,bounds.top-14,bounds.right+14,bounds.bottom+14};
            if (tip) bounds={std::min(bounds.left,tip->x),std::min(bounds.top,tip->y),
                std::max(bounds.right,tip->x),std::max(bounds.bottom,tip->y)};
        }
        if (HasText(tool)) {
            bounds=LabelBounds();
            if (tool==Callout) for (const auto p : {CalloutTip(),CalloutKnee()})
                bounds={std::min(bounds.left,p.x),std::min(bounds.top,p.y),
                    std::max(bounds.right,p.x),std::max(bounds.bottom,p.y)};
        }
        return bounds;
    }
    D2D1::Matrix3x2F Rotation() const {
        return D2D1::Matrix3x2F::Rotation(angle,Center(LocalBounds()));
    }
    D2D1_RECT_F Bounds() const {
        const auto box=LocalBounds();
        if (!angle) return box;
        const auto matrix=Rotation();
        auto r=Box(matrix.TransformPoint({box.left,box.top}),matrix.TransformPoint({box.right,box.bottom}));
        for (const auto p : {matrix.TransformPoint({box.left,box.bottom}),matrix.TransformPoint({box.right,box.top})})
            r={std::min(r.left,p.x),std::min(r.top,p.y),std::max(r.right,p.x),std::max(r.bottom,p.y)};
        return r;
    }
};
struct Document {
    std::vector<Mark> marks;
    std::optional<D2D1_RECT_F> crop;
    struct Background {
        float padding{}, aspect{};
        bool shadow{}, gradient{};
        uint32_t color{0xFFFFFF};
        float inset{}, frame{};
        std::shared_ptr<Image> wallpaper;
        ComPtr<ID2D1Bitmap1> wallpaperBitmap;
    };
    Background background;
    unsigned rotation{}, flip{};
    float scaleX{1}, scaleY{1};
    std::shared_ptr<Image> croppedSource;
    ComPtr<ID2D1Bitmap1> croppedBitmap;
    std::shared_ptr<Image> addedCapture;
    std::array<std::array<int,4>,2> counterStarts{{{1,1,1,1},{1,1,1,1}}};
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
void TranslateMark(Mark& mark,float x,float y) {
    const auto move=[&](D2D1_POINT_2F& p) { p.x+=x; p.y+=y; };
    for (auto& p : mark.points) move(p);
    for (auto* p : {&mark.tip,&mark.knee}) if (*p) move(**p);
    for (auto& c : mark.curves) { move(c.point1); move(c.point2); move(c.point3); }
}
D2D1_BEZIER_SEGMENT CurveThrough(std::span<const D2D1_POINT_2F> points,size_t i) {
    const auto a=points[i],b=points[i+1],before=points[i ? i-1 : i],after=points[std::min(i+2,points.size()-1)];
    return {{a.x+(b.x-before.x)/6,a.y+(b.y-before.y)/6},
        {b.x-(after.x-a.x)/6,b.y-(after.y-a.y)/6},b};
}
std::pair<D2D1_BEZIER_SEGMENT,D2D1_BEZIER_SEGMENT> SplitCurve(D2D1_POINT_2F a,D2D1_BEZIER_SEGMENT c,float t) {
    const auto mix=[&](auto p,auto q) { return D2D1_POINT_2F{std::lerp(p.x,q.x,t),std::lerp(p.y,q.y,t)}; };
    const auto p=mix(a,c.point1),q=mix(c.point1,c.point2),r=mix(c.point2,c.point3);
    const auto left=mix(p,q),right=mix(q,r),middle=mix(left,right);
    return {{p,left,middle},{right,r,c.point3}};
}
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
    if (mark.angle) {
        auto inverse=mark.Rotation();
        inverse.Invert();
        p=inverse.TransformPoint(p);
    }
    if (!(mark.points.size()==3 && (mark.tool==Line || mark.tool==Arrow)) &&
        !Hit(mark.LocalBounds(), p, tolerance)) return false;
    if (mark.tool==Rectangle || mark.tool==Ellipse) {
        const auto box=mark.LocalBounds();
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
    if (!mark.curves.empty()) {
        for (size_t i=0;i<mark.curves.size();++i) {
            auto prior=points[i];
            for (unsigned j=1;j<=20;++j) {
                const auto next=SplitCurve(points[i],mark.curves[i],j/20.f).first.point3;
                if (SegmentDistance(p,prior,next)<=tolerance) return true;
                prior=next;
            }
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
bool HandleNear(D2D1_POINT_2F p,D2D1_POINT_2F handle,float zoom) {
    return std::hypot(handle.x-p.x,handle.y-p.y)<=8/zoom;
}
void ResizeMark(Mark& mark, const Mark& original, int handle, D2D1_POINT_2F p) {
    mark = original;
    if (handle>=TangentHandleBase) {
        const auto i=size_t(handle-TangentHandleBase);
        auto& curve=mark.curves.at(i/2);
        (i%2 ? curve.point2 : curve.point1)=p;
        return;
    }
    if (handle >= 20) {
        const auto i=size_t(handle-20);
        const auto old=mark.points[i];
        mark.points[i]=p;
        if (!mark.curves.empty()) {
            const auto shift=[&](D2D1_POINT_2F& v){ v.x+=p.x-old.x; v.y+=p.y-old.y; };
            if (i<mark.curves.size()) shift(mark.curves[i].point1);
            if (i) { shift(mark.curves[i-1].point2); mark.curves[i-1].point3=p; }
        }
        return;
    }
    if (handle == 11) { mark.sample=p; return; }
    if (handle == 12) { mark.tip=p; return; }
    if (handle == 13) { mark.knee=p; return; }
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
    const auto box = HasText(mark.tool) ? original.LabelBounds() : original.LocalBounds();
    auto next = box;
    if (handle == 0 || handle >= 6) next.left = std::min(p.x, box.right-1);
    if (handle >= 2 && handle <= 4) next.right = std::max(p.x, box.left+1);
    if (handle <= 2) next.top = std::min(p.y, box.bottom-1);
    if (handle >= 4 && handle <= 6) next.bottom = std::max(p.y, box.top+1);
    if (HasText(mark.tool)) {
        mark.points={{next.left,next.top},{next.right,next.bottom}};
        mark.fixedTextBox=true;
        if (mark.tool==Callout) {
            mark.tip=original.CalloutTip();
            mark.knee=original.CalloutKnee();
        }
        return;
    }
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
void InsertPathVertex(Mark& mark,size_t at) {
    auto& points=mark.points;
    if (at==points.size()) {
        points.push_back(Mid(points.back(),points.front()));
        return;
    }
    const auto i=at-1;
    if (mark.curves.empty()) {
        points.insert(points.begin()+at,Mid(points[i],points[at]));
        return;
    }
    const auto [left,right]=SplitCurve(points[i],mark.curves[i],.5f);
    mark.curves[i]=left;
    mark.curves.insert(mark.curves.begin()+at,right);
    points.insert(points.begin()+at,left.point3);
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
    std::vector<OcrWord> textWords;
    int textAnchor{-1},textFocus{-1};
    Graphics graphics;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> gpu;
    ComPtr<ID2D1DeviceContext> inkContext;
    ComPtr<ID2D1SolidColorBrush> inkBrush;
    ComPtr<IDXGISwapChain1> swap;
    ComPtr<ID2D1Bitmap1> source;
    ComPtr<IDWriteTextFormat> annotation;
    HWND window{}, zoomEntry{};
    std::function<void(Image)> applyToCard;
    SaveDialogHook saveHook{};
    WNDPROC zoomProc{};
    std::vector<Document> history{Document{}};
    size_t revision{};
    Tool tool{SelectTool};
    float cropAspect{};
    HMENU actions{};
    int openGroup{-1};
    bool snapping{}, spacePan{}, temporaryPan{};
    UINT hover{}, keyboardChip{};
    ComPtr<IDWriteTextFormat> chromeText, chromeCenter, chromeBold;
    std::optional<Mark> draft;
    std::optional<Document> dragDocument;
    size_t picked{SIZE_MAX};
    std::vector<size_t> groupDraft;
    size_t editingText{SIZE_MAX};
    bool dragging{}, dragOut{}, pinned{}, erased{}, changed{}, locked{};
    bool pinHover{}, pinPressed{}, pinMoved{}, pinBodyClick{}, pinHidden{};
    motion::Tween pinChrome, pinImage{1}, pinVisibility{1};
    motion::FrameTimer animationTimer;
    ComPtr<ID2D1Bitmap1> rowImage, rowGhost;
    unsigned rowSignature{};
    double ghostSince{}, rowSince{};
    bool rowEntering{};
    float rowWidth{}, rowScale{};
    std::optional<UINT> rowMenu;

    void SyncMotion() {
        animationTimer.Sync(window,pinChrome.active || pinImage.active || pinVisibility.active || rowGhost || rowEntering);
    }
    void SetPinHover(bool inside) {
        pinHover=inside;
        const bool enabled=motion::Enabled();
        const auto now=motion::Time();
        pinChrome.Start(inside ? 1 : 0,motion::Quick,inside ? motion::EaseOutCubic : motion::EaseInCubic,now,enabled);
        const bool dim=inside && locked;
        pinImage.Start(dim ? .85 : 1,motion::Quick,dim ? motion::EaseOutCubic : motion::EaseInCubic,now,enabled);
        SyncMotion();
        InvalidateRect(window,nullptr,FALSE);
    }
    void ApplyPinVisibility() {
        if (pinVisibility.value<1 || pinOpacity<255 || locked ||
            (GetWindowLongPtrW(window,GWL_EXSTYLE)&WS_EX_LAYERED)) {
            SetWindowLongPtrW(window,GWL_EXSTYLE,GetWindowLongPtrW(window,GWL_EXSTYLE)|WS_EX_LAYERED);
            SetLayeredWindowAttributes(window,0,BYTE(motion::Round(pinOpacity*pinVisibility.value)),LWA_ALPHA);
        }
        if (pinHidden && !pinVisibility.active) ShowWindow(window,SW_HIDE);
    }
    void SetPinVisible(bool show) {
        pinHidden=!show;
        pinVisibility.Start(show ? 1 : 0,motion::Quick,show ? motion::EaseOutCubic : motion::EaseInCubic,
            motion::Time(),motion::Enabled());
        ApplyPinVisibility();
        if (show) ShowWindow(window,SW_SHOWNOACTIVATE);
        SyncMotion();
    }
    void TickMotion() {
        const auto now=motion::Time();
        if (pinned) {
            pinChrome.Tick(now);
            pinImage.Tick(now);
            if (pinVisibility.active) {
                pinVisibility.Tick(now);
                ApplyPinVisibility();
            }
        } else {
            if (rowGhost && now-ghostSince>=motion::RowOut) rowGhost.Reset();
            if (rowEntering && now-rowSince>=motion::RowDelay+motion::RowIn) rowEntering=false;
        }
        SyncMotion();
        InvalidateRect(window,nullptr,FALSE);
    }
    UINT pinButton{};
    POINT pinStart{}, pinOrigin{};
    int handle{-1}, pinOpacity{255};
    uint32_t color{Palette[0]};
    float stroke{};
    Tool defaultRedaction{Opaque};
    bool sanitizedExport{};
    int font{20}, radius{12}, head{1}, counter{1}, concealDegree{12};
    bool pixelateText{}, smoothPen{true}, inverseArrow{}, filled{};
    unsigned pattern{}, fillPattern{};
    bool pinCorners{}, pinBorder{}, pinShadow{};
    ui::LayeredWindow pinShadowWindow;
    SIZE pinLayoutSize{};
    UINT pinLayoutDpi{};
    unsigned counterSeries{};
    TextStyle textStyle;
    EditorPreferences preferences;
    float markOpacity{1};
    D2D1_POINT_2F offset{10, 10}, previous{};
    D2D1_POINT_2F dragStart{};
    std::optional<float> guideX,guideY;
    float zoom{1}, uiScale{1};
    UINT fitMode{FitId};

    ~Editor() { if (actions) DestroyMenu(actions); }
    Document const& Current() const { return dragDocument ? *dragDocument : history[revision]; }
    Mark NewMark(Tool kind, std::vector<D2D1_POINT_2F> points, int step = 0) const {
        Mark mark{kind, std::move(points), {}, step, {}, color, stroke, font,
            HasDegree(kind) ? concealDegree : radius, head};
        mark.textOnly = kind == Pixelate && pixelateText;
        if (kind==Pixelate || kind==BlurSecure) mark.seed=int(Now().LowPart);
        mark.smooth=kind!=Pen || smoothPen;
        mark.filled=CanFill(kind) && filled;
        mark.fillPattern=mark.filled ? fillPattern : 0;
        mark.textStyle=textStyle;
        if (kind==Emoji) {
            mark.text=L"\U0001F642";
            mark.font=36;
        }
        if (kind==Step || kind==Letter) mark.series=counterSeries;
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
        snapping=options.editorSnapping!=0;
        smoothPen=options.smoothPen!=0;
        inverseArrow=options.inverseArrow!=0;
    }
    UINT ShortcutCommand(unsigned key,bool shifted) const {
        const auto pressed=key|(shifted ? ShiftKey : 0);
        if (!pressed) return 0;
        const auto it=std::find(preferences.keys.begin(),preferences.keys.end(),pressed);
        return it==preferences.keys.end() ? 0 : EditorBindings[it-preferences.keys.begin()].id;
    }
    std::vector<Chip> DockChips(float width,float height) const {
        std::vector<Chip> chips;
        const float x=preferences.dockRight ? width-RailWidth-40 : 6;
        float y=CanvasTopEdge()+5;
        for (UINT i=0;i<std::size(ToolNames) && y+30<=height-FooterHeight-5;++i) {
            if (!(preferences.favorites&(1u<<i))) continue;
            chips.push_back({ToolBase+i,ToolIcons[i],{x,y,x+34,y+30},tool==Tool(i)});
            y+=33;
        }
        return chips;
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
        if (selectionMode==TextSelectId) selectionMode=0;
        QueueWords(next);
        groupDraft.clear();
        history.erase(history.begin() + revision + 1, history.end());
        history.push_back(std::move(next));
        ++revision;
    }
    void StepRevision(bool redo, float width, float height) {
        if ((redo && revision+1==history.size()) || (!redo && !revision)) return;
        if (selectionMode==TextSelectId) selectionMode=0;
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
    bool IsSelected(const Document& doc,size_t i) const {
        if (!groupDraft.empty()) return std::find(groupDraft.begin(),groupDraft.end(),i)!=groupDraft.end();
        if (i==picked) return true;
        return picked<doc.marks.size() && doc.marks[picked].group && doc.marks[picked].group==doc.marks[i].group;
    }
    D2D1_RECT_F SelectionBounds(const Document& doc) const {
        auto box=doc.marks.at(picked).Bounds();
        for (size_t i=0;i<doc.marks.size();++i) if (IsSelected(doc,i)) {
            const auto r=doc.marks[i].Bounds();
            box={std::min(box.left,r.left),std::min(box.top,r.top),std::max(box.right,r.right),std::max(box.bottom,r.bottom)};
        }
        return box;
    }
    bool Multiple(const Document& doc) const {
        return groupDraft.size()>1 || doc.marks.at(picked).group!=0;
    }
    bool CanTransform(const Document& doc,bool rotating) const {
        for (size_t i=0;i<doc.marks.size();++i) if (IsSelected(doc,i)) {
            const auto& mark=doc.marks[i];
            if (mark.locked || (rotating && (IsRedaction(mark) || mark.tool==Spotlight || mark.tool==Magnifier)))
                return false;
        }
        return true;
    }
    std::optional<D2D1_POINT_2F> RotationGrip(D2D1_RECT_F box,float width,float height) const {
        const auto c=Center(box);
        const auto view=ViewTransform()*D2D1::Matrix3x2F::Scale(zoom,zoom)*
            D2D1::Matrix3x2F::Translation(offset.x,offset.y);
        for (auto p : {D2D1_POINT_2F{c.x,box.top-24/zoom},D2D1_POINT_2F{c.x,box.bottom+24/zoom},
            D2D1_POINT_2F{box.right+24/zoom,c.y},D2D1_POINT_2F{box.left-24/zoom,c.y}}) {
            const auto s=view.TransformPoint(p);
            if (s.x>=8 && s.x<=width-RailWidth-8 && s.y>=CanvasTopEdge()+8 && s.y<=height-FooterHeight-8)
                return p;
        }
        return {};
    }
    void RotateSelection(Document& doc,const Document& before,float degrees,bool snap) const {
        if (snap) degrees=std::round(degrees/15)*15;
        const auto rotation=D2D1::Matrix3x2F::Rotation(degrees,Center(SelectionBounds(before)));
        for (size_t i=0;i<doc.marks.size();++i) if (IsSelected(before,i)) {
            auto& mark=doc.marks[i]=before.marks[i];
            const auto center=Center(mark.LocalBounds()), next=rotation.TransformPoint(center);
            TranslateMark(mark,next.x-center.x,next.y-center.y);
            mark.angle=std::remainder(mark.angle+degrees,360.f);
        }
    }
    void ResizeGroup(Document& doc,const Document& before,int grip,D2D1_POINT_2F p) const {
        const auto handles=MarkHandles(SelectionBounds(before));
        const auto start=handles[grip], anchor=handles[(grip+4)%8];
        const float x=start.x-anchor.x,y=start.y-anchor.y;
        const float length=x*x+y*y;
        if (length<1) return;
        const auto scale=std::max(.02f,((p.x-anchor.x)*x+(p.y-anchor.y)*y)/length);
        const auto stretch=[&](auto q) {
            return D2D1_POINT_2F{anchor.x+(q.x-anchor.x)*scale,anchor.y+(q.y-anchor.y)*scale};
        };
        for (size_t i=0;i<doc.marks.size();++i) if (IsSelected(before,i)) {
            auto& mark=doc.marks[i]=before.marks[i];
            if (HasText(mark.tool)) {
                const auto r=mark.LabelBounds();
                if (mark.tool==Callout) { mark.tip=mark.CalloutTip(); mark.knee=mark.CalloutKnee(); }
                mark.points={{r.left,r.top},{r.right,r.bottom}};
                mark.fixedTextBox=true;
                mark.font=std::clamp(int(std::lround(mark.font*scale)),6,140);
            }
            for (auto& q : mark.points) q=stretch(q);
            for (auto* q : {&mark.tip,&mark.knee}) if (*q) **q=stretch(**q);
            for (auto& c : mark.curves) { c.point1=stretch(c.point1); c.point2=stretch(c.point2); c.point3=stretch(c.point3); }
        }
    }
    D2D1_POINT_2F Snap(D2D1_RECT_F box,const Document& doc,bool moving) {
        guideX.reset();
        guideY.reset();
        if (!snapping || GetKeyState(VK_MENU)<0) return {};
        const auto center=Center(box);
        float dx{},dy{},limitX=6/zoom,limitY=6/zoom;
        const auto compare=[](float source,float target,float& limit,float& offset,std::optional<float>& guide) {
            const auto gap=target-source;
            if (std::abs(gap)>=limit) return;
            limit=std::abs(gap);
            offset=gap;
            guide=target;
        };
        const auto target=[&](D2D1_RECT_F other) {
            const auto mid=Center(other);
            for (auto x : {box.left,center.x,box.right}) for (auto to : {other.left,mid.x,other.right})
                compare(x,to,limitX,dx,guideX);
            for (auto y : {box.top,center.y,box.bottom}) for (auto to : {other.top,mid.y,other.bottom})
                compare(y,to,limitY,dy,guideY);
        };
        const auto& imageSource=Source(doc);
        target(doc.crop.value_or(D2D1::RectF(0,0,float(imageSource.width),float(imageSource.height))));
        for (size_t i=0;i<doc.marks.size();++i)
            if (!moving || !IsSelected(doc,i)) target(doc.marks[i].Bounds());
        return {dx,dy};
    }
    int NextCounter(Tool kind) const {
        int value=Current().counterStarts[kind==Letter][counterSeries];
        for (const auto& mark : Current().marks)
            if (mark.tool==kind && mark.series==counterSeries) value=std::max(value,mark.step+1);
        return value;
    }
    void Renumber(Tool kind,int start) {
        auto doc=Current();
        doc.counterStarts[kind==Letter][counterSeries]=start;
        for (auto& mark : doc.marks)
            if (mark.tool==kind && mark.series==counterSeries) mark.step=start++;
        Save(std::move(doc));
    }
    bool RedactWords(D2D1_RECT_F selection) {
        auto doc=Current();
        const auto& pixels=Source(doc);
        const auto crop=doc.crop.value_or(D2D1::RectF(0,0,float(pixels.width),float(pixels.height)));
        const RECT visible{LONG(crop.left),LONG(crop.top),LONG(crop.right),LONG(crop.bottom)};
        const auto before=doc.marks.size();
        for (const auto raw : ConcealWordBoxes(pixels)) {
            const auto word=IntersectPixels(raw,visible);
            if (IsRectEmpty(&word)) continue;
            const D2D1_POINT_2F center{(word.left+word.right)/2.f,(word.top+word.bottom)/2.f};
            if (!Hit(selection,center,0)) continue;
            auto mark=NewMark(Opaque,{{float(word.left),float(word.top)},{float(word.right),float(word.bottom)}});
            doc.marks.push_back(std::move(mark));
        }
        if (doc.marks.size()==before) return false;
        Save(std::move(doc));
        return true;
    }
    void MoveSelection(Document& doc,float dx,float dy) const {
        for (size_t i=0;i<doc.marks.size();++i) {
            auto& mark=doc.marks[i];
            if (mark.locked || !IsSelected(doc,i)) continue;
            TranslateMark(mark,dx,dy);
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
            TranslateMark(copy,12,12);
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
    void Device(ID3D11Device* use = nullptr) {
        if (use) { device = use; device->GetImmediateContext(&gpu); }
        else {
            device = UiGraphics().device;
            device->GetImmediateContext(&gpu);
        }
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
        const auto extra=(bg.padding+bg.inset+bg.frame)*2;
        const auto w = content.right - content.left + extra;
        const auto h = content.bottom - content.top + extra;
        const auto middle = Center(content);
        const auto halfW = (bg.aspect > 0 ? std::max(w, h * bg.aspect) : w) / 2;
        const auto halfH = (bg.aspect > 0 ? std::max(h, w / bg.aspect) : h) / 2;
        return {middle.x - halfW, middle.y - halfH, middle.x + halfW, middle.y + halfH};
    }
    void Background(D2D1_RECT_F bounds, D2D1_RECT_F content, const Document::Background& bg) {
        if (bg.wallpaperBitmap) {
            const float width=bounds.right-bounds.left,height=bounds.bottom-bounds.top;
            const auto size=bg.wallpaperBitmap->GetSize();
            const auto scale=std::max(width/size.width,height/size.height);
            const auto sourceWidth=width/scale,sourceHeight=height/scale;
            const D2D1_RECT_F sourceRect{(size.width-sourceWidth)/2,(size.height-sourceHeight)/2,
                (size.width+sourceWidth)/2,(size.height+sourceHeight)/2};
            graphics.draw->DrawBitmap(bg.wallpaperBitmap.Get(),bounds,1,D2D1_INTERPOLATION_MODE_LINEAR,&sourceRect);
        } else if (bg.gradient) {
            const D2D1_GRADIENT_STOP stops[]{{0, D2D1::ColorF(0.17f, 0.30f, 0.54f)},
                {1, D2D1::ColorF(0.65f, 0.33f, 0.49f)}};
            ComPtr<ID2D1GradientStopCollection> colors;
            Check(graphics.draw->CreateGradientStopCollection(stops, 2, &colors));
            ComPtr<ID2D1LinearGradientBrush> brush;
            Check(graphics.draw->CreateLinearGradientBrush(
                {{bounds.left, bounds.top}, {bounds.right, bounds.bottom}}, colors.Get(), &brush));
            graphics.draw->FillRectangle(bounds, brush.Get());
        } else graphics.Fill(bounds, D2D1::ColorF(bg.color));
        const auto frame=bg.frame+bg.inset;
        if (bg.shadow) {
            for (float spread = 12; spread > 0; spread -= 2)
                graphics.Fill({content.left-frame-spread,content.top+6-frame-spread,
                    content.right+frame+spread,content.bottom+6+frame+spread},D2D1::ColorF(0,0,0,.07f));
        }
        if (frame>0)
            graphics.Fill({content.left-frame,content.top-frame,content.right+frame,content.bottom+frame},
                D2D1::ColorF(0x26354A));
        if (bg.inset>0)
            graphics.Fill({content.left-bg.inset,content.top-bg.inset,content.right+bg.inset,content.bottom+bg.inset},
                D2D1::ColorF(0xF4F5F8));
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
    void Highlight(const Mark& mark) {
        ComPtr<ID2D1DeviceContext6> blend;
        Check(graphics.draw.As(&blend));
        if (!inkContext) {
            ComPtr<ID2D1Device> inkDevice;
            blend->GetDevice(&inkDevice);
            Check(inkDevice->CreateDeviceContext(D2D1_DEVICE_CONTEXT_OPTIONS_NONE,&inkContext));
            Check(inkContext->CreateSolidColorBrush(D2D1::ColorF(0xFFFFFF),&inkBrush));
        }
        ComPtr<ID2D1CommandList> recorded;
        Check(inkContext->CreateCommandList(&recorded));
        const auto inkColor=mark.color==Palette[0] ? 0xFFE62E : mark.color;
        inkBrush->SetColor(D2D1::ColorF(inkColor,.42f*mark.opacity));
        const auto weight=StrokeWidth(mark);
        const auto first=mark.points.front();
        const bool dot=std::all_of(mark.points.begin(),mark.points.end(),[&](auto p) {
            return p.x==first.x && p.y==first.y;
        });
        ComPtr<ID2D1PathGeometry> path;
        if (!dot) {
            ComPtr<ID2D1Factory> factory;
            ComPtr<ID2D1GeometrySink> sink;
            inkContext->GetFactory(&factory);
            Check(factory->CreatePathGeometry(&path));
            Check(path->Open(&sink));
            sink->BeginFigure(first,D2D1_FIGURE_BEGIN_HOLLOW);
            for (size_t i=0;i+1<mark.points.size();++i) sink->AddBezier(CurveThrough(mark.points,i));
            sink->EndFigure(D2D1_FIGURE_END_OPEN);
            Check(sink->Close());
        }
        inkContext->SetTarget(recorded.Get());
        inkContext->BeginDraw();
        if (dot) inkContext->FillEllipse({first,weight/2,weight/2},inkBrush.Get());
        else inkContext->DrawGeometry(path.Get(),inkBrush.Get(),weight);
        const auto result=inkContext->EndDraw();
        inkContext->SetTarget(nullptr);
        Check(result);
        Check(recorded->Close());
        blend->BlendImage(recorded.Get(),D2D1_BLEND_MODE_MULTIPLY);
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
        ComPtr<ID2D1BitmapBrush> hatch;
        ID2D1Brush* fill=brush;
        if (mark.filled && mark.fillPattern) {
            Image tile{8,8,std::vector<BYTE>(8*8*4)};
            const auto alpha=BYTE(std::lround(mark.opacity*255));
            for (UINT y=0;y<8;++y) for (UINT x=0;x<8;++x) {
                if ((x+y)%8>=2) continue;
                auto* pixel=tile.pixels.data()+(y*8+x)*4;
                for (unsigned c=0;c<3;++c) pixel[c]=BYTE(((mark.color>>(8*c))&255)*alpha/255);
                pixel[3]=alpha;
            }
            const auto bitmap=MakeBitmap(tile);
            Check(draw->CreateBitmapBrush(bitmap.Get(),
                D2D1::BitmapBrushProperties(D2D1_EXTEND_MODE_WRAP,D2D1_EXTEND_MODE_WRAP,
                    D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR),&hatch));
            fill=hatch.Get();
        }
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
        case Highlighter: Highlight(mark); break;
        case Pen:
            if (mark.points.size()==1) draw->FillEllipse({a,weight/2,weight/2},brush);
            else if (mark.smooth) Smooth(draw,mark,weight);
            else for (size_t i=1;i<mark.points.size();++i)
                draw->DrawLine(mark.points[i-1],mark.points[i],brush,weight);
            break;
        case Rectangle:
            if (mark.filled) draw->FillRectangle(box,fill);
            draw->DrawRectangle(box,brush,weight,style.Get());
            break;
        case Ellipse: {
            const D2D1_ELLIPSE ellipse{middle,(box.right-box.left)/2,(box.bottom-box.top)/2};
            if (mark.filled) draw->FillEllipse(ellipse,fill);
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
        case Text: case Callout: case Emoji: {
            const auto label=mark.LabelBounds();
            if (mark.tool==Callout) {
                draw->DrawLine(mark.CalloutTip(),mark.CalloutKnee(),brush,2);
                draw->DrawLine(mark.CalloutKnee(),mark.CalloutConnection(),brush,2);
            }
            if (mark.textStyle.fill || mark.tool==Callout)
                graphics.Fill(label,D2D1::ColorF(mark.textStyle.fill.value_or(0x26334A),mark.opacity));
            const auto& t=mark.textStyle;
            ComPtr<IDWriteTextFormat> format;
            Check(graphics.text->CreateTextFormat(mark.tool==Emoji ? L"Segoe UI Emoji" : TextFamilies[t.family],
                nullptr,t.flags&1 ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
                t.flags&2 ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL,
                DWRITE_FONT_STRETCH_NORMAL,float(mark.font),L"",&format));
            Check(format->SetTextAlignment(DWRITE_TEXT_ALIGNMENT(t.horizontal)));
            Check(format->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT(t.vertical)));
            const auto padding=mark.tool==Callout ? 6.f : 0.f;
            ComPtr<IDWriteTextLayout> layout;
            Check(graphics.text->CreateTextLayout(mark.text.data(),UINT32(mark.text.size()),format.Get(),
                std::max(1.f,label.right-label.left-padding*2),std::max(1.f,label.bottom-label.top),&layout));
            const DWRITE_TEXT_RANGE range{0,UINT32(mark.text.size())};
            if (t.flags&4) Check(layout->SetUnderline(TRUE,range));
            if (t.flags&8) Check(layout->SetStrikethrough(TRUE,range));
            brush->SetColor(accent);
            draw->DrawTextLayout({label.left+padding,label.top},layout.Get(),brush,
                D2D1_DRAW_TEXT_OPTIONS_CLIP|D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
            break;
        }
        case Step: case Letter:
            if (mark.tip) {
                draw->DrawLine(a,*mark.tip,brush,2);
                draw->FillEllipse({*mark.tip,3,3},brush);
            }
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
            if (mark.curves.empty()) sink->AddLines(mark.points.data()+1,UINT(mark.points.size()-1));
            else sink->AddBeziers(mark.curves.data(),UINT(mark.curves.size()));
            sink->EndFigure(mark.tool==Polygon ? D2D1_FIGURE_END_CLOSED : D2D1_FIGURE_END_OPEN);
            Check(sink->Close());
            if (mark.filled) draw->FillGeometry(path.Get(),fill);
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
        } else if (mark.angle) {
            D2D1_MATRIX_3X2_F old{};
            graphics.draw->GetTransform(&old);
            graphics.draw->SetTransform(mark.Rotation()*old);
            Shape(mark);
            graphics.draw->SetTransform(old);
        } else Shape(mark);
    }
    void Scene(const Document& doc, bool interactive, bool redactions = true,float width=0,float height=0) {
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
            if (HasText(draft->tool) && !dragging) {
                const auto box = draft->LabelBounds();
                graphics.brush->SetColor(D2D1::ColorF(0x0A84FF));
                graphics.draw->DrawRectangle(box,graphics.brush.Get(),1/zoom);
                if (draft->text.empty()) graphics.Label(L"Type here",box);
            }
        }
        if (interactive && snapping && (guideX || guideY)) {
            graphics.brush->SetColor(D2D1::ColorF(0xF65ADB));
            if (guideX) graphics.draw->DrawLine({*guideX,bounds.top},{*guideX,bounds.bottom},graphics.brush.Get(),1/zoom);
            if (guideY) graphics.draw->DrawLine({bounds.left,*guideY},{bounds.right,*guideY},graphics.brush.Get(),1/zoom);
        }
        if (interactive && picked < doc.marks.size()) {
            const auto& mark = doc.marks[picked];
            const auto box=SelectionBounds(doc);
            graphics.brush->SetColor(D2D1::ColorF(0.2f, 0.75f, 1));
            graphics.draw->DrawRectangle(box, graphics.brush.Get(), 1 / zoom);
            const auto dot = [&](D2D1_POINT_2F p, unsigned colorValue) {
                const auto r = 4 / zoom;
                graphics.Round({p.x-r,p.y-r,p.x+r,p.y+r}, 1 / zoom, D2D1::ColorF(colorValue));
            };
            for (const auto index : groupDraft)
                graphics.draw->DrawRectangle(doc.marks[index].Bounds(),graphics.brush.Get(),1/zoom);
            if (CanTransform(doc,true)) if (const auto rotation=RotationGrip(box,width,height)) dot(*rotation,0xF5BC55);
            if (Multiple(doc)) {
                if (CanTransform(doc,false)) {
                    const auto handles=MarkHandles(box);
                    for (unsigned i : {0u,2u,4u,6u}) dot(handles[i],0x6BB1FF);
                }
                return;
            }
            if (mark.locked || mark.angle) return;
            if (IsPath(mark.tool)) {
                for (size_t i=0;i<mark.curves.size();++i) {
                    const auto& c=mark.curves[i];
                    graphics.brush->SetColor(D2D1::ColorF(0xF5BC55));
                    graphics.draw->DrawLine(mark.points[i],c.point1,graphics.brush.Get(),1/zoom);
                    graphics.draw->DrawLine(mark.points[i+1],c.point2,graphics.brush.Get(),1/zoom);
                    dot(c.point1,0xF5BC55); dot(c.point2,0xF5BC55);
                }
                for (size_t i=0;i<mark.points.size();++i)
                    dot(mark.points[i],int(i)==vertex ? 0xF5BC55 : 0x6BB1FF);
                return;
            }
            if (mark.tool==Magnifier) dot(mark.sample.value_or(Center(box)),0xF5BC55);
            if (mark.tip || mark.tool==Callout) dot(mark.tool==Callout ? mark.CalloutTip() : *mark.tip,0xF5BC55);
            if (mark.tool==Callout) dot(mark.CalloutKnee(),0xF5BC55);
            if (mark.tool == Arrow || mark.tool == Line) {
                dot(mark.points.front(), 0x6BB1FF);
                dot(mark.points.back(), 0x6BB1FF);
                dot(mark.points.size() == 2 ? Mid(mark.points.front(), mark.points.back()) : mark.points[1], 0xF5BC55);
            } else if (mark.tool != Step && mark.tool != Letter)
                for (auto p : MarkHandles(HasText(mark.tool) ? mark.LabelBounds() : box)) dot(p, 0x6BB1FF);
        }
    }
    bool Context() const {
        return picked < Current().marks.size() || (tool != SelectTool && tool != Pan && tool != ImageLayer);
    }
    Tool ActiveTool() const { return picked<Current().marks.size() ? Current().marks[picked].tool : tool; }
    std::vector<std::pair<UINT,PCWSTR>> ContextCommands() const {
        std::vector<std::pair<UINT,PCWSTR>> out;
        const auto active=ActiveTool();
        if (EditableSelection()) {
            out.emplace_back(MarkDuplicateId,L"Duplicate");
            out.emplace_back(MarkDeleteId,L"Delete");
        }
        if (CanPattern(active)) {
            out.emplace_back(StrokePatternBase,L"Solid stroke");
            out.emplace_back(StrokePatternBase+1,L"Dashed stroke");
            out.emplace_back(StrokePatternBase+2,L"Dotted stroke");
        }
        if (CanFill(active)) {
            out.emplace_back(FillBase,L"Transparent fill");
            out.emplace_back(FillBase+1,L"Solid fill");
            out.emplace_back(FillBase+2,L"Hatched fill");
        }
        if (HasText(active)) {
            out.emplace_back(TextBoldId,L"Bold");
            out.emplace_back(TextItalicId,L"Italic");
            out.emplace_back(TextUnderlineId,L"Underline");
            out.emplace_back(TextStrikeId,L"Strikethrough");
            out.emplace_back(TextFillId,L"Text fill...");
            out.emplace_back(TextColorId,L"Font color...");
            out.emplace_back(TextClearFillId,L"Clear text fill");
        }
        if (EditableSelection() && (active==Step || active==Letter)) out.emplace_back(CounterPointerId,L"Toggle pointer");
        if (EditableSelection() && active==Polyline) out.emplace_back(CurvePolylineId,L"Toggle curved line");
        return out;
    }
    std::optional<D2D1_RECT_F> ContextButton(float width) const {
        if (!Context() || ContextCommands().empty()) return {};
        const float right=width-RailWidth-7;
        return D2D1::RectF(right-34,ToolbarHeight+4,right,ToolbarHeight+31);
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
        value = std::clamp(value, .01f, 40.0f);
        fitMode = 0;
        offset = {anchor.x - (anchor.x-offset.x)*value/zoom, anchor.y - (anchor.y-offset.y)*value/zoom};
        zoom = value;
    }
    void FitView(float width, float height, UINT mode = FitId) {
        const auto bounds = ViewBounds();
        const float top = CanvasTopEdge(), w = width-RailWidth, h = height-FooterHeight-top;
        if (w < 1 || h < 1) return;
        const float imageWidth = std::max(1.0f, bounds.right-bounds.left);
        const float imageHeight = std::max(1.0f, bounds.bottom-bounds.top);
        constexpr float MaxFitZoom = 2;
        const float horizontal = std::max(1.f, w-40)/imageWidth;
        const float vertical = h/(imageHeight+32);
        if (mode==FitWidthId && fitMode==FitWidthId) {
            const float next=std::min(MaxFitZoom,horizontal);
            const D2D1_POINT_2F anchor{w/2,top+h/2};
            offset={anchor.x-(anchor.x-offset.x)*next/zoom,anchor.y-(anchor.y-offset.y)*next/zoom};
            zoom=next;
        } else {
            zoom = mode==ActualSizeId ? 1.f/uiScale : std::min(MaxFitZoom,
                mode==FitWidthId ? horizontal : mode==FitHeightId ? vertical : std::min(horizontal,vertical));
            offset = {std::nearbyint(w/2-(bounds.left+imageWidth/2)*zoom),
                top+std::nearbyint(h/2-(bounds.top+imageHeight/2)*zoom)};
        }
        fitMode = mode==ActualSizeId ? 0 : mode;
    }
    int ZoomPercent() const {
        return int(std::nearbyint(zoom*100));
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
        const auto dock=DockChips(width,height);
        chips.insert(chips.end(),dock.begin(),dock.end());
        const auto group = openGroup == -1 ? GroupFor(tool) : openGroup;
        if (width<850) {
            float x=10;
            for (auto& chip : chips) if (chip.box.top==11) {
                chip.box={x,11,x+29,43};
                x+=32;
            }
            chips.push_back({MoreId,Icon::More,{x,11,x+29,43},false,group>=0});
            if (const auto context=ContextButton(width)) chips.push_back({ContextStyleId,Icon::More,*context});
            return chips;
        }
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
        if (const auto context=ContextButton(width)) chips.push_back({ContextStyleId,Icon::More,*context});
        return chips;
    }
    void FocusNext(float width,float height,bool backwards) {
        auto chips=Chips(width,height);
        std::vector<UINT> visited;
        std::erase_if(chips,[&](const Chip& c){
            if (!c.enabled || c.id==DragId || c.box.left<0 || c.box.right>width ||
                c.box.top<0 || c.box.bottom>height || std::find(visited.begin(),visited.end(),c.id)!=visited.end()) return true;
            visited.push_back(c.id);
            return false;
        });
        const auto found=std::find_if(chips.begin(),chips.end(),[&](const Chip& c){return c.id==keyboardChip;});
        if (chips.empty()) return;
        const auto count=chips.size();
        const auto i=found==chips.end() ? (backwards ? count-1 : 0) :
            (size_t(found-chips.begin())+(backwards ? count-1 : 1))%count;
        keyboardChip=chips[i].id;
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
        if (Context()) {
            g.Fill({0,ToolbarHeight,rail,ToolbarHeight+34},ui::Chrome);
            g.Fill({0,ToolbarHeight+33,rail,ToolbarHeight+34},ui::Hairline);
        }
        const auto [canvasW,canvasH]=PixelSize(Current());
        if (rail>=480)
            ui::Text(g,std::to_wstring(canvasW)+L" × "+std::to_wstring(canvasH)+L" px",
                {128,base+6,rail/2-58,height-6},chromeText.Get());
        for (const auto& chip : Chips(width,height)) {
            const auto box = chip.box;
            if (chip.id==ContextStyleId) continue;
            if (chip.id == DoneId) {
                g.Round(box, 7, hover==chip.id ? ui::Accent : ui::Primary);
                ui::Text(g,L"Done",box,chromeBold.Get());
            } else {
                if (box.top>CanvasTopEdge() && box.bottom<base && chip.id>=ToolBase &&
                    chip.id<ToolBase+std::size(ToolNames)) g.Round(box,6,ui::Chrome);
                if (chip.selected || hover==chip.id) g.Round(box,6,chip.selected ? ui::Selected : ui::Hairline);
                if (chip.selected) ui::Outline(g,box,6,D2D1::ColorF(0x85858F,.55f));
                if (chip.id == DragId) {
                    ui::Glyph(g,Icon::Grip,{box.left+5,box.top,box.left+26,box.bottom},12);
                    ui::Text(g,L"Drag & Drop",{box.left+28,box.top,box.right,box.bottom},chromeText.Get());
                } else if (chip.id == ZoomPercentId) {
                    ui::Text(g,std::to_wstring(ZoomPercent())+L"%",box,chromeCenter.Get());
                } else ui::Glyph(g,chip.icon,box,16,chip.enabled ? ui::Ink : ui::Disabled);
            }
            if (keyboardChip==chip.id) ui::Outline(g,box,6,ui::Accent);
        }
        if (!window) PaintContextRow(rail);
        else DrawRowMotion(rail);
    }
    unsigned RowSignature(float rail) const {
        if (!Context()) return 0;
        const auto active=ActiveTool();
        unsigned bits=1;
        if (!ContextCommands().empty()) bits|=2;
        if (IsRedaction(active))
            return bits|4|(HasDegree(active) ? 8 : 0)|(active==Pixelate ? 16 : 0);
        if (active!=Crop) bits|=32;
        if (active==Arrow) bits|=64;
        const float propertiesOffset=active==Arrow ? ArrowPropertiesOffset(rail) : 0;
        for (size_t i=0;i<5;++i) {
            const float x=propertiesOffset+(active==Arrow ? (i==0 ? ArrowStrokeX : ArrowHeadX) : 178+90*float(i));
            if (PropertyVisible(active,i) && x+86<=rail-43) bits|=128u<<i;
        }
        return bits;
    }
    void PrepareRowMotion(float rail) {
        const auto signature=RowSignature(rail);
        const bool resized=rail!=rowWidth || uiScale!=rowScale;
        const auto now=motion::Time();
        if (motion::SwapRow(rowSignature,signature,!resized && !rowMenu && motion::Enabled())) {
            rowGhost=std::move(rowImage);
            ghostSince=rowSince=now;
            rowEntering=signature!=0;
        } else if (resized || rowMenu) {
            rowGhost.Reset();
            rowEntering=false;
        }
        rowSignature=signature;
        rowWidth=rail;
        rowScale=uiScale;
        if (signature && rail>0) {
            auto draw=graphics.draw.Get();
            const auto size=D2D1::SizeU(UINT(std::ceil(rail*uiScale)),UINT(std::ceil(34*uiScale)));
            if (!rowImage || rowImage->GetPixelSize().width!=size.width || rowImage->GetPixelSize().height!=size.height) {
                const auto properties=D2D1::BitmapProperties1(D2D1_BITMAP_OPTIONS_TARGET,
                    D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,D2D1_ALPHA_MODE_PREMULTIPLIED),uiScale*96,uiScale*96);
                rowImage.Reset();
                Check(draw->CreateBitmap(size,nullptr,0,&properties,&rowImage));
            }
            draw->SetTarget(rowImage.Get());
            draw->SetDpi(uiScale*96,uiScale*96);
            draw->BeginDraw();
            draw->Clear(D2D1::ColorF(0,0,0,0));
            draw->SetTransform(D2D1::Matrix3x2F::Translation(0,-ToolbarHeight));
            PaintContextRow(rail);
            draw->SetTransform(D2D1::Matrix3x2F::Identity());
            const auto result=draw->EndDraw();
            draw->SetTarget(nullptr);
            Check(result);
        } else rowImage.Reset();
        SyncMotion();
    }
    void DrawRowMotion(float rail) {
        auto draw=graphics.draw.Get();
        const auto now=motion::Time();
        const auto paint=[&](ID2D1Bitmap1* bitmap,motion::RowFrame frame) {
            if (!bitmap || frame.opacity<=0) return;
            const float y=ToolbarHeight+float(frame.y);
            draw->DrawBitmap(bitmap,{0,y,rail,y+34},float(frame.opacity),D2D1_INTERPOLATION_MODE_LINEAR);
        };
        draw->PushAxisAlignedClip({0,ToolbarHeight,rail,ToolbarHeight+34},D2D1_ANTIALIAS_MODE_ALIASED);
        paint(rowImage.Get(),rowEntering ? motion::RowArriving(now-rowSince) : motion::RowFrame{0,1});
        paint(rowGhost.Get(),motion::RowLeaving(now-ghostSince));
        draw->PopAxisAlignedClip();
    }
    void PaintContextRow(float rail) {
        if (!Context()) return;
        auto& g=graphics;
        if (const auto box=ContextButton(rail+RailWidth)) {
            if (hover==ContextStyleId) g.Round(*box,6,ui::Hairline);
            ui::Glyph(g,Icon::More,*box,16,ui::Ink);
            if (keyboardChip==ContextStyleId) ui::Outline(g,*box,6,ui::Accent);
        }
        const auto activeTool=ActiveTool();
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
        const float propertiesOffset=activeTool==Arrow ? ArrowPropertiesOffset(rail) : 0;
        if (colorable) {
            for (size_t i = 0; i < std::size(Palette); ++i) {
                const float x=propertiesOffset+14+26*float(i);
                if (color == Palette[i]) ui::Outline(g,{x-3,ToolbarHeight+5,x+23,ToolbarHeight+30},12,ui::Ink);
                g.Round({x,ToolbarHeight+8,x+20,ToolbarHeight+27},10,D2D1::ColorF(Palette[i]));
            }
        }
        const std::wstring props[]{L"Stroke " + (stroke ? std::to_wstring(int(stroke)) : L"Auto"),
            L"Font " + std::to_wstring(font), L"Radius " + std::to_wstring(radius),
            head == 2 ? L"Arrow both" : head ? L"Arrow end" : L"No arrowhead", L"Counter " + std::to_wstring(counter)};
        for (size_t i = 0; i < std::size(props); ++i) {
            if (!PropertyVisible(activeTool,i)) continue;
            const float x=propertiesOffset+(activeTool==Arrow ? (i==0 ? ArrowStrokeX : ArrowHeadX) : 178+90*float(i));
            if (x+86>rail-43) continue;
            g.Round({x,ToolbarHeight+4,x+86,ToolbarHeight+31},6,ui::Field);
            ui::Text(g,props[i],{x+7,ToolbarHeight+4,x+86,ToolbarHeight+31},chromeText.Get());
        }
        if (activeTool==Arrow) {
            const float x=propertiesOffset+ArrowPatternX;
            constexpr PCWSTR patterns[]{L"Solid",L"Dashed",L"Dotted"};
            const auto style=picked<Current().marks.size() ? Current().marks[picked].pattern : pattern;
            g.Round({x,ToolbarHeight+4,x+78,ToolbarHeight+31},6,ui::Field);
            ui::Text(g,patterns[std::min(style,2u)],{x+7,ToolbarHeight+4,x+78,ToolbarHeight+31},chromeText.Get());
        }
    }
    static bool PropertyVisible(Tool tool, size_t property) {
        switch (property) {
        case 0: return IsInk(tool) || tool==Rectangle || tool==Ellipse || tool==Line || tool==Arrow ||
            tool==Cloud || IsPath(tool);
        case 1: return HasText(tool);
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
        Scene(Current(), !pinned,true,width,height);
        if (!pinned) {
            auto bounds = Bounds(Current());
            const float rule = 1 / zoom;
            ui::Outline(graphics,{bounds.left-rule,bounds.top-rule,bounds.right+rule,bounds.bottom+rule},0,ui::Hairline);
        }
        draw->SetTransform(D2D1::Matrix3x2F::Identity());
        if (selectionMode==TextSelectId) {
            const auto bounds=ViewBounds();
            const auto [first,last]=std::minmax(textAnchor,textFocus);
            for (int i=0;i<int(textWords.size());++i) {
                const auto r=textWords[i].bounds;
                graphics.Fill({offset.x+(r.left+bounds.left)*zoom,offset.y+(r.top+bounds.top)*zoom,
                    offset.x+(r.right+bounds.left)*zoom,offset.y+(r.bottom+bounds.top)*zoom},
                    D2D1::ColorF(0x0A84FF,first>=0 && i>=first && i<=last ? .44f : .14f));
            }
        } else if (selectionPath.size()>1) {
            if (selectionMode==MarqueeId || selectionMode==RedactWordsId) {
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
        const auto size = target->GetSize();
        if (window) PrepareRowMotion(size.width/uiScale-RailWidth);
        draw->SetTarget(target.Get());
        draw->SetDpi(uiScale*96,uiScale*96);
        draw->BeginDraw();
        try { View(size.width/uiScale,size.height/uiScale); }
        catch (...) {
            draw->EndDraw();
            draw->SetTarget(nullptr);
            draw->SetDpi(96,96);
            throw;
        }
        const auto result=draw->EndDraw();
        draw->SetTarget(nullptr);
        draw->SetDpi(96,96);
        Check(result);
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
    std::pair<Image,std::wstring> DragImage() {
        SYSTEMTIME now{};
        GetLocalTime(&now);
        return {Flatten(sanitizedExport),CaptureFilename(Settings().name,L"capture",L".png",now)};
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

using namespace winrt::Windows::Data::Json;
constexpr PCWSTR Kinds[]{L"",L"",L"freehand",L"highlighter",L"rectangle",L"ellipse",L"line",L"curvedArrow",
    L"rectangle",L"text",L"callout",L"counter",L"redact",L"redact",L"redact",L"",
    L"polygon",L"polyline",L"",L"",L"counter",L"spotlight",L"magnifier",L"image",L"redact",L"redact",L"redact",L"redact",L"emoji"};
JsonArray Numbers(std::initializer_list<double> values) {
    JsonArray out;
    for (double value : values) out.Append(JsonValue::CreateNumberValue(value));
    return out;
}
void Number(JsonObject const& out, PCWSTR key, double value) { out.SetNamedValue(key,JsonValue::CreateNumberValue(value)); }
void TextValue(JsonObject const& out, PCWSTR key, winrt::hstring const& value) {
    out.SetNamedValue(key, JsonValue::CreateStringValue(value));
}
#ifdef WINSHOT_USE_RUST_CORE
struct Project {
    winshot_project_handle* value{};
    ~Project() { winshot_project_free(value); }
};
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
#endif
JsonArray WriteMarks(const Editor& editor,const Document& doc,auto storeImage) {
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
        if (mark.fillPattern) Number(item,L"nativeFillPattern",mark.fillPattern);
        if (mark.fixedTextBox) item.SetNamedValue(L"nativeFixedTextBox",JsonValue::CreateBooleanValue(true));
        if (HasText(mark.tool)) {
            const auto& t=mark.textStyle;
            item.SetNamedValue(L"nativeTextStyle",Numbers({double(t.family),double(t.flags),
                double(t.horizontal),double(t.vertical)}));
            if (t.fill) Number(item,L"nativeTextFill",*t.fill);
        }
        if (mark.tip) item.SetNamedValue(L"nativeTip",Numbers({mark.tip->x,mark.tip->y}));
        if (mark.knee) item.SetNamedValue(L"nativeKnee",Numbers({mark.knee->x,mark.knee->y}));
        if (mark.pattern) Number(item,L"nativePattern",mark.pattern);
        if (mark.opacity!=1) Number(item,L"nativeOpacity",mark.opacity);
        if (mark.sample) item.SetNamedValue(L"nativeSample",Numbers({mark.sample->x,mark.sample->y}));
        Number(item,L"nativeRadius",mark.radius);
        Number(item,L"nativeStep",mark.step);
        if (mark.series) Number(item,L"nativeCounterSeries",mark.series);
        if (mark.angle) Number(item,L"nativeMarkAngle",mark.angle);
        if (!mark.curves.empty()) {
            JsonArray curves;
            for (const auto& c : mark.curves)
                curves.Append(Numbers({c.point1.x,c.point1.y,c.point2.x,c.point2.y}));
            item.SetNamedValue(L"nativeCurves",curves);
        }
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
        if (mark.layer) Number(item,L"image",static_cast<double>(storeImage(*mark.layer)));
        annotations.Append(item);
    }
    return annotations;
}
#ifdef WINSHOT_USE_RUST_CORE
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
    Number(root,L"nativeBackdropColor",doc.background.color);
    root.SetNamedValue(L"nativeBackdropFrame",Numbers({doc.background.inset,doc.background.frame}));
    JsonArray starts;
    for (const auto& series : doc.counterStarts) for (int value : series) starts.Append(JsonValue::CreateNumberValue(value));
    root.SetNamedValue(L"nativeCounterStarts",starts);
    const auto storeImage=[&](const Image& bitmap) {
        auto layer=bitmap;
        Premultiply(layer,true);
        uint32_t index{};
        if (winshot_project_add_image(project.value,CoreImage(layer),&index)!=WINSHOT_OK) Check(E_FAIL);
        return index;
    };
    if (doc.background.wallpaper) Number(root,L"nativeWallpaperImage",storeImage(*doc.background.wallpaper));
    const auto annotations=WriteMarks(editor,doc,storeImage);
    root.SetNamedValue(L"annotations",annotations);
    const auto json = winrt::to_string(root.Stringify());
    CoreBuffer saved;
    if (winshot_project_set_schema(project.value,reinterpret_cast<const BYTE*>(json.data()),json.size()) != WINSHOT_OK ||
        winshot_project_save(project.value,&saved.value) != WINSHOT_OK) Check(E_FAIL);
    return {saved.value.data,saved.value.data+saved.value.len};
}
#endif
double number(JsonObject const& object, PCWSTR key, double fallback, double min, double max) {
    const double value=object.GetNamedNumber(key,fallback);
    if (!std::isfinite(value) || value<min || value>max) Check(E_INVALIDARG);
    return value;
}
float coord(JsonArray const& array,uint32_t i) {
    const double value=array.GetNumberAt(i);
    if (!std::isfinite(value) || std::abs(value)>65536) Check(E_INVALIDARG);
    return float(value);
}
void ReadMarks(Editor& editor,Document& next,const JsonArray& annotations,auto restoreImage) {
    for (const auto& entry : annotations) {
        const auto item = entry.GetObject();
        const auto name = item.GetNamedString(L"type",L"");
        Tool kind{};
        if (item.HasKey(L"nativeTool"))
            kind = Tool(int(number(item,L"nativeTool",0,2,Emoji)));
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
        if (kind==Polyline && item.HasKey(L"nativeCurves")) {
            const auto curves=item.GetNamedArray(L"nativeCurves");
            if (curves.Size()+1!=mark.points.size()) Check(E_INVALIDARG);
            for (unsigned i=0;i<curves.Size();++i) {
                const auto c=curves.GetArrayAt(i);
                mark.curves.push_back({{coord(c,0),coord(c,1)},{coord(c,2),coord(c,3)},mark.points[i+1]});
            }
        }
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
        mark.series=unsigned(number(item,L"nativeCounterSeries",0,0,3));
        if (!IsRedaction(kind) && kind!=Magnifier && kind!=Spotlight)
            mark.angle=float(number(item,L"nativeMarkAngle",0,-360,360));
        mark.head = int(number(item,L"nativeHead",1,0,2));
        mark.smooth=item.GetNamedBoolean(L"nativeSmooth",true);
        mark.filled=CanFill(kind) && item.GetNamedBoolean(L"nativeFilled",false);
        mark.fillPattern=unsigned(number(item,L"nativeFillPattern",0,0,1));
        mark.fixedTextBox=item.GetNamedBoolean(L"nativeFixedTextBox",false) &&
            mark.points.size()>1 && mark.points.front().x!=mark.points.back().x &&
            mark.points.front().y!=mark.points.back().y;
        if (item.HasKey(L"nativeTextStyle")) {
            const auto t=item.GetNamedArray(L"nativeTextStyle");
            mark.textStyle={unsigned(std::clamp(coord(t,0),0.f,3.f)),
                unsigned(std::clamp(coord(t,1),0.f,15.f)),unsigned(std::clamp(coord(t,2),0.f,2.f)),
                unsigned(std::clamp(coord(t,3),0.f,2.f))};
        }
        if (item.HasKey(L"nativeTextFill")) mark.textStyle.fill=uint32_t(number(item,L"nativeTextFill",0,0,0xFFFFFF));
        const auto readPoint=[&](PCWSTR key,std::optional<D2D1_POINT_2F>& dest) {
            if (!item.HasKey(key)) return;
            const auto p=item.GetNamedArray(key);
            dest=D2D1_POINT_2F{coord(p,0),coord(p,1)};
        };
        readPoint(L"nativeTip",mark.tip);
        readPoint(L"nativeKnee",mark.knee);
        mark.pattern=unsigned(number(item,L"nativePattern",0,0,2));
        mark.opacity=float(number(item,L"nativeOpacity",1,0,1));
        if (item.HasKey(L"nativeSample")) {
            const auto sample=item.GetNamedArray(L"nativeSample");
            mark.sample=D2D1_POINT_2F{coord(sample,0),coord(sample,1)};
        }
        mark.font = int(number(item,L"fontSize",20,6,140));
        const auto color = winrt::to_string(item.GetNamedString(L"color",L"#FA3B47"));
#ifdef WINSHOT_USE_RUST_CORE
        winshot_rgba rgba{};
        if (winshot_color_parse(reinterpret_cast<const BYTE*>(color.data()),color.size(),&rgba) == WINSHOT_OK)
            mark.color = DWORD(rgba.r)<<16 | DWORD(rgba.g)<<8 | rgba.b;
#else
        if (color.size()==7 && color.front()=='#') {
            char* end{};
            const auto rgb=strtoul(color.c_str()+1,&end,16);
            if (end==color.c_str()+color.size() && rgb<=0xFFFFFF) mark.color=rgb;
        }
#endif
        if (kind == ImageLayer) {
            mark.layer = std::make_shared<Image>(restoreImage(int(number(item,L"image",0,0,9999))));
            mark.bitmap = editor.MakeBitmap(*mark.layer);
        }
        next.marks.push_back(std::move(mark));
    }
}

UINT MarkClipboardFormat() { return RegisterClipboardFormatW(L"WinShot X Editable Marks v1"); }
bool WriteMarksClipboard(HWND owner,Editor& editor,bool cut) {
    const auto& before=editor.Current();
    Document selected;
    selected.croppedSource=before.croppedSource;
    for (size_t i=0;i<before.marks.size();++i) if (editor.IsSelected(before,i)) {
        if (cut && before.marks[i].locked) return false;
        selected.marks.push_back(before.marks[i]);
    }
    if (selected.marks.empty()) return false;
    std::vector<const Image*> images;
    const auto marks=WriteMarks(editor,selected,[&](const Image& image) {
        images.push_back(&image);
        return images.size()-1;
    });
    const auto json=winrt::to_string(marks.Stringify());
    size_t size=2*sizeof(uint32_t)+json.size();
    if (json.size()>4*1024*1024 || marks.Size()>2048 || images.size()>256) Check(E_INVALIDARG);
    for (const auto* image : images) {
        size+=2*sizeof(uint32_t)+image->pixels.size();
        if (size>128*1024*1024) Check(E_INVALIDARG);
    }
    const auto format=MarkClipboardFormat();
    if (!format) Check(E_FAIL);
    const auto memory=GlobalAlloc(GMEM_MOVEABLE,size);
    if (!memory) Check(E_OUTOFMEMORY);
    auto* dst=static_cast<BYTE*>(GlobalLock(memory));
    if (!dst) { GlobalFree(memory); Check(E_OUTOFMEMORY); }
    const auto append=[&](const void* data,size_t bytes) { memcpy(dst,data,bytes); dst+=bytes; };
    const uint32_t header[]{uint32_t(json.size()),uint32_t(images.size())};
    append(header,sizeof(header));
    append(json.data(),json.size());
    for (const auto* image : images) {
        const uint32_t dimensions[]{image->width,image->height};
        append(dimensions,sizeof(dimensions));
        append(image->pixels.data(),image->pixels.size());
    }
    GlobalUnlock(memory);
    if (!OpenClipboard(owner)) { GlobalFree(memory); Check(E_FAIL); }
    const bool stored=EmptyClipboard() && SetClipboardData(format,memory);
    CloseClipboard();
    if (!stored) { GlobalFree(memory); Check(E_FAIL); }
    if (cut) {
        auto doc=before;
        for (size_t i=doc.marks.size();i>0;--i)
            if (editor.IsSelected(before,i-1)) doc.marks.erase(doc.marks.begin()+i-1);
        editor.picked=SIZE_MAX;
        editor.Save(std::move(doc));
    }
    return true;
}
bool PasteMarksClipboard(HWND owner,Editor& editor) {
    const auto format=MarkClipboardFormat();
    if (!IsClipboardFormatAvailable(format)) return false;
    std::vector<BYTE> payload;
    {
        if (!OpenClipboard(owner)) Check(E_FAIL);
        struct Close { ~Close() { CloseClipboard(); } } close;
        const auto memory=GetClipboardData(format);
        const auto size=GlobalSize(memory);
        if (!size || size>128*1024*1024) Check(E_INVALIDARG);
        const auto* bytes=static_cast<const BYTE*>(GlobalLock(memory));
        if (!bytes) Check(E_FAIL);
        struct Unlock { HANDLE memory; ~Unlock() { GlobalUnlock(memory); } } unlock{memory};
        payload.assign(bytes,bytes+size);
    }
    std::span<const BYTE> bytes(payload);
    const auto take=[&](size_t count) {
        if (count>bytes.size()) Check(E_INVALIDARG);
        const auto out=bytes.first(count);
        bytes=bytes.subspan(count);
        return out;
    };
    const auto integer=[&] {
        uint32_t value{};
        memcpy(&value,take(sizeof(value)).data(),sizeof(value));
        return value;
    };
    const auto length=integer(), count=integer();
    if (length>4*1024*1024 || count>256) Check(E_INVALIDARG);
    const auto json=take(length);
    const auto marks=JsonArray::Parse(winrt::to_hstring(std::string_view(reinterpret_cast<const char*>(json.data()),json.size())));
    if (!marks.Size() || marks.Size()>2048) Check(E_INVALIDARG);
    std::vector<Image> images;
    for (uint32_t i=0;i<count;++i) {
        const auto w=integer(), h=integer();
        if (!w || !h || w>16384 || h>16384) Check(E_INVALIDARG);
        const auto raster=take(4ull*w*h);
        images.push_back({w,h,{raster.begin(),raster.end()}});
    }
    Document pasted;
    ReadMarks(editor,pasted,marks,[&](int index) { return images.at(size_t(index)); });
    auto doc=editor.Current();
    unsigned maximum{};
    for (const auto& mark : doc.marks) maximum=std::max(maximum,mark.group);
    std::map<unsigned,unsigned> groups;
    const auto first=doc.marks.size();
    for (auto& mark : pasted.marks) {
        if (mark.group && !groups.contains(mark.group)) {
            if (maximum==UINT_MAX) Check(E_INVALIDARG);
            groups.emplace(mark.group,++maximum);
        }
        if (mark.group) mark.group=groups.at(mark.group);
        TranslateMark(mark,12,12);
        if (mark.sample) { mark.sample->x+=12; mark.sample->y+=12; }
        mark.words.reset();
        doc.marks.push_back(std::move(mark));
    }
    editor.Save(std::move(doc));
    editor.tool=SelectTool;
    editor.picked=first;
    if (pasted.marks.size()>1)
        for (size_t i=0;i<pasted.marks.size();++i) editor.groupDraft.push_back(first+i);
    return true;
}

#ifdef WINSHOT_USE_RUST_CORE
void LoadProject(Editor& editor, Project& project) {
    CoreBuffer schema;
    if (winshot_project_schema(project.value,&schema.value) != WINSHOT_OK) Check(E_FAIL);
    const auto root = JsonObject::Parse(winrt::to_hstring(
        std::string_view(reinterpret_cast<const char*>(schema.value.data),schema.value.len)));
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
    next.background.color=uint32_t(number(root,L"nativeBackdropColor",0xFFFFFF,0,0xFFFFFF));
    if (root.HasKey(L"nativeWallpaperImage")) {
        const int imageIndex=int(number(root,L"nativeWallpaperImage",0,0,9999));
        next.background.wallpaper=std::make_shared<Image>(ProjectImage(project,imageIndex));
        next.background.wallpaperBitmap=editor.MakeBitmap(*next.background.wallpaper);
    }
    if (root.HasKey(L"nativeCounterStarts")) {
        const auto starts=root.GetNamedArray(L"nativeCounterStarts");
        for (unsigned i=0;i<8;++i) next.counterStarts[i/4][i%4]=int(std::clamp(coord(starts,i),1.f,999.f));
    }
    if (root.HasKey(L"nativeBackdropFrame")) {
        const auto frame=root.GetNamedArray(L"nativeBackdropFrame");
        next.background.inset=std::clamp(coord(frame,0),0.f,64.f);
        next.background.frame=std::clamp(coord(frame,1),0.f,64.f);
    }
    ReadMarks(editor,next,root.GetNamedArray(L"annotations"),[&](int index) { return ProjectImage(project,index); });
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

constexpr SIZE ComposerSize{1060,650};
constexpr float ComposerRail=280;
struct ComposerSwatch { PCWSTR name; unsigned first,last; };
constexpr ComposerSwatch ComposerGradients[]{
    {L"Azure",0x0A84FF,0x64D2FF},{L"Deep Ocean",0x0F2027,0x2C5364},
    {L"Purple Haze",0xCC2B5E,0x753A88},{L"Lavender",0x9796F0,0xFBC7D4},
    {L"Sunset",0xFF512F,0xF09819},{L"Dusk",0x355C7D,0xC06C84},
    {L"Emerald",0x11998E,0x38EF7D},{L"Aurora",0x43CEA2,0x185A9D},
    {L"Graphite",0x232526,0x414345},{L"Mesh",0x6448B5,0xE8B969},
    {L"Peach",0xFFD3A5,0xFD6585},{L"Mint",0xA8FF78,0x78FFD6},
    {L"Cobalt",0x141E30,0x243B55},{L"Blush",0xF6D5F7,0xFBE9D7},
    {L"Ember",0x870000,0x190A05},{L"Citrus",0xFDC830,0xF37335},
    {L"Slate",0x3E5151,0xDECBA4},{L"Ultraviolet",0x654EA3,0xEAAFC8},
    {L"Ice",0xE0EAFC,0xCFDEF3},{L"Nebula",0x2B1055,0xFF61A6}
};
constexpr unsigned ComposerSolids[]{0xFFFFFF,0xF2F2F7,0xD1D1D6,0x8E8E93,0x3A3A3C,0x1E1E1E,
    0x000000,0x0A84FF,0x5AC8FA,0x34C759,0x30D158,0xFFD60A,0xFF9F0A,0xFF453A,0xFF375F,
    0xAF52DE,0x5E5CE6,0x64D2FF};

struct Composer {
    Editor& editor;
    Document draft=editor.Current();
    Graphics graphics;
    Image output, pixels;
    std::vector<std::pair<D2D1_RECT_F,std::function<void(HWND)>>> hits;
    std::wstring style=L"Custom";
    bool apply{};

    void Gradient(size_t index) {
        const auto& swatch=ComposerGradients[index];
        constexpr unsigned size=192;
        auto image=std::make_shared<Image>(Image{size,size,std::vector<BYTE>(size*size*4,255)});
        for (unsigned y=0;y<size;++y) for (unsigned x=0;x<size;++x) {
            const float mix=float(x+y)/(2*(size-1));
            auto dest=image->pixels.data()+4*(y*size+x);
            for (unsigned i=0;i<3;++i)
                dest[i]=BYTE(std::lround(BYTE(swatch.first>>(8*i))*(1-mix)+BYTE(swatch.last>>(8*i))*mix));
        }
        draft.background.wallpaper=std::move(image);
        draft.background.wallpaperBitmap=editor.MakeBitmap(*draft.background.wallpaper);
        draft.background.gradient=false;
        if (!draft.background.padding) draft.background.padding=64;
        style=swatch.name;
    }

    void Refresh(HWND hwnd) {
        output=editor.Flatten(editor.sanitizedExport,&draft);
        auto preview=ImageBitmap(graphics,output);
        const auto text=ui::Format(graphics,13),muted=ui::Format(graphics,12),center=ui::Format(graphics,13,true);
        hits.clear();
        pixels=RenderPixels(graphics,editor.device.Get(),ComposerSize.cx,ComposerSize.cy,[&] {
            auto& g=graphics;
            g.draw->Clear(D2D1::ColorF(0x1C1C1D));
            g.Fill({0,0,ComposerRail,650},D2D1::ColorF(0x252526));
            const auto label=[&](std::wstring_view value,float y) {
                ui::Text(g,value,{14,y,263,y+22},muted.Get(),ui::Muted);
            };
            const auto button=[&](D2D1_RECT_F box,std::wstring_view title,std::function<void(HWND)> action,
                D2D1_COLOR_F color=ui::Raised) {
                g.Round(box,6,color);
                ui::Text(g,title,box,center.Get());
                hits.emplace_back(box,std::move(action));
            };
            const auto tile=[&](D2D1_RECT_F box,unsigned a,unsigned b,std::function<void(HWND)> action) {
                const D2D1_GRADIENT_STOP stops[]{{0,D2D1::ColorF(a)},{1,D2D1::ColorF(b)}};
                ComPtr<ID2D1GradientStopCollection> colors;
                ComPtr<ID2D1LinearGradientBrush> brush;
                Check(g.draw->CreateGradientStopCollection(stops,2,&colors));
                Check(g.draw->CreateLinearGradientBrush({{box.left,box.top},{box.right,box.bottom}},colors.Get(),&brush));
                g.draw->FillRoundedRectangle(D2D1::RoundedRect(box,4,4),brush.Get());
                hits.emplace_back(box,std::move(action));
            };
            ui::Text(g,L"Background",{14,8,262,42},text.Get());
            label(style,45);
            button({15,72,260,107},L"None",[&](HWND) { draft.background={}; style=L"None"; });
            label(L"Gradients",119);
            for (size_t i=0;i<std::size(ComposerGradients);++i) {
                const float x=16+50.f*float(i%4),y=147+37.f*float(i/4);
                const auto& item=ComposerGradients[i];
                const D2D1_RECT_F box{x,y,x+38,y+25};
                tile(box,item.first,item.last,[&,i](HWND){Gradient(i);});
                if (style==item.name) ui::Outline(g,{x-2,y-2,x+40,y+27},6,ui::Ink);
            }
            label(L"Plain color",331);
            for (size_t i=0;i<std::size(ComposerSolids);++i) {
                const float x=17+27.f*float(i%9),y=358+27.f*float(i/9);
                const auto color=ComposerSolids[i];
                const D2D1_RECT_F box{x,y,x+19,y+19};
                g.Round(box,9,D2D1::ColorF(color));
                ui::Outline(g,box,9,ui::Muted);
                hits.emplace_back(box,[&,color](HWND) {
                    auto& bg=draft.background;
                    bg.wallpaper.reset(); bg.wallpaperBitmap.Reset(); bg.gradient=false; bg.color=color;
                    if (!bg.padding) bg.padding=64;
                    style=L"Plain color";
                });
            }
            label(L"Layout",417);
            const auto step=[&](float y,PCWSTR name,float& value,int delta,int limit) {
                label(std::wstring(name)+L"  "+std::to_wstring(int(value))+L" px",y);
                button({182,y,216,y+23},L"-",[&value,delta](HWND){value=std::max(0.f,value-delta);});
                button({224,y,258,y+23},L"+",[&value,delta,limit](HWND){value=std::min(float(limit),value+delta);});
            };
            step(443,L"Padding",draft.background.padding,8,200);
            step(474,L"Inset",draft.background.inset,4,64);
            button({14,506,135,534},draft.background.shadow ? L"Shadow on" : L"Shadow off",
                [&](HWND) { draft.background.shadow=!draft.background.shadow; });
            constexpr float aspects[]{0,1,4.f/3,16.f/9,9.f/16};
            constexpr PCWSTR names[]{L"Auto",L"1:1",L"4:3",L"16:9",L"9:16"};
            size_t next=0;
            for (size_t i=0;i<std::size(aspects);++i) if (draft.background.aspect==aspects[i]) next=(i+1)%std::size(aspects);
            button({141,506,259,534},names[(next+std::size(aspects)-1)%std::size(aspects)],
                [&,next](HWND){draft.background.aspect=aspects[next];});
            button({14,546,134,575},L"Wallpaper...",[&](HWND owner) {
                wchar_t path[32768]{};
                OPENFILENAMEW dialog{sizeof(dialog)};
                dialog.hwndOwner=owner; dialog.lpstrFile=path; dialog.nMaxFile=DWORD(std::size(path));
                dialog.lpstrFilter=L"Image files\0*.png;*.jpg;*.jpeg;*.bmp;*.webp\0\0";
                dialog.Flags=OFN_FILEMUSTEXIST|OFN_NOCHANGEDIR|OFN_EXPLORER;
                if (!GetOpenFileNameW(&dialog)) return;
                auto& bg=draft.background;
                bg.wallpaper=std::make_shared<Image>(DecodeLocalImage(path));
                bg.wallpaperBitmap=editor.MakeBitmap(*bg.wallpaper);
                bg.gradient=false;
                if (!bg.padding) bg.padding=64;
                style=L"Wallpaper";
            });
            button({141,546,258,575},L"Apply",[&](HWND window){apply=true; DestroyWindow(window);});
            g.Fill({0,591,ComposerRail,592},ui::Hairline);
            label(std::to_wstring(output.width)+L" x "+std::to_wstring(output.height)+L" px",610);
            button({109,604,168,634},L"Copy",[&](HWND window){CopyImage(window,output);});
            button({178,604,259,634},L"Save as...",[&](HWND window){SaveFlatImage(window,output);},ui::Primary);
            const float fit=std::min(724.f/output.width,576.f/output.height);
            const float width=output.width*fit,height=output.height*fit;
            const float x=ComposerRail+(ComposerSize.cx-ComposerRail-width)/2;
            const float y=(ComposerSize.cy-height)/2;
            g.draw->DrawBitmap(preview.Get(),{x,y,x+width,y+height},1,D2D1_INTERPOLATION_MODE_HIGH_QUALITY_CUBIC);
        });
        InvalidateRect(hwnd,nullptr,FALSE);
    }
};

LRESULT CALLBACK ComposerProc(HWND hwnd,UINT message,WPARAM wp,LPARAM lp) {
    if (message==WM_NCCREATE)
        SetWindowLongPtrW(hwnd,GWLP_USERDATA,LPARAM(reinterpret_cast<CREATESTRUCTW*>(lp)->lpCreateParams));
    const auto composer=reinterpret_cast<Composer*>(GetWindowLongPtrW(hwnd,GWLP_USERDATA));
    if (!composer) return DefWindowProcW(hwnd,message,wp,lp);
    if (message==WM_LBUTTONUP) {
        RECT client{};
        GetClientRect(hwnd,&client);
        const D2D1_POINT_2F point{GET_X_LPARAM(lp)*float(ComposerSize.cx)/Width(client),
            GET_Y_LPARAM(lp)*float(ComposerSize.cy)/Height(client)};
        for (const auto& [box,action] : composer->hits) if (ui::Contains(box,point)) {
            const auto invoke=action;
            try { invoke(hwnd); if (IsWindow(hwnd)) composer->Refresh(hwnd); }
            catch (...) { MessageBoxW(hwnd,L"WinShot X could not update the background.",L"Background Composer",MB_ICONWARNING); }
            break;
        }
        return 0;
    }
    if (message==WM_KEYDOWN && (wp==VK_ESCAPE || wp==VK_RETURN)) {
        composer->apply=wp==VK_RETURN;
        DestroyWindow(hwnd);
        return 0;
    }
    if (message==WM_PAINT) {
        PAINTSTRUCT paint{};
        const auto dc=BeginPaint(hwnd,&paint);
        RECT client{};
        GetClientRect(hwnd,&client);
        const auto& image=composer->pixels;
        if (image.width) {
            const BITMAPINFO bitmap{{sizeof(BITMAPINFOHEADER),LONG(image.width),-LONG(image.height),1,32,BI_RGB}};
            StretchDIBits(dc,0,0,Width(client),Height(client),0,0,image.width,image.height,
                image.pixels.data(),&bitmap,DIB_RGB_COLORS,SRCCOPY);
        }
        EndPaint(hwnd,&paint);
        return 0;
    }
    return DefWindowProcW(hwnd,message,wp,lp);
}
void ComposeBackground(HWND hwnd,Editor& e) {
    Composer composer{e};
    composer.graphics.Open(e.device.Get());
    composer.graphics.Text();
    const auto& bg=composer.draft.background;
    if (!bg.padding && !bg.inset && !bg.frame && !bg.aspect && !bg.shadow && !bg.gradient && !bg.wallpaper) {
        composer.Gradient(0);
        composer.draft.background.shadow=true;
    }
    const auto instance=GetModuleHandleW(nullptr);
    constexpr PCWSTR name=L"WinShotX.Native.Background";
    const WNDCLASSW cls{0,ComposerProc,0,0,instance,nullptr,LoadCursorW(nullptr,IDC_ARROW),nullptr,nullptr,name};
    if (!RegisterClassW(&cls) && GetLastError()!=ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromWindow(hwnd,MONITOR_DEFAULTTONEAREST),&monitor)) Check(E_FAIL);
    const DWORD style=WS_CAPTION|WS_SYSMENU;
    RECT size{0,0,ComposerSize.cx,ComposerSize.cy};
    const auto dpi=GetDpiForWindow(hwnd);
    AdjustWindowRectExForDpi(&size,style,FALSE,0,dpi);
    const float fit=std::min({dpi/96.f,float(Width(monitor.rcWork))/Width(size),float(Height(monitor.rcWork))/Height(size)});
    const int width=int(Width(size)*fit),height=int(Height(size)*fit);
    const int x=monitor.rcWork.left+(Width(monitor.rcWork)-width)/2,y=monitor.rcWork.top+(Height(monitor.rcWork)-height)/2;
    const auto window=CreateWindowExW(WS_EX_DLGMODALFRAME,name,L"Background Composer",style,
        x,y,width,height,hwnd,nullptr,instance,&composer);
    if (!window) Check(E_FAIL);
    struct Cleanup {
        HWND window,owner;
        ~Cleanup() { if (IsWindow(window)) DestroyWindow(window); EnableWindow(owner,TRUE); SetActiveWindow(owner); }
    } cleanup{window,hwnd};
    composer.Refresh(window);
    ui::DarkTitle(window);
    EnableWindow(hwnd,FALSE);
    ShowWindow(window,SW_SHOW);
    MSG message{};
    while (IsWindow(window)) {
        const auto result=GetMessageW(&message,nullptr,0,0);
        if (result<=0) { if (!result) PostQuitMessage(int(message.wParam)); break; }
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    if (composer.apply) e.Save(std::move(composer.draft));
}
void ChangeBackground(HWND hwnd,Editor& e,UINT id,std::shared_ptr<Image> wallpaper={}) {
    auto doc = e.Current();
    auto& bg=doc.background;
    if (id >= PaddingBase && id < PaddingBase + std::size(PaddingValues)) bg.padding=PaddingValues[id-PaddingBase];
    else if (id >= AspectBase && id < AspectBase + std::size(AspectValues)) bg.aspect=AspectValues[id-AspectBase];
    else if (id==ShadowId) bg.shadow=!bg.shadow;
    else if (id==BgFrameId) bg.frame=bg.frame ? 0.f : 3.f;
    else if (id==BgInsetId) bg.inset=bg.inset ? 0.f : 8.f;
    else if (id==RemoveBackgroundId) bg={};
    else {
        if (id==BgColorId) {
            const auto color=ChooseRgb(hwnd,bg.color);
            if (!color) return;
            bg.color=*color;
        }
        bg.gradient=id==GradientId;
        if (id==BgWallpaperId) {
            if (!wallpaper) {
                wchar_t path[32768]{};
                if (!SystemParametersInfoW(SPI_GETDESKWALLPAPER,UINT(std::size(path)),path,0) || !*path)
                    Check(HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND));
                wallpaper=std::make_shared<Image>(DecodeLocalImage(path));
            }
            bg.wallpaperBitmap=e.MakeBitmap(*wallpaper);
        } else bg.wallpaperBitmap.Reset();
        bg.wallpaper=std::move(wallpaper);
    }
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

INT_PTR CALLBACK EditorShortcutDialog(HWND dialog,UINT message,WPARAM wp,LPARAM lp) {
    if (message==WM_INITDIALOG) {
        SetWindowLongPtrW(dialog,DWLP_USER,lp);
        for (const auto& binding : EditorBindings)
            SendDlgItemMessageW(dialog,IDC_EDITOR_SHORTCUT_ACTION,CB_ADDSTRING,0,LPARAM(binding.label));
        SendDlgItemMessageW(dialog,IDC_EDITOR_SHORTCUT_ACTION,CB_SETCURSEL,0,0);
    } else if (message!=WM_COMMAND) return FALSE;
    if (LOWORD(wp)==IDCANCEL) { EndDialog(dialog,0); return TRUE; }
    auto& prefs=*reinterpret_cast<EditorPreferences*>(GetWindowLongPtrW(dialog,DWLP_USER));
    const auto selected=SendDlgItemMessageW(dialog,IDC_EDITOR_SHORTCUT_ACTION,CB_GETCURSEL,0,0);
    if (selected<0 || size_t(selected)>=prefs.keys.size()) return FALSE;
    if (message==WM_COMMAND) {
        if (LOWORD(wp)==IDOK) {
            wchar_t key[32]{};
            GetDlgItemTextW(dialog,IDC_EDITOR_SHORTCUT_KEY,key,DWORD(std::size(key)));
            CharUpperBuffW(key,DWORD(wcslen(key)));
            const std::wstring_view text=key;
            const bool shift=text.starts_with(L"SHIFT+");
            const auto letter=text.substr(shift ? 6 : 0);
            if (!text.empty() && (letter.size()!=1 || letter.front()<L'A' || letter.front()>L'Z')) {
                MessageBeep(MB_ICONWARNING);
                SetFocus(GetDlgItem(dialog,IDC_EDITOR_SHORTCUT_KEY));
                return TRUE;
            }
            const auto newKey=letter.empty() ? 0u : unsigned(letter.front())|(shift ? ShiftKey : 0);
            if (newKey) for (auto& existing : prefs.keys) if (existing==newKey) existing=0;
            prefs.keys[size_t(selected)]=newKey;
        } else if (LOWORD(wp)==IDC_EDITOR_SHORTCUT_RESET) prefs.keys=EditorPreferences{}.keys;
        else if (LOWORD(wp)!=IDC_EDITOR_SHORTCUT_ACTION || HIWORD(wp)!=CBN_SELCHANGE) return FALSE;
    }
    std::wstring sheet=L"Copy image   Ctrl+C\r\nSave image   Ctrl+S\r\nUndo   Ctrl+Z\r\nRedo   Ctrl+Shift+Z\r\n";
    for (size_t i=0;i<prefs.keys.size();++i) {
        const auto label=EditorKeyLabel(prefs.keys[i]);
        sheet+=std::wstring(EditorBindings[i].label)+L"   "+(label.empty() ? L"Unassigned" : label)+L"\r\n";
    }
    SetDlgItemTextW(dialog,IDC_EDITOR_SHORTCUT_SHEET,sheet.c_str());
    SetDlgItemTextW(dialog,IDC_EDITOR_SHORTCUT_KEY,EditorKeyLabel(prefs.keys[size_t(selected)]).c_str());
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

constexpr UINT PinCommands[]{EditPinnedId,CopyId,SaveId,LockId,ClosePinId};
int PinRadius(HWND window,RECT client) {
    return std::min({MulDiv(10,GetDpiForWindow(window),96),int(Width(client))/2,int(Height(client))/2});
}
HRGN PinRegion(RECT client,int radius) {
    if (!radius) return CreateRectRgnIndirect(&client);
    return CreateRoundRectRgn(client.left,client.top,client.right,client.bottom,radius*2,radius*2);
}
void LayoutPin(Editor& pin) {
    RECT client{};
    if (!GetClientRect(pin.window,&client) || !Width(client) || !Height(client)) return;
    const UINT dpi=GetDpiForWindow(pin.window);
    if (pin.pinLayoutSize.cx==Width(client) && pin.pinLayoutSize.cy==Height(client) && pin.pinLayoutDpi==dpi) return;
    pin.pinLayoutSize={Width(client),Height(client)};
    pin.pinLayoutDpi=dpi;
    const auto radius=pin.pinCorners ? PinRadius(pin.window,client) : 0;
    if (radius) {
        const auto region=PinRegion(client,radius);
        if (region && !SetWindowRgn(pin.window,region,TRUE)) DeleteObject(region);
    }
    if (pin.pinShadow) {
        const int margin=std::max(1,ui::ShadowMargin(dpi));
        pin.pinShadowWindow.PresentShadow(pin.window,ui::PanelShadow({client,float(radius)},margin),margin,false);
    }
}
RECT PinBounds(RECT proposed, RECT work) {
    const auto scale=std::min({1.,double(Width(work))/Width(proposed),double(Height(work))/Height(proposed)});
    const int w=std::max(1,int(std::lround(Width(proposed)*scale)));
    const int h=std::max(1,int(std::lround(Height(proposed)*scale)));
    const int x=std::clamp(int(proposed.left),int(work.left),int(work.right)-w);
    const int y=std::clamp(int(proposed.top),int(work.top),int(work.bottom)-h);
    return {x,y,x+w,y+h};
}
void CheckPinWorkArea() {
    const RECT smaller{1200,40,1700,340};
    const auto fitted=PinBounds({1350,60,2350,560},smaller);
    if (fitted.left!=1200 || fitted.top!=60 || Width(fitted)!=500 || Height(fitted)!=250) Check(E_FAIL);
    const auto moved=PinBounds({1500,320,1700,420},smaller);
    if (moved.left!=1500 || moved.top!=240 || Width(moved)!=200 || Height(moved)!=100) Check(E_FAIL);
}
constexpr wchar_t PinGlyphs[]{L'\uE70F',L'\uE8C8',L'\uE74E',L'\uE72E',L'\uE711'};
constexpr UINT_PTR PinLockTimer=20;

RECT PinButtonBox(HWND hwnd,LONG width,size_t index) {
    const int step=std::min<LONG>(MulDiv(28,GetDpiForWindow(hwnd),96),width/LONG(std::size(PinCommands)));
    const int left=(width-step*int(std::size(PinCommands)))/2+step*int(index);
    return {left,6,left+step,6+step};
}
UINT PinHit(HWND hwnd,LONG width,POINT at,bool locked) {
    for (size_t i=locked ? 3 : 0;i<std::size(PinCommands);++i) {
        const auto box=PinButtonBox(hwnd,width,i);
        if (PtInRect(&box,at)) return PinCommands[i];
    }
    return 0;
}
void PaintPinToolbar(HWND hwnd,HDC dc,LONG width,bool locked) {
    const auto font=CreateFontW(-MulDiv(15,GetDpiForWindow(hwnd),96),0,0,0,FW_NORMAL,FALSE,FALSE,FALSE,
        DEFAULT_CHARSET,OUT_DEFAULT_PRECIS,CLIP_DEFAULT_PRECIS,ANTIALIASED_QUALITY,DEFAULT_PITCH,L"Segoe MDL2 Assets");
    const auto previous=SelectObject(dc,font);
    const auto brush=CreateSolidBrush(RGB(33,35,40));
    SetBkMode(dc,TRANSPARENT);
    SetTextColor(dc,RGB(247,249,252));
    for (size_t i=locked ? 3 : 0;i<std::size(PinCommands);++i) {
        auto box=PinButtonBox(hwnd,width,i);
        FillRect(dc,&box,brush);
        const auto glyph=locked && PinCommands[i]==LockId ? L'\uE785' : PinGlyphs[i];
        DrawTextW(dc,&glyph,1,&box,DT_CENTER|DT_VCENTER|DT_SINGLELINE|DT_NOPREFIX);
    }
    DeleteObject(brush);
    SelectObject(dc,previous);
    DeleteObject(font);
}

void BlendPin(HDC dc,int width,int height,double alpha,const auto& paint) {
    if (width<=0 || height<=0) return;
    const auto layer=CreateCompatibleDC(dc);
    if (!layer) return;
    const auto bitmap=CreateCompatibleBitmap(dc,width,height);
    if (bitmap) {
        const auto previous=SelectObject(layer,bitmap);
        BitBlt(layer,0,0,width,height,dc,0,0,SRCCOPY);
        paint(layer,RECT{0,0,width,height});
        AlphaBlend(dc,0,0,width,height,layer,0,0,width,height,
            {AC_SRC_OVER,0,BYTE(motion::Round(alpha*255)),0});
        SelectObject(layer,previous);
        DeleteObject(bitmap);
    }
    DeleteDC(layer);
}

LRESULT CALLBACK EditorProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto e = reinterpret_cast<Editor*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!e) return DefWindowProcW(hwnd, msg, wp, lp);
    auto redraw = [&] { InvalidateRect(hwnd, nullptr, FALSE); };
    auto clientPoint = [&] { return D2D1_POINT_2F{GET_X_LPARAM(lp)/e->uiScale,GET_Y_LPARAM(lp)/e->uiScale}; };
    auto point = [&] { return e->ToDocument(clientPoint()); };
    RECT client{};
    GetClientRect(hwnd,&client);
    const float width=client.right/e->uiScale,height=client.bottom/e->uiScale;
    const auto physical=[&](float value){return LONG(std::lround(value*e->uiScale));};
    const auto updatePinInput=[&] {
        POINT cursor{};
        GetCursorPos(&cursor);
        ScreenToClient(hwnd,&cursor);
        const bool inside=PtInRect(&client,cursor);
        const bool through=e->locked && (!inside || !PinHit(hwnd,client.right,cursor,true));
        const auto before=GetWindowLongPtrW(hwnd,GWL_EXSTYLE);
        auto style=before;
        if (through) style|=WS_EX_TRANSPARENT|WS_EX_LAYERED;
        else style&=~WS_EX_TRANSPARENT;
        if (style!=before) {
            SetWindowLongPtrW(hwnd,GWL_EXSTYLE,style);
            if (style&WS_EX_LAYERED) e->ApplyPinVisibility();
        }
        if (e->pinHover!=inside || e->pinImage.to!=(inside && e->locked ? .85 : 1))
            e->SetPinHover(inside);
    };
    const auto popup = [&](std::initializer_list<std::pair<UINT,PCWSTR>> items, POINT position) {
        const auto menu = CreatePopupMenu();
        for (const auto& [id,label] : items) AppendMenuW(menu,MF_STRING,id,label);
        position={physical(float(position.x)),physical(float(position.y))};
        ClientToScreen(hwnd,&position);
        const auto chosen = TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,position.x,position.y,0,hwnd,nullptr);
        DestroyMenu(menu);
        if (chosen) SendMessageW(hwnd,WM_COMMAND,chosen,0);
    };
    const auto chipMenu=[&](const Chip& chip) {
        const auto menu=CreatePopupMenu();
        if (!menu) Check(HRESULT_FROM_WIN32(GetLastError()));
        if (chip.id==ContextStyleId) {
            for (const auto& [id,label] : e->ContextCommands()) AppendMenuW(menu,MF_STRING,id,label);
        } else {
            const auto group=e->openGroup>=0 ? e->openGroup : GroupFor(e->tool);
            if (group>=0)
                for (const auto item : GroupTools[group]) AppendMenuW(menu,MF_STRING,ToolBase+item,ToolNames[item]);
            if (group==SelectGroup) {
                AppendMenuW(menu,MF_STRING,MarqueeId,L"Marquee selection");
                AppendMenuW(menu,MF_STRING,LassoId,L"Lasso selection");
                AppendMenuW(menu,MF_STRING,TextSelectId,L"Select text");
                AppendMenuW(menu,MF_STRING,RedactWordsId,L"Black out selected words");
            }
            AppendMenuW(menu,MF_STRING,BackgroundId,L"Add background");
        }
        POINT at{physical(chip.box.left),physical(chip.box.bottom)};
        ClientToScreen(hwnd,&at);
        if (chip.id==ContextStyleId) e->rowMenu=chip.id;
        const auto id=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY|TPM_WORKAREA,at.x,at.y,0,hwnd,nullptr);
        if (e->rowMenu) {
            e->rowGhost.Reset();
            e->rowEntering=false;
            e->rowMenu.reset();
            e->rowSignature=0;
            e->SyncMotion();
        }
        DestroyMenu(menu);
        if (id) SendMessageW(hwnd,WM_COMMAND,id,0);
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
            if (HasText(mark.tool) && mark.text.empty()) return;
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
    const auto textWord=[&](D2D1_POINT_2F screen,bool nearest) {
        const auto bounds=e->ViewBounds();
        const auto x=(screen.x-e->offset.x)/e->zoom-bounds.left;
        const auto y=(screen.y-e->offset.y)/e->zoom-bounds.top;
        int best=-1;
        float distance=FLT_MAX;
        for (int i=0;i<int(e->textWords.size());++i) {
            const auto r=e->textWords[i].bounds;
            const auto dx=std::max({float(r.left)-x,x-float(r.right),0.f});
            const auto dy=std::max({float(r.top)-y,y-float(r.bottom),0.f});
            const auto score=dx*dx+dy*dy;
            if (!score) return i;
            if (nearest && score<distance) { best=i; distance=score; }
        }
        return best;
    };
    const auto stopSelection=[&] {
        auto path=std::move(e->selectionPath);
        e->selectionPath.clear();
        ReleaseCapture();
        if (path.size()<2) return;
        if (e->selectionMode==TextSelectId) {
            if (e->textAnchor>=0) e->textFocus=textWord(path.back(),true);
        } else if (e->selectionMode==RedactWordsId) {
            e->selectionMode=0;
            if (!e->RedactWords(Box(e->ToDocument(path.front()),e->ToDocument(path.back()))))
                MessageBeep(MB_ICONINFORMATION);
        } else {
            const bool marquee=e->selectionMode==MarqueeId;
            const bool contained=path.back().x>=path.front().x;
            for (auto& vertex : path) vertex=e->ToDocument(vertex);
            e->SelectArea(path,marquee,contained,GetKeyState(VK_CONTROL)<0);
            e->selectionMode=0;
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
                if (PasteMarksClipboard(hwnd,*e)) { redraw(); return 0; }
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
            } else if (id==CopyMarksId || id==CutMarksId) {
                finish();
                if (!WriteMarksClipboard(hwnd,*e,id==CutMarksId) && id==CopyMarksId)
                    command(CopyId);
            } else if (id==AddVertexId || id==RemoveVertexId || id==CloudIntensityId || id==CurvePolylineId ||
                (id>=MarkAlphaBase && id<MarkAlphaBase+4)) {
                const bool opacity=id>=MarkAlphaBase && id<MarkAlphaBase+4;
                if (opacity) e->markOpacity=(id-MarkAlphaBase+1)/4.f;
                if (e->EditableSelection()) {
                    auto doc=e->Current();
                    auto& mark=doc.marks[e->picked];
                    if (opacity) mark.opacity=e->markOpacity;
                    else if (id==CloudIntensityId && mark.tool==Cloud) mark.radius=mark.radius>=32 ? 4 : mark.radius+4;
                    else if (id==CurvePolylineId && mark.tool==Polyline) {
                        if (!mark.curves.empty()) mark.curves.clear();
                        else for (size_t i=0;i+1<mark.points.size();++i) mark.curves.push_back(CurveThrough(mark.points,i));
                    }
                    else if (IsPath(mark.tool) && e->vertex>=0 && size_t(e->vertex)<mark.points.size()) {
                        auto& points=mark.points;
                        const auto i=size_t(e->vertex);
                        const auto next=i+1<points.size() ? i+1 : (mark.tool==Polygon ? 0 : i-1);
                        if (id==AddVertexId) {
                            e->vertex=int(std::min(i,next)+1);
                            if (!next && mark.tool==Polygon) e->vertex=int(points.size());
                            InsertPathVertex(mark,size_t(e->vertex));
                        } else if (points.size()>(mark.tool==Polygon ? 3u : 2u)) {
                            if (!mark.curves.empty()) {
                                const auto segment=std::min(i,mark.curves.size()-1);
                                if (i && i<mark.curves.size()) {
                                    mark.curves[i-1].point2=mark.curves[i].point2;
                                    mark.curves[i-1].point3=mark.curves[i].point3;
                                }
                                mark.curves.erase(mark.curves.begin()+segment);
                            }
                            points.erase(points.begin()+i);
                            e->vertex=-1;
                        }
                    }
                    e->Save(std::move(doc));
                }
            } else if ((id>=StrokePatternBase && id<StrokePatternBase+3) || (id>=FillBase && id<FillBase+3)) {
                finish();
                const bool fill=id>=FillBase;
                if (fill) { e->filled=id!=FillBase; e->fillPattern=id==FillBase+2; }
                else e->pattern=id-StrokePatternBase;
                if (e->EditableSelection()) {
                    auto doc=e->Current();
                    auto& mark=doc.marks[e->picked];
                    if (fill && CanFill(mark.tool)) {
                        mark.filled=e->filled;
                        mark.fillPattern=e->fillPattern;
                        e->Save(std::move(doc));
                    }
                    if (!fill && CanPattern(mark.tool)) { mark.pattern=e->pattern; e->Save(std::move(doc)); }
                }
            } else if ((id>=TextFamilyBase && id<=TextColorId) || id==TextClearFillId) {
                const auto selected=e->EditableSelection() && HasText(e->Current().marks[e->picked].tool);
                auto style=selected ? e->Current().marks[e->picked].textStyle : e->textStyle;
                auto color=selected ? e->Current().marks[e->picked].color : e->color;
                if (id<TextBoldId) style.family=id-TextFamilyBase;
                else if (id<TextAlignBase) style.flags^=1u<<(id-TextBoldId);
                else if (id<TextVerticalBase) style.horizontal=id-TextAlignBase;
                else if (id<TextFillId) style.vertical=id-TextVerticalBase;
                else if (id==TextClearFillId) style.fill.reset();
                else {
                    const auto picked=ChooseRgb(hwnd,id==TextFillId ? style.fill.value_or(0xFFFFFF) : color);
                    if (!picked) return 0;
                    if (id==TextFillId) style.fill=picked;
                    else color=*picked;
                }
                e->textStyle=style;
                e->color=color;
                if (e->draft && HasText(e->draft->tool)) { e->draft->textStyle=style; e->draft->color=color; }
                else if (selected) {
                    auto doc=e->Current();
                    doc.marks[e->picked].textStyle=style;
                    doc.marks[e->picked].color=color;
                    e->Save(std::move(doc));
                }
            } else if (id==CounterPointerId && e->EditableSelection()) {
                auto doc=e->Current();
                auto& mark=doc.marks[e->picked];
                if (mark.tool!=Step && mark.tool!=Letter) return 0;
                if (mark.tip) mark.tip.reset();
                else mark.tip={mark.points.front().x+30,mark.points.front().y+24};
                e->Save(std::move(doc));
            } else if ((id>=SeriesBase && id<SeriesBase+4) || id==SeriesRenumberId ||
                (id>=SeriesStartBase && id<SeriesStartBase+9)) {
                if (id<SeriesRenumberId) e->counterSeries=id-SeriesBase;
                else {
                    const auto active=e->EditableSelection() ? e->Current().marks[e->picked].tool : e->tool;
                    if (active!=Step && active!=Letter) return 0;
                    const auto start=id==SeriesRenumberId ? e->Current().counterStarts[active==Letter][e->counterSeries] :
                        int(id-SeriesStartBase+1);
                    e->Renumber(active,start);
                }
            } else if (id==FavoriteId || id==DockLeftId || id==DockRightId) {
                e->preferences=ReadEditorPreferences();
                if (id==FavoriteId) e->preferences.favorites^=1u<<e->tool;
                else e->preferences.dockRight=id==DockRightId;
                StoreEditorPreferences(e->preferences);
            } else if (id==DefaultRedactionId) {
                selectTool(e->defaultRedaction);
            } else if ((id>=PaddingBase && id<PaddingBase+std::size(PaddingValues)) ||
                (id>=AspectBase && id<AspectBase+std::size(AspectValues)) || id==ShadowId || id==GradientId ||
                (id>=BgSolidId && id<=BgInsetId) || id==RemoveBackgroundId) {
                finish();
                ChangeBackground(hwnd,*e,id);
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
            } else if (id == TextSelectId || id == LassoId || id==MarqueeId || id==RedactWordsId) {
                selectTool(SelectTool);
                if (id==TextSelectId) {
                    e->textWords=ReadOcrWords(e->Flatten(e->sanitizedExport),Settings().ocrLanguage);
                    e->textAnchor=e->textFocus=-1;
                    if (e->textWords.empty()) MessageBeep(MB_ICONINFORMATION);
                }
                e->selectionMode=id;
            } else if (id == DoneId) {
                finish();
                auto image=e->Flatten(e->sanitizedExport);
                if (e->applyToCard) e->applyToCard(std::move(image));
                else CopyImage(hwnd,image);
                DestroyWindow(hwnd);
                return 0;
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
                e->guideX.reset(); e->guideY.reset();
            } else if (id == FitMenuId) {
                popup({{FitId,L"Fit page"},{FitWidthId,L"Fit width"},{FitHeightId,L"Fit height"},{ActualSizeId,L"Actual size"}},
                    {LONG(width-RailWidth-100),LONG(height)-112});
            } else if (id == ZoomPercentId && HIWORD(wp)==0 && !e->zoomEntry) {
                const auto value=std::to_wstring(e->ZoomPercent());
                e->zoomEntry=CreateWindowExW(0,L"EDIT",value.c_str(),
                    WS_CHILD|WS_VISIBLE|ES_CENTER|ES_NUMBER|ES_AUTOHSCROLL,
                    physical(width-RailWidth+4),physical(height-170),physical(40),physical(22),hwnd,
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
            } else if (id == CopyId) { finish(); CopyImage(hwnd,e->pinned ? e->image : e->Flatten(e->sanitizedExport)); }
            else if (id == UndoId || id == RedoId) e->StepRevision(id==RedoId,width,height);
            else if (id == PinId) { finish(); OpenEditor(e->Flatten(e->sanitizedExport), true); }
            else if (id == PreviewId) { finish(); QuickAccess(e->Flatten(e->sanitizedExport)); }
            else if (id == SaveId) { finish(); SaveFlatImage(hwnd,e->pinned ? e->image : e->Flatten(e->sanitizedExport),false,e->saveHook); }
            else if (id==EditPinnedId && e->pinned) Edit(e->image);
            else if (id == BackgroundId) { finish(); ComposeBackground(hwnd, *e); }
            else if (id == HistoryId) ShowHistory(hwnd);
            else if (id==LockId) {
                e->locked=!e->locked;
                if (e->locked) SetTimer(hwnd,PinLockTimer,16,nullptr);
                else KillTimer(hwnd,PinLockTimer);
                updatePinInput();
            }
            else if (id==ClosePinId) { DestroyWindow(hwnd); return 0; }
            else if (id == ShortcutsId) {
                auto prefs=ReadEditorPreferences();
                const auto keys=prefs.keys;
                DialogBoxParamW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_EDITOR_SHORTCUTS),hwnd,
                    EditorShortcutDialog,LPARAM(&prefs));
                if (prefs.keys!=keys) StoreEditorPreferences(prefs);
                e->preferences=std::move(prefs);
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
                if (msg==WM_MBUTTONDOWN) { DestroyWindow(hwnd); return 0; }
                SetFocus(hwnd);
                e->pinButton=e->pinHover ? PinHit(hwnd,client.right,{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)},e->locked) : 0;
                e->pinPressed=true;
                e->pinMoved=false;
                GetCursorPos(&e->pinStart);
                RECT frame{};
                GetWindowRect(hwnd,&frame);
                e->pinOrigin={frame.left,frame.top};
                SetCapture(hwnd);
                return 0;
            }
            const auto screen = clientPoint();
            e->keyboardChip=0;
            auto p = point();
            for (const auto& chip : e->Chips(width,height)) {
                if (!ui::Contains(chip.box,screen)) continue;
                if (chip.id == DragId) {
                    finish();
                    e->dragOut=true; e->previous=screen; SetCapture(hwnd);
                } else if (chip.enabled && (chip.id==MoreId || chip.id==ContextStyleId)) {
                    chipMenu(chip);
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
                    const auto offset=activeTool==Arrow ? ArrowPropertiesOffset(width-RailWidth) : 0;
                    const auto propertyX=screen.x-offset;
                    if (activeTool != Crop &&
                        propertyX >= 14 && propertyX < 14+std::size(Palette)*26) {
                        e->color = Palette[size_t(propertyX-14)/26];
                        changed = true;
                    } else if (activeTool==Arrow && propertyX>=ArrowPatternX && propertyX<ArrowPropertiesWidth) {
                        popup({{StrokePatternBase,L"Solid"},{StrokePatternBase+1,L"Dashed"},
                            {StrokePatternBase+2,L"Dotted"}},{LONG(offset+ArrowPatternX),LONG(ToolbarHeight+31)});
                    } else if (propertyX>=178 && screen.x<width-RailWidth-43 &&
                        (activeTool!=Arrow || propertyX<ArrowPatternX)) {
                        const auto property=activeTool==Arrow ? (propertyX<ArrowHeadX ? 0u : 3u) : size_t(propertyX-178)/90;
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
                if (e->selectionMode==TextSelectId) {
                    e->textFocus=textWord(screen,false);
                    if (GetKeyState(VK_SHIFT)>=0 || e->textAnchor<0) e->textAnchor=e->textFocus;
                }
                e->selectionPath={screen,screen};
                SetCapture(hwnd);
                redraw();
                return 0;
            }
            if (e->tool!=SelectTool && e->tool!=Eraser && e->tool!=PartialEraser) {
                const auto adjustment=e->Snap(Box(p,p),e->Current(),false);
                p.x+=adjustment.x; p.y+=adjustment.y;
            }
            if (IsPath(e->tool)) {
                if (!e->draft) e->draft = e->NewMark(e->tool, {p});
                else e->draft->points.push_back(p);
                redraw();
                return 0;
            }
            finish();
            e->dragStart=p;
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
                if (e->EditableSelection()) {
                    const auto& mark = marks[e->picked];
                    const auto closeTo = [&](D2D1_POINT_2F location) {
                        return HandleNear(p,location,e->zoom);
                    };
                    const auto selection=e->SelectionBounds(e->Current());
                    const auto rotation=e->RotationGrip(selection,width,height);
                    if (e->CanTransform(e->Current(),true) && rotation && closeTo(*rotation)) {
                        e->handle=14;
                    } else if (e->Multiple(e->Current())) {
                        if (e->CanTransform(e->Current(),false)) {
                            const auto handles=MarkHandles(selection);
                            for (int i : {0,2,4,6}) if (closeTo(handles[i])) { e->handle=i; break; }
                        }
                    } else if (mark.angle) {
                        // Resizing uses unrotated handles.
                    } else if (mark.tool == Arrow || mark.tool == Line) {
                        if (closeTo(mark.points.front())) e->handle = 9;
                        else if (closeTo(mark.points.back())) e->handle = 10;
                        else if (closeTo(mark.points.size() == 2 ? Mid(mark.points.front(),mark.points.back()) : mark.points[1]))
                            e->handle = 8;
                    } else if (IsPath(mark.tool)) {
                        for (size_t i=0;i<mark.points.size();++i) {
                            if (closeTo(mark.points[i])) { e->vertex=int(i); e->handle=20+e->vertex; break; }
                        }
                        if (e->handle<0) for (size_t i=0;i<mark.curves.size();++i) {
                            const auto& c=mark.curves[i];
                            if (closeTo(c.point1)) { e->handle=TangentHandleBase+int(2*i); break; }
                            if (closeTo(c.point2)) { e->handle=TangentHandleBase+int(2*i+1); break; }
                        }
                    } else if ((mark.tip || mark.tool==Callout) &&
                        closeTo(mark.tool==Callout ? mark.CalloutTip() : *mark.tip)) {
                        e->handle=12;
                    } else if (mark.tool==Callout && closeTo(mark.CalloutKnee())) {
                        e->handle=13;
                    } else if (mark.tool==Magnifier && closeTo(mark.sample.value_or(Center(mark.Bounds())))) {
                        e->handle=11;
                    } else if (mark.tool != Step && mark.tool != Letter) {
                        const auto handles=MarkHandles(HasText(mark.tool) ? mark.LabelBounds() : mark.Bounds());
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
                    e->filled=m.filled; e->fillPattern=m.fillPattern; e->pattern=m.pattern; e->markOpacity=m.opacity;
                    if (HasText(m.tool)) e->textStyle=m.textStyle;
                }
            } else if (e->tool == Eraser || e->tool == PartialEraser) {
                e->dragDocument = e->Current();
                e->previous = p;
                e->erased = EraseAt(*e->dragDocument, p, 12 / e->zoom, e->tool == PartialEraser);
            } else if (e->tool != Pan) {
                const auto nextStep=e->tool==Step || e->tool==Letter ? e->NextCounter(e->tool) : e->counter;
                e->draft = e->NewMark(e->tool, {p,p}, nextStep);
            }
            redraw();
            return 0;
        }
        case WM_LBUTTONDBLCLK:
            if (e->pinned) {
                if (!e->locked && e->pinBodyClick && !PinHit(hwnd,client.right,
                    {GET_X_LPARAM(lp),GET_Y_LPARAM(lp)},false)) command(EditPinnedId);
                e->pinBodyClick=false;
                return 0;
            }
            if (e->tool == SelectTool && e->EditableSelection()) {
                const auto& mark = e->Current().marks[e->picked];
                if (HasText(mark.tool)) {
                    e->draft = mark;
                    e->editingText = e->picked;
                    redraw();
                    return 0;
                }
            }
            break;
        case WM_CTLCOLOREDIT: return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp),true));
        case WM_MOUSELEAVE:
            e->hover=0;
            if (e->pinned && !e->locked) e->SetPinHover(false);
            redraw();
            return 0;
        case WM_MOUSEMOVE:
            if (e->pinned) {
                if (!e->pinHover) {
                    e->SetPinHover(true);
                    TRACKMOUSEEVENT tracking{sizeof(tracking),TME_LEAVE,hwnd,0};
                    TrackMouseEvent(&tracking);
                    redraw();
                }
                if (e->pinPressed && !e->pinButton && !e->locked) {
                    POINT cursor{};
                    GetCursorPos(&cursor);
                    const auto dx=cursor.x-e->pinStart.x,dy=cursor.y-e->pinStart.y;
                    if (e->pinMoved || abs(dx)>=GetSystemMetrics(SM_CXDRAG) || abs(dy)>=GetSystemMetrics(SM_CYDRAG)) {
                        e->pinMoved=true;
                        RECT target{e->pinOrigin.x+dx,e->pinOrigin.y+dy,
                            e->pinOrigin.x+dx+Width(client),e->pinOrigin.y+dy+Height(client)};
                        MONITORINFO monitor{sizeof(monitor)};
                        if (GetMonitorInfoW(MonitorFromPoint(cursor,MONITOR_DEFAULTTONEAREST),&monitor))
                            target=PinBounds(target,monitor.rcWork);
                        if (Width(target)!=Width(client) || Height(target)!=Height(client))
                            e->zoom=std::min(float(Width(target))/e->image.width,float(Height(target))/e->image.height);
                        SetWindowPos(hwnd,nullptr,target.left,target.top,Width(target),Height(target),
                            SWP_NOZORDER|SWP_NOACTIVATE);
                    }
                }
                return 0;
            }
            if (!e->pinned) {
                const auto screen = clientPoint();
                if (!e->selectionPath.empty()) {
                    if (e->selectionMode==TextSelectId && e->textAnchor>=0) e->textFocus=textWord(screen,true);
                    if (e->selectionMode!=LassoId) e->selectionPath.back()=screen;
                    else e->selectionPath.push_back(screen);
                    redraw(); return 0;
                }
                if (e->temporaryPan) {
                    e->fitMode = 0;
                    e->offset.x += screen.x-e->previous.x;
                    e->offset.y += screen.y-e->previous.y;
                    e->previous=screen; redraw(); return 0;
                }
                if (e->dragOut) {
                    if (std::abs(screen.x-e->previous.x)*e->uiScale>=GetSystemMetrics(SM_CXDRAG) ||
                        std::abs(screen.y-e->previous.y)*e->uiScale>=GetSystemMetrics(SM_CYDRAG)) {
                        e->dragOut=false; ReleaseCapture();
                        auto [image,name]=e->DragImage();
                        BeginPngDrag(image,std::move(name));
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
                    const auto& original=e->history[e->revision];
                    if (e->handle==14) {
                        const auto center=Center(e->SelectionBounds(original));
                        const auto angle=[&](auto at){return std::atan2(at.y-center.y,at.x-center.x);};
                        e->RotateSelection(*e->dragDocument,original,(angle(current)-angle(e->dragStart))*57.29578f,
                            (wp&MK_SHIFT)!=0);
                    } else if (e->handle>=0 && e->Multiple(original)) {
                        e->ResizeGroup(*e->dragDocument,original,e->handle,current);
                    } else if (e->handle >= 0) ResizeMark(mark,original.marks[e->picked],e->handle,current);
                    else {
                        const float x=current.x-e->dragStart.x,y=current.y-e->dragStart.y;
                        auto box=e->SelectionBounds(original);
                        box={box.left+x,box.top+y,box.right+x,box.bottom+y};
                        const auto adjustment=e->Snap(box,original,true);
                        *e->dragDocument=original;
                        e->MoveSelection(*e->dragDocument,x+adjustment.x,y+adjustment.y);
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
                auto p = point();
                const auto adjust=e->Snap(Box(p,p),e->Current(),false);
                p.x+=adjust.x; p.y+=adjust.y;
                auto& points = e->draft->points;
                if (e->tool == Pen || e->tool == Highlighter) points.push_back(p);
                else if ((e->tool==Rectangle || e->tool==Ellipse) && GetKeyState(VK_SHIFT)<0) {
                    const auto a=points.front();
                    const float side=std::max(std::abs(p.x-a.x),std::abs(p.y-a.y));
                    points.back()={a.x+std::copysign(side,p.x-a.x),a.y+std::copysign(side,p.y-a.y)};
                } else {
                    points.back()=p;
                    if (HasText(e->tool))
                        e->draft->fixedTextBox=std::abs(p.x-points.front().x)>=16 && std::abs(p.y-points.front().y)>=12;
                }
            }
            redraw();
            return 0;
        case WM_MBUTTONUP:
        case WM_LBUTTONUP:
            if (e->pinned) {
                if (!e->pinPressed) return 0;
                const auto button=std::exchange(e->pinButton,0);
                const auto hit=PinHit(hwnd,client.right,{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)},e->locked);
                e->pinPressed=false;
                e->pinBodyClick=!e->pinMoved && !button && !hit;
                ReleaseCapture();
                if (button && button==hit) command(button);
                return 0;
            }
            e->guideX.reset(); e->guideY.reset();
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
                if (e->changed || e->erased) {
                    auto selection=std::move(e->groupDraft);
                    e->Save(std::move(doc));
                    e->groupDraft=std::move(selection);
                }
                e->erased = false;
            }
            if (!HasText(e->tool)) finish();
            redraw();
            return 0;
        case WM_RBUTTONUP:
        case WM_CONTEXTMENU:
            if (e->pinned) {
                auto menu = CreatePopupMenu();
                AppendMenuW(menu,MF_STRING,EditPinnedId,L"Edit");
                AppendMenuW(menu,MF_STRING,CopyId,L"Copy");
                AppendMenuW(menu,MF_STRING,SaveId,L"Save\u2026");
                AppendMenuW(menu,MF_STRING,LockId,e->locked ? L"Unlock (Ctrl+L)" : L"Lock (Ctrl+L)");
                AppendMenuW(menu,MF_SEPARATOR,0,nullptr);
                AppendMenuW(menu,MF_STRING,ClosePinId,L"Close");
                POINT p{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
                if (msg==WM_RBUTTONUP) ClientToScreen(hwnd,&p);
                else if (p.x==-1 && p.y==-1) { p={client.right/2,client.bottom/2}; ClientToScreen(hwnd,&p); }
                const auto id = TrackPopupMenu(menu,TPM_RETURNCMD|TPM_RIGHTBUTTON,p.x,p.y,0,hwnd,nullptr);
                DestroyMenu(menu);
                if (id) command(id);
                return 0;
            }
            if (msg==WM_CONTEXTMENU) break;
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
            e->pinPressed=false;
            e->guideX.reset(); e->guideY.reset();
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
            if (e->draft && HasText(e->draft->tool)) {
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
            if (e->selectionMode==TextSelectId && !e->textWords.empty()) {
                const auto ctrl=GetKeyState(VK_CONTROL)<0, shift=GetKeyState(VK_SHIFT)<0;
                if (ctrl && wp=='A') {
                    e->textAnchor=0; e->textFocus=int(e->textWords.size())-1;
                    redraw(); return 0;
                }
                if (ctrl && wp=='C') {
                    const auto [first,last]=std::minmax(e->textAnchor,e->textFocus);
                    if (first>=0) {
                        std::wstring text;
                        for (int i=first;i<=last;++i) {
                            if (i!=first) text+=e->textWords[i].newLine ? L'\n' : L' ';
                            text+=e->textWords[i].text;
                        }
                        CopyText(hwnd,text);
                    }
                    return 0;
                }
                if (wp==VK_LEFT || wp==VK_RIGHT || wp==VK_HOME || wp==VK_END) {
                    const auto last=int(e->textWords.size())-1;
                    e->textFocus=wp==VK_HOME ? 0 : wp==VK_END ? last :
                        std::clamp(e->textFocus+(wp==VK_RIGHT ? 1 : -1),0,last);
                    if (!shift || e->textAnchor<0) e->textAnchor=e->textFocus;
                    redraw(); return 0;
                }
            }
            if (e->pinned) {
                const bool control=GetKeyState(VK_CONTROL)<0;
                if (wp==VK_ESCAPE) command(ClosePinId);
                else if (wp=='L' && control) command(LockId);
                else if (wp=='C' && control) command(CopyId);
                else if (wp=='S' && control) command(SaveId);
                else if (wp=='E' && control) command(EditPinnedId);
                else if (wp==VK_APPS || (wp==VK_F10 && GetKeyState(VK_SHIFT)<0))
                    SendMessageW(hwnd,WM_CONTEXTMENU,WPARAM(hwnd),-1);
                return 0;
            }
            if (!e->pinned && !(e->draft && HasText(e->draft->tool))) {
                if (wp==VK_TAB) {
                    e->FocusNext(width,height,GetKeyState(VK_SHIFT)<0);
                    redraw();
                    return 0;
                }
                if (e->keyboardChip && (wp==VK_RETURN || wp==VK_SPACE)) {
                    for (const auto& chip : e->Chips(width,height)) if (chip.enabled && chip.id==e->keyboardChip) {
                        if (chip.id==MoreId || chip.id==ContextStyleId) chipMenu(chip);
                        else command(chip.id);
                        return 0;
                    }
                }
                if (wp==VK_ESCAPE && e->keyboardChip) {
                    e->keyboardChip=0;
                    redraw();
                    return 0;
                }
            }
            if (wp==VK_SPACE && !(e->draft && HasText(e->draft->tool))) {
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
                if (wp == 'C') command(e->pinned || GetKeyState(VK_SHIFT)<0 ? CopyId : CopyMarksId);
                if (wp == 'X') command(CutMarksId);
                if (wp == 'V') command(PasteId);
                if (wp == 'S') command(SaveId);
                if (wp == 'D') command(MarkDuplicateId);
                if (wp == 'G') command(GetKeyState(VK_SHIFT)<0 ? UngroupMarksId : GroupMarksId);
                if (wp >= '0' && wp <= '3') {
                    constexpr UINT fit[]{FitId,ActualSizeId,FitWidthId,FitHeightId};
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
                if (const auto id=e->ShortcutCommand(unsigned(wp),GetKeyState(VK_SHIFT)<0)) command(id);
            }
            redraw();
            return 0;
        case WM_MOUSEWHEEL: {
            if (e->pinned && (GET_KEYSTATE_WPARAM(wp)&MK_CONTROL)) {
                const int step=GET_WHEEL_DELTA_WPARAM(wp)>0 ? 26 : -26;
                e->pinOpacity=std::clamp(e->pinOpacity+step,77,255);
                SetWindowLongPtrW(hwnd,GWL_EXSTYLE,GetWindowLongPtrW(hwnd,GWL_EXSTYLE)|WS_EX_LAYERED);
                e->ApplyPinVisibility();
                return 0;
            }
            if (e->locked || (!e->pinned && !(GET_KEYSTATE_WPARAM(wp)&MK_CONTROL))) return 0;
            POINT screen{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
            if (e->pinned) {
                RECT frame{};
                GetWindowRect(hwnd,&frame);
                MONITORINFO monitor{sizeof(monitor)};
                if (!GetMonitorInfoW(MonitorFromPoint(screen,MONITOR_DEFAULTTONEAREST),&monitor)) return 0;
                const auto maximum=std::min({3.f,float(Width(monitor.rcWork))/e->image.width,
                    float(Height(monitor.rcWork))/e->image.height});
                const auto next=std::clamp(e->zoom*(GET_WHEEL_DELTA_WPARAM(wp)>0 ? 1.1f : 1.f/1.1f),
                    std::min({.2f,e->zoom,maximum}),maximum);
                const auto ratio=next/e->zoom;
                e->zoom=next;
                const int x=screen.x-int(std::lround((screen.x-frame.left)*ratio));
                const int y=screen.y-int(std::lround((screen.y-frame.top)*ratio));
                const auto bounds=PinBounds({x,y,x+std::max(1,int(std::lround(e->image.width*next))),
                    y+std::max(1,int(std::lround(e->image.height*next)))},monitor.rcWork);
                SetWindowPos(hwnd,nullptr,bounds.left,bounds.top,Width(bounds),Height(bounds),SWP_NOZORDER|SWP_NOACTIVATE);
                redraw();
                return 0;
            }
            ScreenToClient(hwnd, &screen);
            const auto target=std::clamp(e->zoom*(GET_WHEEL_DELTA_WPARAM(wp)>0 ? 1.15f : 1.f/1.15f),.01f,40.f);
            e->ZoomTo(target,{screen.x/e->uiScale,screen.y/e->uiScale});
            redraw();
            return 0;
        }
        case WM_TIMER:
            if (wp==motion::TimerId) { e->TickMotion(); return 0; }
            if (wp==PinLockTimer && e->pinned) { updatePinInput(); return 0; }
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
            return 0;
        case WM_NCHITTEST:
            if (e->locked) return HTCLIENT;
            break;
        case WM_DPICHANGED:
            if (!e->pinned) {
                const float scale=LOWORD(wp)/96.f;
                e->uiScale=scale;
                const auto* suggested=reinterpret_cast<const RECT*>(lp);
                SetWindowPos(hwnd,nullptr,suggested->left,suggested->top,Width(*suggested),Height(*suggested),
                    SWP_NOZORDER|SWP_NOACTIVATE);
                RECT resized{};
                GetClientRect(hwnd,&resized);
                if (e->fitMode) e->FitView(resized.right/scale,resized.bottom/scale,e->fitMode);
                redraw();
                return 0;
            }
            break;
        case WM_SIZE:
            if (e->pinned) LayoutPin(*e);
            else if (wp!=SIZE_MINIMIZED && e->fitMode) e->FitView(width,height,e->fitMode);
            if (e->zoomEntry) MoveWindow(e->zoomEntry,physical(width-RailWidth+4),physical(height-170),physical(40),physical(22),TRUE);
            if (e->swap && wp!=SIZE_MINIMIZED) {
                Check(e->swap->ResizeBuffers(0,0,0,DXGI_FORMAT_UNKNOWN,0));
                InvalidateRect(hwnd,nullptr,FALSE);
            }
            return 0;
        case WM_WINDOWPOSCHANGED:
            if (e->pinned && e->pinShadow) e->pinShadowWindow.Follow(hwnd);
            break;
        case WM_GETMINMAXINFO:
            if (!e->pinned) {
                auto minmax = reinterpret_cast<MINMAXINFO*>(lp);
                minmax->ptMinTrackSize = {physical(580),physical(420)};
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
                StretchDIBits(dc,0,0,Width(client),Height(client),0,0,e->image.width,e->image.height,e->image.pixels.data(),&bitmap,
                    DIB_RGB_COLORS,SRCCOPY);
                if (e->pinBorder) {
                    const auto region=PinRegion(client,e->pinCorners ? PinRadius(hwnd,client) : 0);
                    const auto brush=CreateSolidBrush(RGB(190,190,194));
                    if (region && brush) FrameRgn(dc,region,brush,1,1);
                    if (brush) DeleteObject(brush);
                    if (region) DeleteObject(region);
                }
                if (e->pinImage.value<1)
                    BlendPin(dc,client.right,client.bottom,1-e->pinImage.value,[](HDC layer,RECT box) {
                        FillRect(layer,&box,static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
                    });
                if (e->pinChrome.value>=1) PaintPinToolbar(hwnd,dc,client.right,e->locked);
                else if (e->pinChrome.value>0) {
                    const int toolbarHeight=std::min(client.bottom,PinButtonBox(hwnd,client.right,0).bottom);
                    BlendPin(dc,client.right,toolbarHeight,e->pinChrome.value,[&](HDC layer,RECT) {
                        PaintPinToolbar(hwnd,layer,client.right,e->locked);
                    });
                }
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
    if (pin) {
        const auto& appearance=Settings();
        e->pinCorners=appearance.pinCorners; e->pinBorder=appearance.pinBorder; e->pinShadow=appearance.pinShadow;
    }
    if (!pin) {
        e->Preferences(Settings());
        e->preferences=ReadEditorPreferences();
    }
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
        AppendMenuW(marks,MF_STRING,CopyMarksId,L"Copy marks\tCtrl+C");
        AppendMenuW(marks,MF_STRING,CutMarksId,L"Cut marks\tCtrl+X");
        AppendMenuW(marks,MF_STRING,MarkDeleteId,L"Delete");
        AppendMenuW(marks,MF_STRING,AddVertexId,L"Insert vertex");
        AppendMenuW(marks,MF_STRING,RemoveVertexId,L"Remove vertex");
        AppendMenuW(marks,MF_STRING,CurvePolylineId,L"Toggle curved polyline");
        AppendMenuW(marks,MF_STRING,CloudIntensityId,L"Change cloud bump size");
        AppendMenuW(marks,MF_STRING,RedactWordsId,L"Black out selected words");
        AppendMenuW(marks,MF_STRING,CounterPointerId,L"Toggle counter pointer");
        const auto series=CreatePopupMenu(), seriesStart=CreatePopupMenu();
        for (UINT i=0;i<4;++i) {
            const auto name=L"Series "+std::to_wstring(i+1);
            AppendMenuW(series,MF_STRING,SeriesBase+i,name.c_str());
        }
        for (UINT i=0;i<9;++i)
            AppendMenuW(seriesStart,MF_STRING,SeriesStartBase+i,std::to_wstring(i+1).c_str());
        AppendMenuW(series,MF_POPUP,reinterpret_cast<UINT_PTR>(seriesStart),L"Set start and renumber");
        AppendMenuW(series,MF_STRING,SeriesRenumberId,L"Renumber current series");
        AppendMenuW(marks,MF_POPUP,reinterpret_cast<UINT_PTR>(series),L"Counter series");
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
        AppendMenuW(styles,MF_STRING,FillBase+2,L"Hatched shape fill");
        AppendMenuW(styles,MF_SEPARATOR,0,nullptr);
        for (UINT i=0;i<4;++i) {
            const auto label=L"Opacity "+std::to_wstring((i+1)*25)+L"%";
            AppendMenuW(styles,MF_STRING,MarkAlphaBase+i,label.c_str());
        }
        AppendMenuW(edit,MF_POPUP,reinterpret_cast<UINT_PTR>(styles),L"Line and shape style");
        const auto textStyles=CreatePopupMenu();
        for (UINT i=0;i<std::size(TextFamilies);++i) AppendMenuW(textStyles,MF_STRING,TextFamilyBase+i,TextFamilies[i]);
        AppendMenuW(textStyles,MF_SEPARATOR,0,nullptr);
        constexpr PCWSTR textLabels[]{L"Bold",L"Italic",L"Underline",L"Strikethrough",L"Align left",L"Align right",
            L"Align center",L"Align top",L"Align bottom",L"Align middle",L"Text fill...",L"Font color..."};
        for (UINT i=0;i<std::size(textLabels);++i) AppendMenuW(textStyles,MF_STRING,TextBoldId+i,textLabels[i]);
        AppendMenuW(textStyles,MF_STRING,TextClearFillId,L"Clear text fill");
        AppendMenuW(edit,MF_POPUP,reinterpret_cast<UINT_PTR>(textStyles),L"Text style");
        AppendMenuW(edit, MF_STRING, HistoryId, L"History...");
        AppendMenuW(edit, MF_STRING, ShortcutsId, L"Shortcuts\tCtrl+/");
        const auto dock=CreatePopupMenu();
        AppendMenuW(dock,MF_STRING,FavoriteId,L"Pin or unpin current tool");
        AppendMenuW(dock,MF_STRING,DockLeftId,L"Dock left");
        AppendMenuW(dock,MF_STRING,DockRightId,L"Dock right");
        AppendMenuW(edit,MF_POPUP,reinterpret_cast<UINT_PTR>(dock),L"Favorite tools");
#ifdef WINSHOT_USE_RUST_CORE
        AppendMenuW(edit, MF_STRING, ProjectId, L"Save editable project...");
        AppendMenuW(edit, MF_STRING, WebpId, L"Save flattened WebP...");
        AppendMenuW(edit, MF_STRING, QrId, L"Copy QR text");
#endif
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(tools), L"Tools");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(edit), L"Image");
    }
    int w=std::clamp(int(e->image.width)+30,980,1303),h=std::clamp(int(e->image.height)+65,520,850);
    int x=CW_USEDEFAULT,y=CW_USEDEFAULT;
    if (pin) {
        POINT pointer{};
        GetCursorPos(&pointer);
        MONITORINFO monitor{sizeof(monitor)};
        if (!GetMonitorInfoW(MonitorFromPoint(pointer,MONITOR_DEFAULTTOPRIMARY),&monitor)) Check(E_FAIL);
        e->zoom=std::min({1.f,Width(monitor.rcWork)*.6f/e->image.width,Height(monitor.rcWork)*.6f/e->image.height});
        w=std::max(1,int(std::lround(e->image.width*e->zoom)));
        h=std::max(1,int(std::lround(e->image.height*e->zoom)));
        x=monitor.rcWork.left+(Width(monitor.rcWork)-w)/2;
        y=monitor.rcWork.top+(Height(monitor.rcWork)-h)/2;
    }
    const DWORD style=(pin ? WS_EX_TOOLWINDOW : 0)|((pin || topmost) ? WS_EX_TOPMOST : 0);
    auto window = CreateWindowExW(style, EditorClass,
        pin ? L"Pinned capture" : L"WinShot X Editor", (pin ? WS_POPUP : WS_OVERLAPPEDWINDOW)|WS_CLIPCHILDREN,
        x, y, w, h, nullptr, nullptr, instance, nullptr);
    if (!window) {
        if (menu) DestroyMenu(menu);
        Check(HRESULT_FROM_WIN32(GetLastError()));
    }
    SetAppWindowIcons(window);
    e->window = window;
    if (show && !pin) {
        e->uiScale=GetDpiForWindow(window)/96.f;
        MONITORINFO monitor{sizeof(monitor)};
        if (GetMonitorInfoW(MonitorFromWindow(window,MONITOR_DEFAULTTONEAREST),&monitor))
            SetWindowPos(window,nullptr,0,0,
                std::min(int(std::lround(w*e->uiScale)),Width(monitor.rcWork)),
                std::min(int(std::lround(h*e->uiScale)),Height(monitor.rcWork)),
                SWP_NOMOVE|SWP_NOZORDER|SWP_NOACTIVATE);
    }
    ui::DarkTitle(window);
    if (pin) {
        const auto corners=DWMWCP_DONOTROUND;
        constexpr COLORREF noBorder=DWMWA_COLOR_NONE;
        DwmSetWindowAttribute(window,DWMWA_WINDOW_CORNER_PREFERENCE,&corners,sizeof(corners));
        DwmSetWindowAttribute(window,DWMWA_BORDER_COLOR,&noBorder,sizeof(noBorder));
    }
    try { if (!pin) e->WindowSurface(); }
    catch (...) { DestroyWindow(window); throw; }
    RECT client{};
    GetClientRect(window, &client);
    e->actions = menu;
    if (!pin) {
        constexpr UINT modes[]{FitId,FitWidthId,FitHeightId,FitId};
        const auto mode=modes[Settings().editorZoomMode];
        e->fitMode=0;
        e->FitView(client.right/e->uiScale,client.bottom/e->uiScale,mode);
    }
    auto result = e.release();
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(result));
    try { if (pin) LayoutPin(*result); }
    catch (...) { DestroyWindow(window); throw; }
    if (show && pin) {
        if (!SetWindowPos(window,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE|SWP_SHOWWINDOW)) {
            const auto error=GetLastError();
            DestroyWindow(window);
            Check(HRESULT_FROM_WIN32(error ? error : ERROR_INVALID_STATE));
        }
    } else if (show) {
        // Activating an editor on a non-input desktop can block the UI thread
        // for two seconds in ShowWindow. Keep foreground behavior on the input desktop.
        BOOL input = TRUE;
        DWORD size{};
        const bool inactive = GetUserObjectInformationW(GetThreadDesktop(GetCurrentThreadId()),
            UOI_IO,&input,sizeof(input),&size) && !input;
        ShowWindow(window,inactive ? SW_SHOWNOACTIVATE : SW_SHOW);
    }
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
HWND EditCardImage(Image image,QuickEdit mode,std::function<void(Image)> onApply) {
    const auto editor=OpenEditor(std::move(image),false,true,Settings().editorTopmost!=0);
    editor->applyToCard=std::move(onApply);
    if (mode==QuickEdit::Backdrop) PostMessageW(editor->window,WM_COMMAND,BackgroundId,0);
    if (mode==QuickEdit::Resize) PostMessageW(editor->window,WM_COMMAND,ResizePageId,0);
    return editor->window;
}
void TestApplyCardEditor(HWND window,QuickEdit mode) {
    MSG pending{};
    if (!PeekMessageW(&pending,window,WM_COMMAND,WM_COMMAND,PM_REMOVE)) Check(E_FAIL);
    if (mode==QuickEdit::Backdrop) {
        if (pending.wParam!=BackgroundId) Check(E_FAIL);
        SendMessageW(window,WM_COMMAND,PaddingBase+1,0);
        SendMessageW(window,WM_COMMAND,GradientId,0);
    } else if (mode==QuickEdit::Resize) {
        if (pending.wParam!=ResizePageId) Check(E_FAIL);
        const auto hook=SetWindowsHookExW(WH_CALLWNDPROCRET,[](int code,WPARAM wp,LPARAM lp)->LRESULT {
            const auto call=reinterpret_cast<const CWPRETSTRUCT*>(lp);
            if (code==HC_ACTION && call->message==WM_INITDIALOG && GetDlgItem(call->hwnd,IDC_RESIZE_WIDTH)) {
                SetDlgItemInt(call->hwnd,IDC_RESIZE_WIDTH,120,FALSE);
                PostMessageW(call->hwnd,WM_COMMAND,IDOK,0);
            }
            return CallNextHookEx(nullptr,code,wp,lp);
        },nullptr,GetCurrentThreadId());
        if (!hook) Check(E_FAIL);
        struct Unhook { HHOOK hook; ~Unhook(){ UnhookWindowsHookEx(hook); } } unhook{hook};
        DispatchMessageW(&pending);
    } else Check(E_INVALIDARG);
    SendMessageW(window,WM_COMMAND,DoneId,0);
}
void TestPinWorkArea() { CheckPinWorkArea(); }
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
    const auto state=[](HWND window) { return reinterpret_cast<Editor*>(GetWindowLongPtrW(window,GWLP_USERDATA)); };
    const bool visible=std::any_of(windows.begin(),windows.end(),[&](HWND window) {
        return IsWindowVisible(window) && !state(window)->pinHidden;
    });
    for (const auto window : windows) state(window)->SetPinVisible(!visible);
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
    const auto wait=Now();
    while ((IsWindowVisible(a) || IsWindowVisible(b)) && Milliseconds(wait)<1000) {
        MSG message{};
        if (PeekMessageW(&message,nullptr,WM_TIMER,WM_TIMER,PM_REMOVE)) DispatchMessageW(&message);
        else Sleep(1);
    }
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
void TestWarmEditors() {
    const Image image{640,360,std::vector<BYTE>(640*360*4,255)};
    const auto device=UiGraphics().device;
    for (int i=0;i<6;++i) {
        const auto start=Now();
        auto editor=OpenEditor(image,false,true,false);
        const bool valid=IsWindowVisible(editor->window) && editor->device==device &&
            (!i || Milliseconds(start)<500);
        UpdateWindow(editor->window);
        DestroyWindow(editor->window);
        if (!valid) Check(E_FAIL);
    }
    ReleaseUiGraphics();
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

Image EditorFrameZeroProof(ID3D11Device* device) {
    const auto fixture=VisualFixture(device);
    Image source{3840,2160,std::vector<BYTE>(3840ull*2160*4)};
    for (unsigned y=0;y<source.height;++y) for (unsigned x=0;x<source.width;++x) {
        const size_t from=(size_t(y)*fixture.height/source.height*fixture.width+
            size_t(x)*fixture.width/source.width)*4;
        memcpy(source.pixels.data()+(size_t(y)*source.width+x)*4,fixture.pixels.data()+from,4);
    }
    const auto editor=OpenEditor(std::move(source),false,false);
    struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
    RECT frame{};
    GetClientRect(editor->window,&frame);
    return RenderPixels(editor->graphics,editor->device.Get(),UINT(frame.right),UINT(frame.bottom),
        [&] { editor->View(float(frame.right),float(frame.bottom)); });
}
void TestEditorFrameZero() {
    struct Restore {
        unsigned mode,snapping;
        ~Restore() { Settings().editorZoomMode=mode; Settings().editorSnapping=snapping; }
    } restore{Settings().editorZoomMode,Settings().editorSnapping};
    Settings().editorZoomMode=3;
    for (const auto [w,h] : {std::pair{3840u,2160u},std::pair{320u,200u}}) {
        Settings().editorSnapping=w==320;
        const auto editor=OpenEditor({w,h,std::vector<BYTE>(size_t(w)*h*4,255)},false,false);
        const auto window=editor->window;
        struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{window};
        if (editor->snapping!=bool(Settings().editorSnapping)) Check(E_FAIL);
        const auto expect=[&] {
            RECT client{};
            GetClientRect(window,&client);
            const auto width=client.right/editor->uiScale-RailWidth;
            const auto height=client.bottom/editor->uiScale-editor->CanvasTopEdge()-FooterHeight;
            const auto fit=std::min({2.f,(width-40)/w,height/(h+32)});
            const auto x=std::nearbyint(width/2-w*fit/2);
            const auto y=editor->CanvasTopEdge()+std::nearbyint(height/2-h*fit/2);
            if (editor->fitMode!=FitId || std::abs(editor->zoom-fit)>.00001f ||
                editor->ZoomPercent()!=int(std::nearbyint(fit*100)) || editor->offset.x!=x || editor->offset.y!=y)
                Check(E_FAIL);
        };
        expect();
        RECT resized{0,0,1100,660};
        SendMessageW(window,WM_DPICHANGED,MAKEWPARAM(144,144),LPARAM(&resized));
        expect();
        SendMessageW(window,WM_COMMAND,ZoomInId,0);
        const auto manual=editor->zoom;
        SetWindowPos(window,nullptr,0,0,1000,630,SWP_NOMOVE|SWP_NOZORDER|SWP_NOACTIVATE);
        if (editor->fitMode || editor->zoom!=manual) Check(E_FAIL);
        SendMessageW(window,WM_COMMAND,FitId,0);
        expect();
    }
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
            const float horizontal=std::min(2.f,float(client.right-LONG(RailWidth)-40)/w);
            const float vertical=std::min(2.f,float(client.bottom-LONG(FooterHeight)-LONG(CanvasTop))/(h+32));
            const std::pair<UINT,float> modes[]{{ActualSizeId,1.0f},{FitId,std::min(horizontal,vertical)},
                {FitHeightId,vertical},{FitWidthId,horizontal}};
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
void TestEditorWordRedaction() {
    ComPtr<ID3D11Device> device;
    Check(D3D11CreateDevice(nullptr,D3D_DRIVER_TYPE_HARDWARE,nullptr,D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr,0,D3D11_SDK_VERSION,&device,nullptr,nullptr));
    Graphics fixture;
    fixture.Open(device.Get());
    fixture.Text();
    const auto text=ui::Format(fixture,32,false,true);
    const auto source=RenderPixels(fixture,device.Get(),410,100,[&] {
        fixture.draw->Clear(D2D1::ColorF(0xFFFFFF));
        ui::Text(fixture,L"PRIVATE",{22,18,183,82},text.Get(),D2D1::ColorF(0x1F1F1F));
        ui::Text(fixture,L"PUBLIC",{220,18,389,82},text.Get(),D2D1::ColorF(0x1F1F1F));
    });
    auto* editor=OpenEditor(source,false,false,false);
    struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
    editor->offset={200,180};
    editor->zoom=1;
    SendMessageW(close.window,WM_COMMAND,RedactWordsId,0);
    SendMessageW(close.window,WM_LBUTTONDOWN,MK_LBUTTON,MAKELPARAM(207,194));
    SendMessageW(close.window,WM_MOUSEMOVE,MK_LBUTTON,MAKELPARAM(380,271));
    SendMessageW(close.window,WM_LBUTTONUP,0,MAKELPARAM(380,271));
    const auto& marks=editor->Current().marks;
    if (marks.size()!=1 || marks.front().tool!=Opaque) Check(E_FAIL);
    const auto flattened=editor->Flatten(true);
    unsigned protectedPixels{}, retainedInk{};
    for (unsigned y=0;y<source.height;++y) for (unsigned x=0;x<source.width;++x) {
        const auto offset=(size_t(y)*source.width+x)*4;
        if (x>=200) {
            if (memcmp(flattened.pixels.data()+offset,source.pixels.data()+offset,4)!=0) Check(E_FAIL);
            if (source.pixels[offset]<128) ++retainedInk;
        } else if (source.pixels[offset]<128) {
            if (flattened.pixels[offset]) Check(E_FAIL);
            ++protectedPixels;
        }
    }
    if (protectedPixels<100 || retainedInk<100) Check(E_FAIL);
}
void TestEditorMarkClipboard() {
    Image source{180,120,std::vector<BYTE>(180*120*4,255)};
    const auto first=OpenEditor(source,false,false,false);
    const auto second=OpenEditor(source,false,false,false);
    struct Close { HWND a,b; ~Close() { DestroyWindow(b); DestroyWindow(a); } } close{first->window,second->window};
    Image tile{16,12,std::vector<BYTE>(16*12*4,255)};
    for (size_t i=0;i<tile.pixels.size();i+=4) tile.pixels[i+2]=28;
    auto doc=first->Current();
    auto box=first->NewMark(Rectangle,{{20,22},{48,58}});
    box.filled=true;
    box.color=0xAA4433;
    box.group=1;
    auto layer=first->NewMark(ImageLayer,{{65,26},{81,38}});
    layer.group=1;
    layer.layer=std::make_shared<Image>(tile);
    layer.bitmap=first->MakeBitmap(tile);
    doc.marks={box,layer};
    first->Save(doc);
    first->picked=0;
    SendMessageW(first->window,WM_COMMAND,CopyMarksId,0);
    SendMessageW(second->window,WM_COMMAND,PasteId,0);
    const auto& marks=second->Current().marks;
    if (marks.size()!=2 || marks[0].tool!=Rectangle || !marks[0].filled || marks[0].color!=box.color ||
        marks[0].points.front().x!=32 || marks[1].tool!=ImageLayer || !marks[1].layer ||
        marks[1].layer->pixels!=tile.pixels || marks[0].group!=marks[1].group || first->Current().marks.size()!=2)
        Check(E_FAIL);
    SendMessageW(first->window,WM_COMMAND,CutMarksId,0);
    if (!first->Current().marks.empty()) Check(E_FAIL);
    SendMessageW(second->window,WM_COMMAND,PasteId,0);
    const auto& both=second->Current().marks;
    if (both.size()!=4 || both[2].group==both[0].group || !both[3].layer ||
        both[3].layer->pixels!=tile.pixels) Check(E_FAIL);
    SendMessageW(first->window,WM_COMMAND,UndoId,0);
    if (first->Current().marks.size()!=2) Check(E_FAIL);
}
void TestEditorPreferences(bool dock) {
    Image source{170,100,std::vector<BYTE>(170*100*4,255)};
    const auto prior=ReadEditorPreferences();
    struct Restore {
        EditorPreferences previous;
        ~Restore() { try { StoreEditorPreferences(previous); } catch (...) {} }
    } restore{prior};
    StoreEditorPreferences(EditorPreferences{});
    const auto first=OpenEditor(source,false,false,false);
    struct Close { HWND window; ~Close() { if (window) DestroyWindow(window); } } close{first->window}, reopened{};
    const auto command=[&](UINT id){SendMessageW(first->window,WM_COMMAND,id,0);};
    if (dock) {
        command(ToolBase+Pen);
        command(FavoriteId);
        command(ToolBase+Rectangle);
        command(FavoriteId);
        const auto left=first->DockChips(920,500);
        command(DockRightId);
        const auto second=OpenEditor(source,false,false,false);
        reopened.window=second->window;
        RECT client{};
        GetClientRect(second->window,&client);
        const auto right=second->DockChips(float(client.right),float(client.bottom));
        if (left.size()!=2 || right.size()!=2 || right[0].id!=ToolBase+Pen || right[1].id!=ToolBase+Rectangle ||
            left[0].box.left!=6 || right[0].box.right>=client.right-RailWidth) Check(E_BOUNDS);
        SendMessageW(second->window,WM_LBUTTONDOWN,MK_LBUTTON,
            MAKELPARAM(LONG(right[0].box.left+10),LONG(right[0].box.top+10)));
        if (second->tool!=Pen) Check(E_INVALIDARG);
        return;
    }
    static thread_local bool reset,verified;
    reset=false;
    verified=false;
    const auto hook=SetWindowsHookExW(WH_CALLWNDPROCRET,[](int code,WPARAM wp,LPARAM lp)->LRESULT {
        const auto call=reinterpret_cast<const CWPRETSTRUCT*>(lp);
        if (code==HC_ACTION && call->message==WM_INITDIALOG && GetDlgItem(call->hwnd,IDC_EDITOR_SHORTCUT_KEY)) {
            if (reset) SendMessageW(call->hwnd,WM_COMMAND,IDC_EDITOR_SHORTCUT_RESET,0);
            else {
                SendDlgItemMessageW(call->hwnd,IDC_EDITOR_SHORTCUT_ACTION,CB_SETCURSEL,4,0);
                SetDlgItemTextW(call->hwnd,IDC_EDITOR_SHORTCUT_KEY,L"Shift+J");
                SendMessageW(call->hwnd,WM_COMMAND,IDOK,0);
            }
            wchar_t sheet[2048]{};
            GetDlgItemTextW(call->hwnd,IDC_EDITOR_SHORTCUT_SHEET,sheet,DWORD(std::size(sheet)));
            verified=std::wstring_view(sheet).find(reset ? L"Pen   P" : L"Pen   Shift+J")!=std::wstring_view::npos;
            PostMessageW(call->hwnd,WM_COMMAND,IDCANCEL,0);
        }
        return CallNextHookEx(nullptr,code,wp,lp);
    },nullptr,GetCurrentThreadId());
    if (!hook) Check(E_FAIL);
    struct Unhook { HHOOK hook; ~Unhook() { UnhookWindowsHookEx(hook); } } unhook{hook};
    command(ShortcutsId);
    if (!verified || first->ShortcutCommand('P',false) || first->ShortcutCommand('J',false) ||
        first->ShortcutCommand('J',true)!=ToolBase+Pen) Check(E_INVALIDARG);
    const auto second=OpenEditor(source,false,false,false);
    reopened.window=second->window;
    std::array<BYTE,256> keys{};
    Check(GetKeyboardState(keys.data()) ? S_OK : E_FAIL);
    std::array<BYTE,256> shift{};
    shift[VK_SHIFT]|=0x80;
    Check(SetKeyboardState(shift.data()) ? S_OK : E_FAIL);
    SendMessageW(second->window,WM_KEYDOWN,'J',0);
    SetKeyboardState(keys.data());
    if (second->tool!=Pen) Check(E_BOUNDS);
    reset=true;
    verified=false;
    command(ShortcutsId);
    if (!verified || ReadEditorPreferences().keys!=EditorPreferences{}.keys) Check(E_UNEXPECTED);
}
void TestEditorHandoffs() {
    const Image source{148,108,std::vector<BYTE>(148*108*4,255)};
    const auto editor=OpenEditor(source,false,false,false);
    struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
    auto doc=editor->Current();
    auto mark=editor->NewMark(Rectangle,{{22,18},{90,70}});
    mark.color=0x336699;
    mark.filled=true;
    doc.marks.push_back(mark);
    editor->Save(std::move(doc));
    const auto expected=editor->Flatten(editor->sanitizedExport);
    if (expected.pixels==source.pixels) Check(E_FAIL);
    SendMessageW(close.window,WM_COMMAND,CopyId,0);
    const auto copied=ReadClipboardImage(close.window);
    if (copied.width!=expected.width || copied.height!=expected.height || copied.pixels!=expected.pixels ||
        !IsClipboardFormatAvailable(RegisterClipboardFormatW(L"PNG"))) Check(E_FAIL);
    SendMessageW(close.window,WM_COMMAND,PinId,0);
    TestPinnedImage(expected);
    const auto [dragged,name]=editor->DragImage();
    if (!name.ends_with(L".png") || dragged.pixels!=expected.pixels) Check(E_FAIL);
    TestPngDrag(dragged,name);
}
namespace {
thread_local bool testSaveOpened;
UINT_PTR CALLBACK CancelTestSave(HWND dialog,UINT message,WPARAM,LPARAM data) {
    if (message==WM_NOTIFY && reinterpret_cast<const NMHDR*>(data)->code==CDN_INITDONE) {
        testSaveOpened=true;
        PostMessageW(GetParent(dialog),WM_COMMAND,IDCANCEL,0);
    }
    return 0;
}
}
void TestPinActions() {
    const Image source{24,18,std::vector<BYTE>(24*18*4,255)};
    const auto pin=OpenEditor(source,true,false)->window;
    struct Close { HWND pin,editor{}; ~Close(){ if (editor) DestroyWindow(editor); DestroyWindow(pin); } } close{pin};
    SendMessageW(pin,WM_COMMAND,CopyId,0);
    if (ReadClipboardImage(pin).pixels!=source.pixels) Check(E_FAIL);
    SendMessageW(pin,WM_COMMAND,EditPinnedId,0);
    EnumThreadWindows(GetCurrentThreadId(),[](HWND hwnd,LPARAM data)->BOOL {
        wchar_t name[64]{};
        if (!GetClassNameW(hwnd,name,DWORD(std::size(name))) || std::wstring_view(name)!=EditorClass) return TRUE;
        const auto editor=reinterpret_cast<Editor*>(GetWindowLongPtrW(hwnd,GWLP_USERDATA));
        if (editor && !editor->pinned && editor->window==hwnd) {
            *reinterpret_cast<HWND*>(data)=hwnd;
            return FALSE;
        }
        return TRUE;
    },LPARAM(&close.editor));
    if (!close.editor || reinterpret_cast<Editor*>(GetWindowLongPtrW(close.editor,GWLP_USERDATA))->image.pixels!=source.pixels)
        Check(E_FAIL);
    testSaveOpened=false;
    reinterpret_cast<Editor*>(GetWindowLongPtrW(pin,GWLP_USERDATA))->saveHook=CancelTestSave;
    SendMessageW(pin,WM_COMMAND,SaveId,0);
    if (!testSaveOpened || !IsWindow(pin) ||
        reinterpret_cast<Editor*>(GetWindowLongPtrW(pin,GWLP_USERDATA))->image.pixels!=source.pixels) Check(E_FAIL);
}
void TestEditorKeyboardLayout() {
    const Image source{148,108,std::vector<BYTE>(148*108*4,255)};
    const auto editor=OpenEditor(source,false,false,false);
    struct Close { HWND window; ~Close() { DestroyWindow(window); } } close{editor->window};
    const auto key=[&](UINT value){ SendMessageW(close.window,WM_KEYDOWN,value,0); };
    const auto focus=[&](UINT id) {
        for (int i=0;i<30 && editor->keyboardChip!=id;++i) key(VK_TAB);
        if (editor->keyboardChip!=id) Check(E_FAIL);
    };
    editor->saveHook=CancelTestSave;
    for (UINT dpi : {96u,144u,192u}) {
        const RECT bounds{0,0,MulDiv(680,dpi,96),MulDiv(520,dpi,96)};
        SendMessageW(close.window,WM_DPICHANGED,MAKEWPARAM(dpi,dpi),LPARAM(&bounds));
        if (editor->uiScale!=dpi/96.f || editor->PixelSize(editor->Current())!=std::pair{148u,108u}) Check(E_FAIL);
        editor->keyboardChip=0;
        focus(GroupBase+DrawGroup);
        key(VK_RETURN);
        if (editor->openGroup!=DrawGroup) Check(E_FAIL);
        focus(CopyId);
        key(VK_RETURN);
        if (ReadClipboardImage(close.window).pixels!=source.pixels) Check(E_FAIL);
        focus(SaveId);
        testSaveOpened=false;
        key(VK_RETURN);
        if (!testSaveOpened) Check(E_FAIL);
        SendMessageW(close.window,WM_COMMAND,ToolBase+SelectTool,0);
    }
}
Image Round12EditorProof(ID3D11Device* device,unsigned check) {
    constexpr unsigned width=260,height=180;
    const Image source{width,height,std::vector<BYTE>(width*height*4,255)};
    Editor editor(source);
    editor.Device(device);
    Document doc;
    const auto pixel=[](const Image& image,unsigned x,unsigned y,unsigned c) {
        if (x>=image.width || y>=image.height) Check(E_BOUNDS);
        return image.pixels[(size_t(y)*image.width+x)*4+c];
    };
    const auto dark=[&](const Image& image,unsigned left,unsigned right,unsigned top,unsigned bottom) {
        unsigned count{};
        for (unsigned y=top;y<bottom;++y) for (unsigned x=left;x<right;++x)
            if (pixel(image,x,y,0)<120) ++count;
        return count;
    };
    const auto render=[&](const Document& state) {
        editor.Save(state);
        return editor.Flatten();
    };
    switch (check) {
    case 4: {
        auto curve=editor.NewMark(Highlighter,{{22,90},{70,45},{124,90},{178,135},{228,90}});
        curve.stroke=18;
        curve.color=0x80FF80;
        doc.marks={curve};
        const auto single=render(doc);
        doc.marks.push_back(curve);
        auto overlap=render(doc);
        if (pixel(single,70,45,2)<193 || pixel(single,70,45,2)>206 ||
            pixel(overlap,70,45,2)<149 || pixel(overlap,70,45,2)>166 ||
            pixel(overlap,70,45,1)!=255 || pixel(overlap,70,23,2)!=255) Check(E_FAIL);
        break;
    }
    case 15: {
        auto mark=editor.NewMark(Polyline,{{23,92},{97,56},{212,112}});
        mark.color=0x213449;
        mark.stroke=4;
        for (size_t i=0;i+1<mark.points.size();++i) mark.curves.push_back(CurveThrough(mark.points,i));
        doc.marks={mark};
        const auto before=render(doc);
        auto split=mark;
        InsertPathVertex(split,1);
        for (unsigned i=0;i<=40;++i) {
            const auto t=float(i)/40;
            const auto wanted=SplitCurve(mark.points[0],mark.curves[0],t).first.point3;
            const auto j=t>.5f ? 1u : 0u;
            const auto sample=SplitCurve(split.points[j],split.curves[j],2*t-j).first.point3;
            if (std::hypot(sample.x-wanted.x,sample.y-wanted.y)>.001f) Check(E_FAIL);
        }
        doc.marks={split};
        const auto subdivided=render(doc);
        const auto sample=SplitCurve(split.points[0],split.curves[0],.5f).first.point3;
        if (!HitMark(split,sample,2) || !dark(before,unsigned(sample.x)-4,unsigned(sample.x)+4,
            unsigned(sample.y)-4,unsigned(sample.y)+4)) Check(E_FAIL);
        ResizeMark(doc.marks.front(),split,TangentHandleBase,{35,143});
        if (render(doc).pixels==subdivided.pixels) Check(E_FAIL);
        editor.StepRevision(false,520,410);
        if (editor.Flatten().pixels!=subdivided.pixels) Check(E_FAIL);
        doc=editor.Current();
        break;
    }
    case 19: {
        for (unsigned i=0;i<3;++i) {
            const auto x=16.f+i*82;
            auto mark=editor.NewMark(Rectangle,{{x,35},{x+62,125}});
            mark.color=0x273141;
            mark.filled=i!=0;
            mark.fillPattern=i==2;
            if (HitMark(mark,{x+24,60},2)!=(i!=0) || !HitMark(mark,{x,60},2)) Check(E_FAIL);
            doc.marks.push_back(std::move(mark));
        }
        const auto image=render(doc);
        const auto hatch=dark(image,190,220,50,100);
        if (dark(image,30,60,50,100)!=0 || dark(image,110,140,50,100)!=1500 ||
            hatch<280 || hatch>460) Check(E_FAIL);
        break;
    }
    case 20: case 21: {
        auto mark=editor.NewMark(Text,{{25,20},{237,160}});
        mark.fixedTextBox=true;
        mark.text=L"One two three four five six seven eight.";
        mark.font=19;
        mark.color=0x18314A;
        mark.textStyle={2,15,2,0,0xF8D981};
        doc.marks={mark};
        const auto wide=render(doc);
        ResizeMark(doc.marks.front(),mark,3,{129,90});
        const auto narrow=render(doc);
        if (wide.pixels==narrow.pixels || !dark(narrow,25,129,66,114) ||
            pixel(narrow,27,155,2)!=0xF8 || pixel(narrow,235,155,2)!=255) Check(E_FAIL);
        if (check==21) {
            const auto styled=doc.marks.front();
            auto& variant=doc.marks.front();
            variant.textStyle.vertical=1;
            variant.textStyle.horizontal=1;
            const auto aligned=render(doc);
            if (aligned.pixels==narrow.pixels) Check(E_INVALIDARG);
            if (dark(aligned,25,129,20,28) || !dark(aligned,25,129,132,160)) Check(E_BOUNDS);
            variant=styled;
            for (const auto flag : {1u,2u,4u,8u}) {
                variant.textStyle.flags=styled.textStyle.flags^flag;
                if (render(doc).pixels==narrow.pixels) Check(HRESULT_FROM_WIN32(ERROR_INVALID_DATA+flag));
            }
            variant.textStyle=styled.textStyle;
            variant.textStyle.family=3;
            if (render(doc).pixels==narrow.pixels) Check(E_NOINTERFACE);
            variant=styled;
            variant.color=0x3456F0;
            if (render(doc).pixels==narrow.pixels) Check(E_POINTER);
            variant=styled;
        }
        break;
    }
    case 22: {
        auto label=editor.NewMark(Callout,{{94,35},{242,94}});
        label.fixedTextBox=true;
        label.text=L"Check this";
        label.tip=D2D1_POINT_2F{24,139};
        label.knee=D2D1_POINT_2F{75,65};
        label.color=0x18314A;
        label.textStyle.fill=0xF1D975;
        doc.marks={label};
        const auto before=render(doc);
        auto& mark=doc.marks.front();
        ResizeMark(mark,label,7,{115,65});
        const auto resized=mark;
        ResizeMark(mark,resized,12,{35,149});
        TranslateMark(mark,8,0);
        const auto connection=mark.CalloutConnection();
        const auto after=render(doc);
        if (connection.x!=123 || mark.tip->x!=43 || mark.knee->x!=83 ||
            !dark(after,80,124,62,69) || before.pixels==after.pixels) Check(E_FAIL);
        break;
    }
    case 23: {
        auto mark=editor.NewMark(Emoji,{{22,25}});
        mark.fixedTextBox=true;
        mark.points.push_back({90,90});
        doc.marks={mark};
        const auto original=render(doc);
        TranslateMark(doc.marks.front(),100,35);
        const auto moved=render(doc);
        if (!dark(original,22,90,25,90) || dark(moved,22,90,25,90) || !dark(moved,122,190,60,125))
            Check(E_FAIL);
        break;
    }
    case 24: {
        auto mark=editor.NewMark(Step,{{70,60}},7);
        mark.color=0x213449;
        mark.tip=D2D1_POINT_2F{137,105};
        doc.marks={mark};
        const auto before=render(doc);
        ResizeMark(doc.marks.front(),mark,12,{200,140});
        const auto after=render(doc);
        if (pixel(before,137,105,0)>=100 || pixel(after,200,140,0)>=100 ||
            pixel(after,69,51,0)!=pixel(before,69,51,0) || doc.marks.front().step!=7) Check(E_FAIL);
        break;
    }
    case 25: {
        const auto add=[&](Tool kind,float x,float y) {
            auto next=editor.Current();
            next.marks.push_back(editor.NewMark(kind,{{x,y}},editor.NextCounter(kind)));
            editor.Save(std::move(next));
        };
        editor.Renumber(Step,3);
        add(Step,32,45);
        add(Letter,32,104);
        add(Step,75,45);
        editor.counterSeries=1;
        editor.Renumber(Step,7);
        editor.Renumber(Letter,4);
        add(Step,135,45);
        add(Letter,135,104);
        add(Letter,178,104);
        const auto original=editor.Flatten();
        editor.counterSeries=0;
        editor.Renumber(Step,1);
        const auto& numbered=editor.Current().marks;
        if (numbered[0].step!=1 || numbered[1].step!=1 || numbered[2].step!=2 ||
            numbered[3].step!=7 || numbered[4].step!=4 || numbered[5].step!=5 ||
            editor.Flatten().pixels==original.pixels) Check(E_FAIL);
        editor.StepRevision(false,900,500);
        if (editor.Current().counterStarts[0][0]!=3 || editor.NextCounter(Step)!=5 ||
            editor.Flatten().pixels!=original.pixels) Check(E_FAIL);
        doc=editor.Current();
        break;
    }
    case 57: {
        auto target=editor.NewMark(Rectangle,{{70,42},{111,66}});
        auto moving=editor.NewMark(Rectangle,{{61,90},{102,114}});
        doc.marks={target,moving};
        editor.Save(doc);
        editor.picked=1;
        editor.snapping=true;
        const auto fromOther=editor.Snap({67,88,108,112},doc,true);
        if (fromOther.x!=3 || !editor.guideX || *editor.guideX!=70) Check(E_FAIL);
        const auto fromSource=editor.Snap({-2,88,44,99},doc,true);
        if (fromSource.x!=2 || fromSource.y!=2 || editor.guideX!=0 || editor.guideY!=90) Check(E_FAIL);
        editor.offset={20,135};
        const auto visible=RenderPixels(editor.graphics,device,520,410,[&]{editor.View(520,410);});
        editor.snapping=false;
        const auto without=editor.Snap({-2,87,44,98},doc,true);
        const auto hidden=RenderPixels(editor.graphics,device,520,410,[&]{editor.View(520,410);});
        if (without.x || without.y || editor.guideX || editor.guideY || visible.pixels==hidden.pixels) Check(E_FAIL);
        return visible;
    }
    case 58: {
        const auto contains=[&](UINT id) {
            const auto commands=editor.ContextCommands();
            return std::any_of(commands.begin(),commands.end(),[&](const auto& item){return item.first==id;});
        };
        doc.marks={editor.NewMark(Rectangle,{{35,30},{110,100}}),
            editor.NewMark(Text,{{128,35},{248,110}})};
        doc.marks[1].text=L"Review changes";
        editor.Save(doc);
        editor.picked=0;
        if (!contains(FillBase+2) || !contains(MarkDeleteId) || contains(TextBoldId)) Check(E_FAIL);
        editor.picked=1;
        if (contains(FillBase+2) || !contains(TextBoldId) || !contains(MarkDuplicateId)) Check(E_FAIL);
        for (float w : {580.f,675.f,960.f}) {
            const auto button=editor.ContextButton(w);
            if (!button || button->left<0 || button->right>=w-RailWidth) Check(E_BOUNDS);
            for (unsigned i=0;i<25 && editor.keyboardChip!=ContextStyleId;++i) editor.FocusNext(w,460,false);
            if (editor.keyboardChip!=ContextStyleId) Check(E_FAIL);
        }
        editor.offset={35,135};
        return RenderPixels(editor.graphics,device,580,460,[&]{editor.View(580,460);});
    }
    case 64: {
        editor.keyboardChip=CopyId;
        editor.offset={30,100};
        constexpr float uiWidth=580,uiHeight=420;
        Image result{2030,1050,std::vector<BYTE>(2030ull*1050*4,255)};
        unsigned x{},y{};
        for (float scale : {1.f,1.5f,2.f}) {
            editor.uiScale=scale;
            const auto frame=RenderPixels(editor.graphics,device,UINT(uiWidth*scale),UINT(uiHeight*scale),[&] {
                editor.graphics.draw->SetDpi(scale*96,scale*96);
                editor.View(uiWidth,uiHeight);
            });
            editor.graphics.draw->SetDpi(96,96);
            if (scale==2) { x=870; y=0; }
            for (unsigned row=0;row<frame.height;++row)
                memcpy(result.pixels.data()+4*(size_t(row+y)*result.width+x),
                    frame.pixels.data()+size_t(row)*frame.width*4,frame.width*4ull);
            y+=frame.height;
        }
        return result;
    }
    case 48: case 50: case 51: {
        auto a=editor.NewMark(Rectangle,{{32,24},{72,54}});
        auto b=editor.NewMark(Ellipse,{{110,68},{146,98}});
        a.filled=b.filled=true;
        a.color=0x174680; b.color=0xB83F54;
        doc.marks={a,b};
        editor.offset={50,98};
        editor.Save(doc);
        editor.picked=0;
        if (check==48) {
            const auto box=a.Bounds();
            const auto grip=editor.RotationGrip(box,520,410);
            if (!grip || grip->y<box.bottom || !HandleNear({grip->x+7,grip->y},*grip,1) ||
                HandleNear({grip->x+9,grip->y},*grip,1) || HandleNear({grip->x+5,grip->y},*grip,2))
                Check(E_FAIL);
        } else if (check==50) {
            auto single=a;
            ResizeMark(single,a,3,{12,43});
            if (single.Bounds().left!=32 || single.Bounds().right!=33 || single.Bounds().top!=24)
                Check(E_FAIL);
            doc.marks[0].group=doc.marks[1].group=1;
            const auto original=doc;
            const auto box=editor.SelectionBounds(doc);
            editor.ResizeGroup(doc,original,4,{box.left-10,box.top-10});
            const auto crossed=editor.SelectionBounds(doc);
            if (crossed.left!=box.left || crossed.top!=box.top || crossed.right<=box.left || crossed.bottom<=box.top)
                Check(E_FAIL);
            editor.ResizeGroup(doc,original,4,{203,135});
            const auto resized=editor.SelectionBounds(doc);
            if (resized.left!=box.left || resized.top!=box.top || resized.right!=203 || resized.bottom!=135 ||
                std::abs((doc.marks[0].Bounds().right-box.left)/(resized.right-box.left)-40.f/114)>.001f)
                Check(E_FAIL);
            editor.Save(doc);
        } else {
            const auto before=editor.Flatten();
            editor.RotateSelection(doc,editor.Current(),43,true);
            if (doc.marks[0].angle!=45 || doc.marks[1].angle ||
                std::hypot(Center(doc.marks[0].Bounds()).x-52,Center(doc.marks[0].Bounds()).y-39)>.001f)
                Check(E_FAIL);
            editor.Save(doc);
            if (editor.Flatten().pixels==before.pixels) Check(E_FAIL);
            editor.StepRevision(false,520,410);
            if (editor.Flatten().pixels!=before.pixels) Check(E_FAIL);
            doc.marks={a,b};
            doc.marks[0].group=doc.marks[1].group=1;
            const auto group=doc;
            editor.picked=0;
            editor.RotateSelection(doc,group,89,true);
            const auto bounds=editor.SelectionBounds(group);
            const auto center=Center(bounds);
            const auto turned=Center(doc.marks[0].Bounds());
            if (doc.marks[0].angle!=90 || doc.marks[1].angle!=90 ||
                std::abs(turned.x-(center.x+center.y-39))>.001f ||
                std::abs(turned.y-(center.y+52-center.x))>.001f) Check(E_FAIL);
            editor.Save(doc);
        }
        return RenderPixels(editor.graphics,device,520,410,[&]{editor.View(520,410);});
    }
    case 42: case 43: {
        ChangeBackground(nullptr,editor,PaddingBase+1);
        doc=editor.Current();
        doc.background.color=0x214985;
        const auto solid=render(doc);
        if (pixel(solid,0,0,2)!=0x21 || pixel(solid,18,20,1)!=0x49) Check(E_FAIL);
        ChangeBackground(nullptr,editor,GradientId);
        const auto gradient=editor.Flatten();
        auto pattern=std::make_shared<Image>(VisualFixture(device));
        ChangeBackground(nullptr,editor,BgWallpaperId,std::move(pattern));
        const auto wallpaper=editor.Flatten();
        if (gradient.pixels==solid.pixels || wallpaper.pixels==gradient.pixels ||
            pixel(gradient,0,0,2)==pixel(gradient,300,204,2)) Check(E_FAIL);
        ChangeBackground(nullptr,editor,BgFrameId);
        ChangeBackground(nullptr,editor,BgInsetId);
        ChangeBackground(nullptr,editor,ShadowId);
        doc=editor.Current();
        const auto frame=editor.Flatten();
        if (frame.width!=width+70 || frame.height!=height+70 || pixel(frame,34,75,0)!=0xF8 ||
            pixel(frame,25,75,0)!=0x4A || pixel(frame,35,75,0)!=255 ||
            pixel(frame,34+width,75,0)!=255) Check(E_FAIL);
        auto unshaded=doc;
        unshaded.background.shadow=false;
        const auto without=render(unshaded);
        if (pixel(frame,20,80,0)>=pixel(without,20,80,0)) Check(E_FAIL);
        break;
    }
    default: Check(E_INVALIDARG);
    }
    const auto result=render(doc);
#ifdef WINSHOT_USE_RUST_CORE
    const auto bytes=ProjectBytes(editor);
    Project project;
    if (winshot_project_load(bytes.data(),bytes.size(),&project.value)!=WINSHOT_OK) Check(E_FAIL);
    Editor reopened(source);
    reopened.Device(device);
    LoadProject(reopened,project);
    const auto again=reopened.Flatten();
    if (again.width!=result.width || again.height!=result.height || again.pixels!=result.pixels) Check(E_UNEXPECTED);
#endif
    return result;
}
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
