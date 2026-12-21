#include "native.hpp"
#include "resource.h"
#include <shellscalingapi.h>
#include <algorithm>
#include <cmath>

namespace ws {
UINT MonitorDpi(HMONITOR monitor,bool physical) {
    UINT x{}, y{};
    return SUCCEEDED(GetDpiForMonitor(monitor,physical ? MDT_RAW_DPI : MDT_EFFECTIVE_DPI,&x,&y)) && x ? x : 96;
}
namespace {
thread_local std::vector<MeasurementGuide> guides;
enum Unit { Pixels,Dips,Points,Inches,Millimeters,Centimeters };
std::array<std::wstring,3> Distance(POINT a,POINT b,Unit unit,double dpi) {
    const auto x=std::abs(double(a.x)-b.x), y=std::abs(double(a.y)-b.y);
    const double factors[]{1,96,72,1,25.4,2.54};
    constexpr PCWSTR suffix[]{L"px",L"dip",L"pt",L"in",L"mm",L"cm"};
    std::array<std::wstring,3> result;
    const double values[]{x,y,std::hypot(x,y)};
    for (size_t i=0;i<result.size();++i) {
        wchar_t label[64]{};
        swprintf_s(label,L"%.*f %s",unit<=Dips ? 0 : 2,values[i]*factors[unit]/(unit==Pixels ? 1 : dpi),suffix[unit]);
        result[i]=label;
    }
    return result;
}
std::pair<double,double> MeasureContrast(const Desktop& desktop,POINT foreground,POINT background) {
    const auto sample=[&](POINT point) {
        return desktop.Crop({point.x,point.y,point.x+1,point.y+1});
    };
    const auto a=sample(foreground), b=sample(background);
    const auto luminance=[](const Image& image,bool apca) {
        const auto linear=[apca](double c) {
            return apca ? pow(c,2.4) : c<=0.04045 ? c/12.92 : pow((c+0.055)/1.055,2.4);
        };
        const auto r=linear(image.pixels[2]/255.0), g=linear(image.pixels[1]/255.0), b=linear(image.pixels[0]/255.0);
        const auto y=apca ? .2126729*r+.7151522*g+.072175*b : .2126*r+.7152*g+.0722*b;
        return apca ? y+pow(std::max(0.0,.022-y),1.414) : y;
    };
    const auto x=luminance(a,false), y=luminance(b,false);
    const auto wcag=(std::max(x,y)+.05)/(std::min(x,y)+.05);
    const auto ink=luminance(a,true), paper=luminance(b,true);
    if (std::abs(paper-ink)<.0005) return {wcag,0};
    const auto forward=paper>ink;
    const auto value=forward ? pow(paper,.56)-pow(ink,.57) : pow(ink,.62)-pow(paper,.65);
    const auto raw=1.14*value;
    return {wcag,raw<.1 ? 0 : (raw-.027)*(forward ? 100 : -100)};
}
std::wstring MeasurementReport(const Desktop& desktop,POINT start,POINT end) {
    const auto monitor=MonitorFromPoint(start,MONITOR_DEFAULTTONEAREST);
    const auto effective=MonitorDpi(monitor);
    const auto physical=MonitorDpi(monitor,true);
    const auto [wcag,apca]=MeasureContrast(desktop,start,end);
    std::wstring report=L"Horizontal    Vertical    Diagonal\n";
    for (auto unit : {Pixels,Dips,Points,Inches,Millimeters,Centimeters}) {
        const auto labels=Distance(start,end,unit,unit==Dips ? effective : physical);
        report+=labels[0]+L"    "+labels[1]+L"    "+labels[2]+L"\n";
    }
    wchar_t contrast[100]{};
    swprintf_s(contrast,L"\nWCAG %.2f:1    APCA Lc %+.2f",wcag,apca);
    report+=contrast;
    size_t startOfLine{};
    while ((startOfLine=report.find(L'\n',startOfLine))!=std::wstring::npos) {
        report.insert(startOfLine,1,L'\r');
        startOfLine+=2;
    }
    return report;
}
void UpdateGuideDialog(HWND dialog,const std::vector<MeasurementGuide>& entries,size_t selected,bool refresh) {
    if (refresh) {
        SendDlgItemMessageW(dialog,IDC_MEASUREMENT_GUIDES,LB_RESETCONTENT,0,0);
        for (size_t i=0;i<entries.size();++i) {
            const auto& guide=entries[i];
            const auto distances=Distance(guide.start,guide.end,Pixels,96);
            wchar_t row[128]{};
            swprintf_s(row,L"%zu.  (%ld, %ld) to (%ld, %ld)     %ls",i+1,guide.start.x,guide.start.y,
                guide.end.x,guide.end.y,distances[2].c_str());
            SendDlgItemMessageW(dialog,IDC_MEASUREMENT_GUIDES,LB_ADDSTRING,0,LPARAM(row));
        }
        SendDlgItemMessageW(dialog,IDC_MEASUREMENT_GUIDES,LB_SETCURSEL,selected,0);
    }
    const auto valid=selected<entries.size();
    SetDlgItemTextW(dialog,IDC_MEASUREMENT_TEXT,valid ? entries[selected].report.c_str() : L"");
    EnableWindow(GetDlgItem(dialog,IDC_MEASUREMENT_COPY),valid);
    EnableWindow(GetDlgItem(dialog,IDC_MEASUREMENT_REMOVE),valid);
    EnableWindow(GetDlgItem(dialog,IDC_MEASUREMENT_UP),valid && selected>0);
    EnableWindow(GetDlgItem(dialog,IDC_MEASUREMENT_DOWN),valid && selected+1<entries.size());
    EnableWindow(GetDlgItem(dialog,IDC_MEASUREMENT_CLEAR),!entries.empty());
}
INT_PTR CALLBACK MeasurementDialog(HWND dialog,UINT message,WPARAM wparam,LPARAM lparam) {
    if (message==WM_INITDIALOG) {
        SetWindowLongPtrW(dialog,DWLP_USER,lparam);
        const auto& entries=*reinterpret_cast<const std::vector<MeasurementGuide>*>(lparam);
        UpdateGuideDialog(dialog,entries,entries.size()-1,true);
        return TRUE;
    }
    if (message!=WM_COMMAND) return FALSE;
    if (LOWORD(wparam)==IDCANCEL) { EndDialog(dialog,0); return TRUE; }
    auto& entries=*reinterpret_cast<std::vector<MeasurementGuide>*>(GetWindowLongPtrW(dialog,DWLP_USER));
    auto selected=size_t(SendDlgItemMessageW(dialog,IDC_MEASUREMENT_GUIDES,LB_GETCURSEL,0,0));
    const auto id=LOWORD(wparam);
    if (id==IDC_MEASUREMENT_GUIDES && HIWORD(wparam)==LBN_SELCHANGE) {
        UpdateGuideDialog(dialog,entries,selected,false);
        return TRUE;
    }
    if (id==IDC_MEASUREMENT_CLEAR) entries.clear();
    else if (selected>=entries.size()) return FALSE;
    else if (id==IDC_MEASUREMENT_COPY) {
        try { CopyText(dialog,entries[selected].report); }
        catch (...) { MessageBeep(MB_ICONERROR); }
        return TRUE;
    } else if (id==IDC_MEASUREMENT_UP && selected>0) {
        std::swap(entries[selected],entries[selected-1]);
        --selected;
    } else if (id==IDC_MEASUREMENT_DOWN && selected+1<entries.size()) {
        std::swap(entries[selected],entries[selected+1]);
        ++selected;
    } else if (id==IDC_MEASUREMENT_REMOVE) {
        entries.erase(entries.begin()+selected);
        selected=std::min(selected,entries.size()-1);
    } else return FALSE;
    UpdateGuideDialog(dialog,entries,selected,true);
    return TRUE;
}
}
std::span<const MeasurementGuide> MeasurementGuides() { return guides; }
void ShowMeasurement(HWND owner,const Desktop& desktop,POINT start,POINT end) {
    auto report=MeasurementReport(desktop,start,end);
    if (guides.size()==32) guides.erase(guides.begin());
    guides.push_back({start,end,std::move(report)});
    DialogBoxParamW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_MEASUREMENT),owner,MeasurementDialog,LPARAM(&guides));
}
void TestMeasurementCopy(HWND owner) {
    constexpr PCWSTR report=L"12 px    5 px    13 px\r\nWCAG 21.00:1    APCA Lc +106.04";
    std::vector<MeasurementGuide> entries{{{0,0},{12,5},report}};
    static thread_local HWND found;
    found=nullptr;
    const auto hook=SetWindowsHookExW(WH_CALLWNDPROCRET,[](int code,WPARAM wp,LPARAM lp)->LRESULT {
        if (code==HC_ACTION) {
            const auto call=reinterpret_cast<const CWPRETSTRUCT*>(lp);
            if (call->message==WM_INITDIALOG && GetDlgItem(call->hwnd,IDC_MEASUREMENT_COPY)) {
                found=call->hwnd;
                PostMessageW(found,WM_COMMAND,IDC_MEASUREMENT_COPY,0);
                PostMessageW(found,WM_COMMAND,IDCANCEL,0);
            }
        }
        return CallNextHookEx(nullptr,code,wp,lp);
    },nullptr,GetCurrentThreadId());
    if (!hook) Check(E_FAIL);
    struct Unhook { HHOOK hook; ~Unhook() { UnhookWindowsHookEx(hook); } } unhook{hook};
    if (DialogBoxParamW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_MEASUREMENT),owner,
        MeasurementDialog,LPARAM(&entries))!=0 || !found || IsWindow(found) ||
        ReadClipboardText(owner)!=report || !IsWindowEnabled(owner)) Check(E_FAIL);
}
void TestMeasurementGuides() {
    ComPtr<ID3D11Device> device;
    Check(D3D11CreateDevice(nullptr,D3D_DRIVER_TYPE_HARDWARE,nullptr,D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr,0,D3D11_SDK_VERSION,&device,nullptr,nullptr));
    Desktop desktop;
    Display display;
    desktop.bounds=display.bounds={0,0,32,32};
    display.device=device;
    device->GetImmediateContext(&display.context);
    display.snapshot=Texture(device.Get(),32,32,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_SHADER_RESOURCE);
    std::array<uint32_t,32*32> pixels{};
    pixels.fill(0xFFFFFFFF);
    display.context->UpdateSubresource(display.snapshot.Get(),0,nullptr,pixels.data(),32*4,0);
    desktop.displays.push_back(std::move(display));
    static thread_local int phase;
    static thread_local bool verified;
    phase=0;
    verified=false;
    guides.clear();
    const auto hook=SetWindowsHookExW(WH_CALLWNDPROCRET,[](int code,WPARAM wp,LPARAM lp)->LRESULT {
        const auto call=reinterpret_cast<const CWPRETSTRUCT*>(lp);
        if (code==HC_ACTION && call->message==WM_INITDIALOG && GetDlgItem(call->hwnd,IDC_MEASUREMENT_GUIDES)) {
            if (phase==1) {
                SendMessageW(call->hwnd,WM_COMMAND,IDC_MEASUREMENT_UP,0);
                wchar_t row[128]{},report[512]{};
                SendDlgItemMessageW(call->hwnd,IDC_MEASUREMENT_GUIDES,LB_GETTEXT,0,LPARAM(row));
                GetDlgItemTextW(call->hwnd,IDC_MEASUREMENT_TEXT,report,DWORD(std::size(report)));
                verified=std::wstring_view(row).find(L"(2, 2) to (8, 10)")!=std::wstring_view::npos &&
                    std::wstring_view(report).find(L"6 px    8 px    10 px")!=std::wstring_view::npos;
            }
            if (phase==2) SendMessageW(call->hwnd,WM_COMMAND,IDC_MEASUREMENT_CLEAR,0);
            PostMessageW(call->hwnd,WM_COMMAND,IDCANCEL,0);
        }
        return CallNextHookEx(nullptr,code,wp,lp);
    },nullptr,GetCurrentThreadId());
    if (!hook) Check(E_FAIL);
    struct Unhook { HHOOK hook; ~Unhook() { UnhookWindowsHookEx(hook); guides.clear(); } } unhook{hook};
    ShowMeasurement(nullptr,desktop,{0,0},{3,4});
    if (MeasurementGuides().size()!=1 || MeasurementGuides()[0].end.y!=4) Check(E_INVALIDARG);
    ++phase;
    ShowMeasurement(nullptr,desktop,{2,2},{8,10});
    if (!verified || MeasurementGuides().size()!=2 || MeasurementGuides()[0].end.y!=10 ||
        MeasurementGuides()[1].end.y!=4) Check(E_BOUNDS);
    ++phase;
    ShowMeasurement(nullptr,desktop,{0,0},{5,12});
    if (!MeasurementGuides().empty()) Check(E_UNEXPECTED);
}
void TestMeasurement(ID3D11Device* device,bool contrast) {
    if (!contrast) {
        const auto match=[](Unit unit,double dpi,const std::array<std::wstring,3>& wanted) {
            if (Distance({-1,2},{71,98},unit,dpi)!=wanted || Distance({71,98},{-1,2},unit,dpi)!=wanted) Check(E_FAIL);
        };
        match(Pixels,96,{L"72 px",L"96 px",L"120 px"});
        match(Dips,144,{L"48 dip",L"64 dip",L"80 dip"});
        match(Points,108,{L"48.00 pt",L"64.00 pt",L"80.00 pt"});
        match(Inches,96,{L"0.75 in",L"1.00 in",L"1.25 in"});
        match(Millimeters,96,{L"19.05 mm",L"25.40 mm",L"31.75 mm"});
        match(Centimeters,96,{L"1.91 cm",L"2.54 cm",L"3.18 cm"});
        return;
    }
    Desktop desktop;
    Display display;
    desktop.bounds=display.bounds={-1,0,2,1};
    display.device=device;
    device->GetImmediateContext(&display.context);
    display.snapshot=Texture(device,3,1,DXGI_FORMAT_B8G8R8A8_UNORM,D3D11_BIND_SHADER_RESOURCE);
    constexpr uint32_t colors[]{0xff000000,0xffffffff,0xff965a1e};
    display.context->UpdateSubresource(display.snapshot.Get(),0,nullptr,colors,12,0);
    desktop.displays.push_back(std::move(display));
    const auto [ab,positive]=MeasureContrast(desktop,{-1,0},{0,0});
    const auto [ba,negative]=MeasureContrast(desktop,{0,0},{-1,0});
    const auto [same,zero]=MeasureContrast(desktop,{1,0},{1,0});
    if (ab!=21 || ba!=21 || same!=1 || zero || abs(positive-106.04)>.02 || abs(negative+107.88)>.02) Check(E_FAIL);
}
}
