#pragma once
#include "graphics.hpp"

namespace ws::ui {
constexpr D2D1_COLOR_F Color(uint32_t rgb,float alpha=1) {
    return {float((rgb>>16)&255)/255,float((rgb>>8)&255)/255,float(rgb&255)/255,alpha};
}
inline constexpr auto Canvas=Color(0x1C1C1E);
inline constexpr auto Chrome=Color(0x262628);
inline constexpr auto Raised=Color(0x2E2E30);
inline constexpr auto Field=Color(0x38383B);
inline constexpr auto Accent=Color(0x0A84FF);
inline constexpr auto Primary=Color(0x0A73E0);
inline constexpr auto Destructive=Color(0xD42B21);
inline constexpr auto Ink=Color(0xF2F2F4);
inline constexpr auto Muted=Color(0xFFFFFF,.70f);
inline constexpr auto Disabled=Color(0xFFFFFF,.40f);
inline constexpr auto Hairline=Color(0xFFFFFF,.12f);
inline constexpr auto Selected=Color(0x3A3A40);

enum class Icon : unsigned char { Undo, Redo, Crop, Rotate, Pan, Cursor, DrawGroup, Shapes, TextGroup, Effects, Photo, AddImage, Arrow, SelectBox, Lasso, TextSelect, Pen, Highlighter, Eraser, Rect, Ellipse, Polygon, ShapeCloud, Polyline, Line, Counter, TextBox, Callout, Pixelate, Spotlight, Magnifier, Background, AddCapture, ExtractText, Gif, Plus, Minus, FitPage, FitWidth, FitHeight, FitScreen, Download, Grip, Pin, Copy, More, Gear, Keyboard, Video, Eyedropper, Check, ChevronDown, Refresh, Play, Trash, Sliders, Camera, Info, TaskView, CopyTo, Share, SortDescending, CardPin, CardClose, CardEdit, CardSave, CardCopy, Mic, Speaker, Snap, NoSnap, Pause, Stop, Search, Count };
void Glyph(Graphics& g, Icon icon, D2D1_RECT_F box, float size = 16, D2D1_COLOR_F color = Ink);
bool Contains(D2D1_RECT_F box, D2D1_POINT_2F point);
void Outline(Graphics& g, D2D1_RECT_F box, float radius, D2D1_COLOR_F color = Hairline);
ComPtr<IDWriteTextFormat> Format(Graphics& g, float size, bool center = false,
    bool bold = false, PCWSTR family = L"Segoe UI");
void Text(Graphics& g, std::wstring_view value, D2D1_RECT_F box,
    IDWriteTextFormat* format, D2D1_COLOR_F color = Ink);
void DarkTitle(HWND hwnd);
ComPtr<ID3D11Device> SurfaceDevice(Graphics& g);
void Blit(HDC dc, const Image& image, RECT destination);
HBRUSH DarkBrush(HDC dc, bool field = false);
void DarkButton(const DRAWITEMSTRUCT& item, bool primary = false);
}
