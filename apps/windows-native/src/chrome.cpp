#include "chrome.hpp"
#include <dwmapi.h>

namespace ws::ui {
namespace {
// The constexpr catalog is packed path data. Only Glyph builds COM geometry.
struct VectorPart { const int16_t* path; float width; bool fill; float opacity; };
struct IconData { const VectorPart* parts; size_t count; };
#include "chrome_icons.inc"
static_assert(std::size(Catalog) == size_t(Icon::Count));

ComPtr<ID2D1PathGeometry> Geometry(ID2D1Factory* factory, const VectorPart& part) {
    ComPtr<ID2D1PathGeometry> geometry;
    ComPtr<ID2D1GeometrySink> sink;
    ws::Check(factory->CreatePathGeometry(&geometry));
    ws::Check(geometry->Open(&sink));
    bool open = false;
    const auto point = [](const int16_t*& input) {
        const D2D1_POINT_2F value{float(input[0])/512,float(input[1])/512};
        input+=2;
        return value;
    };
    auto input=part.path;
    while (*input!=32767) {
        switch (*input++) {
        case 32760: // Move
            if (open) sink->EndFigure(D2D1_FIGURE_END_OPEN);
            sink->BeginFigure(point(input),part.fill ? D2D1_FIGURE_BEGIN_FILLED : D2D1_FIGURE_BEGIN_HOLLOW);
            open=true;
            break;
        case 32761: sink->AddLine(point(input)); break;
        case 32762: sink->AddBezier(D2D1_BEZIER_SEGMENT{point(input),point(input),point(input)}); break;
        case 32763: sink->AddQuadraticBezier(D2D1_QUADRATIC_BEZIER_SEGMENT{point(input),point(input)}); break;
        case 32764: sink->EndFigure(D2D1_FIGURE_END_CLOSED); open=false; break;
        default: ws::Check(E_INVALIDARG);
        }
    }
    if (open) sink->EndFigure(D2D1_FIGURE_END_OPEN);
    ws::Check(sink->Close());
    return geometry;
}
}

void Glyph(Graphics& g, Icon icon, D2D1_RECT_F box, float size, D2D1_COLOR_F color) {
    ComPtr<ID2D1Factory> factory;
    g.draw->GetFactory(&factory);
    if (!g.iconStroke) {
        const auto stroke = D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND,
            D2D1_CAP_STYLE_FLAT, D2D1_LINE_JOIN_ROUND);
        ws::Check(factory->CreateStrokeStyle(stroke, nullptr, 0, &g.iconStroke));
    }
    const auto index = size_t(icon);
    const auto& data = Catalog[index];
    if (!g.iconGeometry) g.iconGeometry=std::make_unique<Graphics::IconGeometry>();
    auto found=g.iconGeometry->find(index);
    if (found==g.iconGeometry->end()) {
        std::vector<ComPtr<ID2D1PathGeometry>> paths;
        paths.reserve(data.count);
        for (size_t i=0;i<data.count;++i) paths.push_back(Geometry(factory.Get(),data.parts[i]));
        found=g.iconGeometry->emplace(index,std::move(paths)).first;
    }
    const auto& geometry=found->second;
    D2D1_MATRIX_3X2_F parent{};
    g.draw->GetTransform(&parent);
    g.draw->SetTransform(D2D1::Matrix3x2F::Scale(size / 24, size / 24) *
        D2D1::Matrix3x2F::Translation((box.left + box.right - size) / 2,
            (box.top + box.bottom - size) / 2) * parent);
    for (size_t i = 0; i < data.count; ++i) {
        const auto& part = data.parts[i];
        g.brush->SetColor({color.r, color.g, color.b, color.a * part.opacity});
        if (part.fill) g.draw->FillGeometry(geometry[i].Get(), g.brush.Get());
        else g.draw->DrawGeometry(geometry[i].Get(), g.brush.Get(), part.width, g.iconStroke.Get());
    }
    g.draw->SetTransform(parent);
}

bool Contains(D2D1_RECT_F box, D2D1_POINT_2F point) {
    return point.x >= box.left && point.x < box.right && point.y >= box.top && point.y < box.bottom;
}
void Outline(Graphics& g, D2D1_RECT_F box, float radius, D2D1_COLOR_F color) {
    g.brush->SetColor(color);
    g.draw->DrawRoundedRectangle({{box.left + .5f, box.top + .5f, box.right - .5f, box.bottom - .5f},
        radius, radius}, g.brush.Get());
}
ComPtr<IDWriteTextFormat> Format(Graphics& g, float size, bool center, bool bold, PCWSTR family) {
    ComPtr<IDWriteTextFormat> format;
    ws::Check(g.text->CreateTextFormat(family, nullptr,
        bold ? DWRITE_FONT_WEIGHT_SEMI_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, size, L"", &format));
    ws::Check(format->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER));
    ws::Check(format->SetTextAlignment(center ? DWRITE_TEXT_ALIGNMENT_CENTER : DWRITE_TEXT_ALIGNMENT_LEADING));
    ws::Check(format->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP));
    return format;
}
void Text(Graphics& g, std::wstring_view value, D2D1_RECT_F box, IDWriteTextFormat* format, D2D1_COLOR_F color) {
    g.brush->SetColor(color);
    g.draw->DrawTextW(value.data(), UINT32(value.size()), format, box, g.brush.Get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
}
void DarkTitle(HWND hwnd) {
    const BOOL dark = TRUE;
    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));
    const auto round=DWMWCP_ROUND;
    DwmSetWindowAttribute(hwnd,DWMWA_WINDOW_CORNER_PREFERENCE,&round,sizeof(round));
}
ComPtr<ID3D11Device> SurfaceDevice(Graphics& g) {
    ComPtr<ID3D11Device> device;
    ws::Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, nullptr));
    g.Open(device.Get());
    g.Text();
    return device;
}
void Blit(HDC dc, const Image& image, RECT destination) {
    if (!image.width || !image.height) return;
    BITMAPINFO info{};
    info.bmiHeader = {sizeof(BITMAPINFOHEADER),LONG(image.width),-LONG(image.height),1,32,BI_RGB};
    StretchDIBits(dc,destination.left,destination.top,Width(destination),Height(destination),
        0,0,image.width,image.height,image.pixels.data(),&info,DIB_RGB_COLORS,SRCCOPY);
}
HBRUSH DarkBrush(HDC dc, bool field) {
    static const auto background = CreateSolidBrush(RGB(28,28,30));
    static const auto input = CreateSolidBrush(RGB(56,56,59));
    SetTextColor(dc,RGB(242,242,244));
    SetBkColor(dc,field ? RGB(56,56,59) : RGB(28,28,30));
    return field ? input : background;
}
void DarkButton(const DRAWITEMSTRUCT& item, bool primary) {
    const auto dc=item.hDC;
    const auto rect=item.rcItem;
    FillRect(dc,&rect,DarkBrush(dc));
    const auto face=CreateSolidBrush(primary ? (item.itemState&ODS_SELECTED ? RGB(0,96,223) : RGB(10,115,224)) :
        (item.itemState&ODS_SELECTED ? RGB(69,69,74) : RGB(56,56,59)));
    const auto oldBrush=SelectObject(dc,face);
    const auto oldPen=SelectObject(dc,GetStockObject(NULL_PEN));
    RoundRect(dc,rect.left,rect.top,rect.right,rect.bottom,12,12);
    SelectObject(dc,oldPen);
    SelectObject(dc,oldBrush);
    DeleteObject(face);
    wchar_t label[100]{};
    GetWindowTextW(item.hwndItem,label,int(std::size(label)));
    SetBkMode(dc,TRANSPARENT);
    if (item.itemState&ODS_DISABLED) SetTextColor(dc,RGB(145,145,149));
    RECT text=rect;
    DrawTextW(dc,label,-1,&text,DT_CENTER|DT_VCENTER|DT_SINGLELINE);
    if (item.itemState&ODS_FOCUS) {
        InflateRect(&text,-3,-3);
        DrawFocusRect(dc,&text);
    }
}
}
