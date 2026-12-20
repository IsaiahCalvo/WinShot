#include "settings.hpp"
#include "chrome.hpp"
#include <dwmapi.h>
#include <shlobj.h>
#include <algorithm>
#include <cwctype>
#include <optional>
#include <windowsx.h>

namespace ws {
namespace {
constexpr const wchar_t* Fields[]{L"Capture region",L"Copy full desktop",L"Record region",L"Copy text",
    L"Pick color",L"Scrolling capture",L"All-in-one",L"Capture window",L"History",L"Capture previous region"};
std::optional<Shortcut> ParseShortcut(std::wstring text) {
    std::erase_if(text, [](wchar_t c) { return std::iswspace(c); });
    std::transform(text.begin(),text.end(),text.begin(),[](wchar_t c){ return wchar_t(std::towupper(c)); });
    if (text.empty() || text==L"UNASSIGNED") return Shortcut{};
    Shortcut out;
    size_t offset{};
    for (size_t next = text.find(L'+'); next != std::wstring::npos; next = text.find(L'+',offset)) {
        const auto part = std::wstring_view(text).substr(offset,next-offset);
        const auto flag = part == L"CTRL" ? MOD_CONTROL : part == L"ALT" ? MOD_ALT :
            part == L"SHIFT" ? MOD_SHIFT : part == L"WIN" ? MOD_WIN : 0;
        if (!flag || (out.modifiers & flag)) return {};
        out.modifiers |= flag;
        offset = next+1;
    }
    const auto tail = text.substr(offset);
    if (tail.size() == 1 && ((tail[0] >= L'A' && tail[0] <= L'Z') || (tail[0] >= L'0' && tail[0] <= L'9')))
        out.key = tail[0];
    else if (tail.size() >= 2 && tail.size() <= 3 && tail[0] == L'F' &&
        std::all_of(tail.begin()+1,tail.end(),[](wchar_t c){return c >= L'0' && c <= L'9';})) {
        const auto n = _wtoi(tail.c_str()+1);
        if (n >= 1 && n <= 24) out.key = VK_F1+n-1;
    }
    if (!out.key || !out.modifiers) return {};
    return out;
}
constexpr const wchar_t* BehaviorKeys[]{L"StartAtLogin",L"CheckUpdates",L"PlaySounds",L"ShowIcon",L"HideDesktopIcons"};
constexpr bool NativeSettings::* BehaviorFlags[]{&NativeSettings::startAtLogin,&NativeSettings::checkUpdates,
    &NativeSettings::playSounds,&NativeSettings::showIcon,&NativeSettings::hideDesktopIcons};
constexpr PCWSTR SoundNames[]{L"Default",L"Classic",L"Subtle",L"Silent"};
enum Page : unsigned { General, Shortcuts, QuickAccessPage, RecordingPage, Screenshots, Annotate, Advanced, About };
struct Option {
    Page page;
    PCWSTR key, label;
    unsigned NativeSettings::*value;
    std::initializer_list<PCWSTR> labels;
    unsigned row;
};
const Option Options[]{
    {Screenshots,L"ImageFormat",L"Image format",&NativeSettings::imageFormat,{L"PNG",L"BMP"},0},
    {Screenshots,L"ScreenshotPin",L"Pin after capture",&NativeSettings::screenshotPin,{L"Off",L"On"},1},
    {Screenshots,L"CrosshairMode",L"Crosshair mode",&NativeSettings::crosshairMode,{L"Hold Ctrl",L"Always",L"Never"},2},
    {Screenshots,L"ShowCrosshair",L"Show crosshair",&NativeSettings::showCrosshair,{L"Off",L"On"},3},
    {Screenshots,L"ShowMagnifier",L"Magnifier",&NativeSettings::showMagnifier,{L"With Ctrl or Alt",L"Always",L"Never"},4},
    {Screenshots,L"AdjustSelection",L"Adjust region before capture",&NativeSettings::adjustSelection,{L"Off",L"On"},5},
    {Screenshots,L"RememberAllInOne",L"Reuse region in All-in-one",&NativeSettings::rememberAllInOne,{L"Off",L"On"},6},
    {QuickAccessPage,L"HistoryEnabled",L"Keep capture history",&NativeSettings::historyEnabled,{L"Off",L"On"},0},
    {QuickAccessPage,L"HistoryAge",L"History retention",&NativeSettings::historyAge,{L"No time limit",L"7 days",L"30 days",L"90 days"},1},
    {RecordingPage,L"RecordingRate",L"Video frame rate",&NativeSettings::recordingRate,{L"60 fps",L"30 fps",L"24 fps"},0},
    {RecordingPage,L"GifRate",L"GIF frame rate",&NativeSettings::gifRate,{L"12 fps",L"6 fps",L"24 fps"},1},
    {Annotate,L"EditorTopmost",L"Keep editor above other windows",&NativeSettings::editorTopmost,{L"Off",L"On"},0},
    {Advanced,L"OcrJoin",L"Join OCR text into one line",&NativeSettings::ocrJoin,{L"Off",L"On"},1},
};
NativeSettings ReadFile(const std::wstring& path, bool trayOnly=false) {
    auto result = DefaultSettings();
    if (GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return result;
    wchar_t text[32768]{};
    for (size_t i = 0; i < result.shortcuts.size(); ++i) {
        const auto key = L"Hotkey" + std::to_wstring(i);
        if (GetPrivateProfileStringW(L"Native",key.c_str(),L"",text,DWORD(std::size(text)),path.c_str()))
            if (const auto shortcut = ParseShortcut(text)) result.shortcuts[i] = *shortcut;
    }
    result.showIcon=GetPrivateProfileIntW(L"Native",L"ShowIcon",1,path.c_str())!=0;
    if (trayOnly) return result;
    GetPrivateProfileStringW(L"Native",L"Folder",L"",text,DWORD(std::size(text)),path.c_str());
    result.folder = text;
    GetPrivateProfileStringW(L"Native",L"Name",result.name.c_str(),text,DWORD(std::size(text)),path.c_str());
    result.name = text;
    const auto read = [&](PCWSTR key, unsigned fallback) {
        return GetPrivateProfileIntW(L"Native",key,int(fallback),path.c_str());
    };
    for (size_t i=0;i<std::size(BehaviorFlags);++i)
        result.*BehaviorFlags[i]=read(BehaviorKeys[i],result.*BehaviorFlags[i])!=0;
    result.shutterSound=std::min(read(L"ShutterSound",0),UINT(std::size(SoundNames)-1));
    for (size_t i=0;i<result.screenshot.size();++i) {
        result.screenshot[i]=read((L"Screenshot"+std::to_wstring(i)).c_str(),result.screenshot[i])!=0;
        if (i!=2) result.recording[i]=read((L"Recording"+std::to_wstring(i)).c_str(),result.recording[i])!=0;
    }
    for (const auto& option : Options) {
        const auto value=read(option.key,result.*option.value);
        if (value<option.labels.size()) result.*option.value=value;
    }
    GetPrivateProfileStringW(L"Native",L"OcrLanguage",L"",text,DWORD(std::size(text)),path.c_str());
    result.ocrLanguage=text;
    return result;
}
NativeSettings ReadSettings(bool trayOnly=false) {
    const auto folder = SettingsFolder();
    return folder.empty() ? DefaultSettings() : ReadFile(folder+L"\\Native.ini",trayOnly);
}
constexpr UINT RestoreDefaults=312, Browse=313;
constexpr float ContentTop=72, ContentBottom=625;
struct Tab { PCWSTR label; ui::Icon icon; float center, width; };
constexpr Tab Tabs[]{
    {L"General",ui::Icon::Gear,63,44}, {L"Shortcuts",ui::Icon::Keyboard,131,50},
    {L"Quick Access",ui::Icon::TaskView,209,68}, {L"Recording",ui::Icon::Video,289,62},
    {L"Screenshots",ui::Icon::Camera,367,70}, {L"Annotate",ui::Icon::Pen,443,57},
    {L"Advanced",ui::Icon::Sliders,513,58}, {L"About",ui::Icon::Info,582,44}};
constexpr PCWSTR Actions[]{L"Show the Quick Access card",L"Copy file to clipboard",
    L"Save to export location",L"Open the annotation editor"};
constexpr float BehaviorRows[]{146,172,198,260,378};
constexpr float MatrixRow(size_t i) { return 534+30*float(i); }
struct Dialog {
    NativeSettings values;
    std::array<HWND,std::size(Fields)> keys{};
    HWND folder{}, name{}, browse{}, language{};
    std::array<HWND,std::size(Options)> choices{};
    std::vector<std::wstring> languages;
    bool accept{};
    unsigned page{};
    int scroll{};
    Graphics graphics;
    ComPtr<ID3D11Device> device;
    Image surface;
};
void Checkbox(Graphics& g, float x, float y, bool checked) {
    const D2D1_RECT_F box{x,y-9,x+18,y+9};
    g.Round(box,5,checked ? ui::Accent : ui::Field);
    if (checked) ui::Glyph(g,ui::Icon::Check,box,15);
    else ui::Outline(g,box,5,D2D1::ColorF(0xFFFFFF,.05f));
}
Image SettingsPixels(Dialog& dialog, bool proof=false) {
    auto& g=dialog.graphics;
    g.draw->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    const auto label=ui::Format(g,12), heading=ui::Format(g,13,false,true), center=ui::Format(g,11,true);
    const auto caption=ui::Format(g,11);
    const auto body=D2D1::ColorF(0x242426), background=D2D1::ColorF(0x1B1B1D);
    const auto field=D2D1::ColorF(0x363638), border=D2D1::ColorF(0xFFFFFF,.78f);
    return RenderPixels(g,dialog.device.Get(),660,720,[&] {
        g.draw->Clear(D2D1::ColorF(0x131313));
        g.Fill({0,0,660,ContentTop},background);
        g.Fill({0,71,660,72},border);
        for (size_t i=0;i<std::size(Tabs);++i) {
            const auto& tab=Tabs[i];
            const auto left=tab.center-tab.width/2, right=tab.center+tab.width/2;
            if (dialog.page==i) g.Round({left,17,right,55},8,field);
            ui::Glyph(g,tab.icon,{left,17,right,36},14,ui::Muted);
            ui::Text(g,tab.label,{left,37,right,55},center.Get(),ui::Muted);
        }
        g.draw->PushAxisAlignedClip({0,ContentTop,660,ContentBottom},D2D1_ANTIALIAS_MODE_ALIASED);
        const auto offset=float(dialog.scroll);
        const auto at=[&](float l,float t,float r,float b) { return D2D1_RECT_F{l,t-offset,r,b-offset}; };
        const auto card=[&](float top,float bottom,PCWSTR title) {
            const auto box=at(20,top,626,bottom);
            g.Round(box,16,body);
            ui::Outline(g,box,16,border);
            ui::Text(g,title,at(35,top+21,610,top+47),heading.Get(),ui::Muted);
        };
        if (dialog.page==General) {
            card(83,402,L"App behavior");
            constexpr PCWSTR names[]{L"Startup",L"Updates",L"Sounds",L"System tray",L"Desktop icons"};
            constexpr PCWSTR captions[]{L"Start at login",L"Check for updates on startup",L"Play sounds",
                L"Show icon",L"Hide while capturing"};
            for (size_t i=0;i<std::size(BehaviorRows);++i) {
                const auto y=BehaviorRows[i];
                ui::Text(g,names[i],at(35,y-12,183,y+12),label.Get(),ui::Muted);
                Checkbox(g,197,y-offset,dialog.values.*BehaviorFlags[i]);
                ui::Text(g,captions[i],at(223,y-12,610,y+12),label.Get());
            }
            ui::Text(g,L"Shutter sound",at(35,215,183,243),label.Get(),ui::Muted);
            g.Round(at(197,215,611,243),10,field);
            ui::Text(g,SoundNames[dialog.values.shutterSound],at(207,215,580,243),label.Get());
            ui::Glyph(g,ui::Icon::ChevronDown,at(587,215,611,243),12,ui::Muted);
            ui::Text(g,L"With the icon hidden, your shortcuts still work and winshot://settings reopens this",
                at(197,271,610,291),caption.Get(),ui::Muted);
            ui::Text(g,L"window.",at(197,289,610,307),caption.Get(),ui::Muted);
            g.Fill(at(35,318,611,319),ui::Hairline);
            ui::Text(g,L"Export location",at(35,331,183,361),label.Get(),ui::Muted);
            g.Round(at(197,331,511,361),10,field);
            if (proof) {
                ui::Text(g,dialog.values.folder,at(216,331,508,361),label.Get());
                g.Round(at(523,331,607,361),10,ui::Raised);
                ui::Outline(g,at(523,331,607,361),10);
                ui::Text(g,L"Browse...",at(523,331,607,361),center.Get());
            }
            card(411,655,L"After capture");
            ui::Text(g,L"Every action you tick runs. Nothing is exclusive.",at(35,457,610,480),caption.Get(),ui::Muted);
        }
        if (dialog.page==General || dialog.page==RecordingPage || dialog.page==Screenshots || dialog.page==QuickAccessPage) {
            const auto matrixY=dialog.page==General ? 0.0f : -365.0f;
            if (dialog.page!=General) card(83,292,Tabs[dialog.page].label);
            const bool shots=dialog.page!=RecordingPage, videos=dialog.page!=Screenshots;
            g.Round(at(135,490+matrixY,511,642+matrixY),9,body);
            g.Round(at(135,490+matrixY,511,519+matrixY),9,ui::Raised);
            ui::Outline(g,at(135,490+matrixY,511,642+matrixY),9);
            if (shots) ui::Text(g,L"Screenshot",at(135,490+matrixY,219,519+matrixY),center.Get(),ui::Muted);
            if (videos) ui::Text(g,L"Recording",at(219,490+matrixY,299,519+matrixY),center.Get(),ui::Muted);
            ui::Text(g,L"Action",at(312,490+matrixY,511,519+matrixY),caption.Get(),ui::Muted);
            for (size_t i=0;i<std::size(Actions);++i) {
                const auto y=MatrixRow(i)+matrixY;
                if (shots) Checkbox(g,168,y-offset,dialog.values.screenshot[i]);
                if (videos && i!=2) Checkbox(g,250,y-offset,dialog.values.recording[i]);
                if (videos && i==2) ui::Text(g,L"\u2014",at(247,y-12,271,y+12),center.Get(),ui::Muted);
                ui::Text(g,Actions[i],at(312,y-12,505,y+12),label.Get());
            }
        } else if (dialog.page==Shortcuts) {
            card(83,569,L"Global shortcuts");
            for (size_t i=0;i<dialog.keys.size();++i) {
                const float y=143+42*float(i);
                ui::Text(g,Fields[i],at(35,y,193,y+28),label.Get(),ui::Muted);
                g.Round(at(197,y,377,y+28),9,field);
                if (proof) ui::Text(g,ShortcutText(dialog.values.shortcuts[i]),at(216,y,370,y+28),label.Get());
            }
        } else if (dialog.page==Advanced) {
            card(83,224,L"Export settings");
            ui::Text(g,L"Filename template",at(35,143,193,173),label.Get(),ui::Muted);
            g.Round(at(197,143,611,173),9,field);
            ui::Text(g,L"{kind}   {date}   {time}",at(197,179,610,205),label.Get(),ui::Muted);
        } else if (dialog.page==Annotate || dialog.page==About) {
            card(83,181,dialog.page==About ? L"WinShot X" : L"Annotation editor");
            ui::Text(g,dialog.page==About ? L"Native Windows edition" : L"Open the editor and press Ctrl+/ for shortcuts.",
                at(35,137,611,157),label.Get(),ui::Muted);
        }
        for (const auto& option : Options) if (dialog.page==option.page) {
            const float y=324.0f+38.0f*option.row;
            ui::Text(g,option.label,at(35,y,310,y+28),label.Get(),ui::Muted);
        }
        if (dialog.page==Advanced)
            ui::Text(g,L"OCR language",at(35,324,310,352),label.Get(),ui::Muted);
        if (dialog.page==General)
            g.Round({633,85+offset,638,540+offset},3,border);
        g.draw->PopAxisAlignedClip();
        g.Fill({20,629,626,631},border);
        if (proof) {
            const auto button=[&](PCWSTR text,D2D1_RECT_F box,bool primary) {
                g.Round(box,7,primary ? ui::Primary : ui::Raised);
                if (!primary) ui::Outline(g,box,7,border);
                const auto format=ui::Format(g,12,true);
                ui::Text(g,text,box,format.Get());
            };
            button(L"Restore defaults",{24,640,149,670},false);
            button(L"Close",{486,640,550,670},false);
            button(L"Done",{560,642,620,668},true);
        }
    });
}
void Layout(HWND window, Dialog& dialog, unsigned page) {
    if (dialog.page!=page) dialog.scroll=0;
    dialog.page=page;
    for (auto key : dialog.keys) ShowWindow(key,page==Shortcuts ? SW_SHOWNA : SW_HIDE);
    const auto general=page==General;
    MoveWindow(dialog.folder,216,337-dialog.scroll,279,19,TRUE);
    MoveWindow(dialog.browse,523,331-dialog.scroll,84,30,TRUE);
    ShowWindow(dialog.folder,general ? SW_SHOWNA : SW_HIDE);
    ShowWindow(dialog.browse,general ? SW_SHOWNA : SW_HIDE);
    ShowWindow(dialog.name,page==Advanced ? SW_SHOWNA : SW_HIDE);
    for (size_t i=0;i<std::size(Options);++i)
        ShowWindow(dialog.choices[i],page==Options[i].page ? SW_SHOWNA : SW_HIDE);
    ShowWindow(dialog.language,page==Advanced ? SW_SHOWNA : SW_HIDE);
    dialog.surface=SettingsPixels(dialog);
    InvalidateRect(window,nullptr,FALSE);
}
std::wstring ControlText(HWND hwnd) {
    std::wstring text(size_t(GetWindowTextLengthW(hwnd))+1,L'\0');
    text.resize(GetWindowTextW(hwnd,text.data(),int(text.size())));
    return text;
}
LRESULT CALLBACK SettingsProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    const auto dialog = reinterpret_cast<Dialog*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    if (!dialog) return DefWindowProcW(window,message,wp,lp);
    if (message==WM_KEYDOWN && dialog->page==General && (wp==VK_NEXT || wp==VK_PRIOR)) {
        dialog->scroll=wp==VK_NEXT ? 48 : 0;
        Layout(window,*dialog,General);
        return 0;
    }
    if (message==WM_KEYDOWN && wp==VK_ESCAPE) { DestroyWindow(window); return 0; }
    if (message==WM_CTLCOLOREDIT) return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp),true));
    if (message==WM_DRAWITEM) {
        const auto& item=*reinterpret_cast<const DRAWITEMSTRUCT*>(lp);
        ui::DarkButton(item,item.CtlID==IDOK);
        return TRUE;
    }
    if (message==WM_PAINT) {
        PAINTSTRUCT paint{};
        const auto dc=BeginPaint(window,&paint);
        ui::Blit(dc,dialog->surface,{0,0,660,720});
        EndPaint(window,&paint);
        return 0;
    }
    if (message==WM_MOUSEWHEEL && dialog->page==General) {
        dialog->scroll=std::clamp(dialog->scroll-GET_WHEEL_DELTA_WPARAM(wp)/3,0,48);
        Layout(window,*dialog,General);
        return 0;
    }
    if (message==WM_LBUTTONUP) {
        const float x=float(GET_X_LPARAM(lp)), y=float(GET_Y_LPARAM(lp));
        if (y<ContentTop) {
            for (unsigned i=0;i<std::size(Tabs);++i)
                if (std::abs(x-Tabs[i].center)<=Tabs[i].width/2) { Layout(window,*dialog,i); break; }
        } else if (dialog->page==General && x>=630 && y<ContentBottom) {
            dialog->scroll=y>312 ? 48 : 0;
            Layout(window,*dialog,General);
        } else if (y<ContentBottom) {
            const auto row=y+float(dialog->scroll);
            if (dialog->page==General) {
                for (size_t i=0;i<std::size(BehaviorRows);++i)
                    if (x>=197 && x<495 && std::abs(row-BehaviorRows[i])<=10)
                        dialog->values.*BehaviorFlags[i]=!(dialog->values.*BehaviorFlags[i]);
                if (x>=197 && x<611 && row>=215 && row<243) {
                    if (auto menu=CreatePopupMenu()) {
                        for (UINT i=0;i<std::size(SoundNames);++i)
                            AppendMenuW(menu,MF_STRING|(i==dialog->values.shutterSound ? MF_CHECKED : 0),i+1,SoundNames[i]);
                        POINT point{197,243-dialog->scroll};
                        ClientToScreen(window,&point);
                        const auto choice=TrackPopupMenu(menu,TPM_RETURNCMD,point.x,point.y,0,window,nullptr);
                        DestroyMenu(menu);
                        if (choice) dialog->values.shutterSound=choice-1;
                    }
                }
            }
            if (dialog->page==General || dialog->page==RecordingPage ||
                dialog->page==Screenshots || dialog->page==QuickAccessPage) {
                const auto matrixY=dialog->page==General ? 0.0f : -365.0f;
                for (size_t i=0;i<std::size(Actions);++i) if (std::abs(row-MatrixRow(i)-matrixY)<=11) {
                    if (x>=159 && x<195 && dialog->page!=RecordingPage)
                        dialog->values.screenshot[i]=!dialog->values.screenshot[i];
                    if (x>=241 && x<277 && i!=2 && dialog->page!=Screenshots)
                        dialog->values.recording[i]=!dialog->values.recording[i];
                }
            }
            Layout(window,*dialog,dialog->page);
        }
        return 0;
    }
    if (message == WM_COMMAND) {
        switch (LOWORD(wp)) {
        case Browse: {
            const auto folder=PickFolder(window,L"Choose an export folder");
            if (!folder.empty()) SetWindowTextW(dialog->folder,folder.c_str());
            return 0;
        }
        case RestoreDefaults: {
            const auto defaults=DefaultSettings();
            if (dialog->page==Shortcuts) {
                for (size_t i=0; i<dialog->keys.size(); ++i)
                    SetWindowTextW(dialog->keys[i],ShortcutText(defaults.shortcuts[i]).c_str());
            } else if (dialog->page==General) {
                for (const auto flag : BehaviorFlags) dialog->values.*flag=defaults.*flag;
                dialog->values.shutterSound=defaults.shutterSound;
                dialog->values.screenshot=defaults.screenshot;
                dialog->values.recording=defaults.recording;
                SetWindowTextW(dialog->folder,defaults.folder.c_str());
            } else if (dialog->page==Advanced) SetWindowTextW(dialog->name,defaults.name.c_str());
            else if (dialog->page!=About && dialog->page!=Annotate) {
                if (dialog->page!=RecordingPage) dialog->values.screenshot=defaults.screenshot;
                if (dialog->page!=Screenshots) dialog->values.recording=defaults.recording;
            }
            for (size_t i=0;i<std::size(Options);++i) if (dialog->page==Options[i].page)
                SendMessageW(dialog->choices[i],CB_SETCURSEL,defaults.*Options[i].value,0);
            if (dialog->page==Advanced) SendMessageW(dialog->language,CB_SETCURSEL,0,0);
            Layout(window,*dialog,dialog->page);
            return 0;
        }
        case IDCANCEL: DestroyWindow(window); return 0;
        case IDOK: {
            auto& values = dialog->values;
            for (size_t i = 0; i < values.shortcuts.size(); ++i) {
                const auto shortcut = ParseShortcut(ControlText(dialog->keys[i]));
                if (!shortcut || (shortcut->key && std::find(values.shortcuts.begin(),values.shortcuts.begin()+i,*shortcut) !=
                    values.shortcuts.begin()+i)) {
                    MessageBoxW(window,L"Enter a unique shortcut such as Ctrl+F8, or clear the field to unbind it.",
                        Fields[i],MB_ICONWARNING);
                    Layout(window,*dialog,Shortcuts);
                    SetFocus(dialog->keys[i]);
                    return 0;
                }
                values.shortcuts[i] = *shortcut;
            }
            values.folder = ControlText(dialog->folder);
            values.name = ControlText(dialog->name);
            if (values.folder.find_first_of(L"\r\n")!=std::wstring::npos) {
                Layout(window,*dialog,General);
                SetFocus(dialog->folder);
                return 0;
            }
            if (!values.folder.empty()) {
                const auto attributes = GetFileAttributesW(values.folder.c_str());
                if (attributes == INVALID_FILE_ATTRIBUTES || !(attributes & FILE_ATTRIBUTE_DIRECTORY)) {
                    MessageBoxW(window,L"Enter an existing save folder or leave the field empty.",L"Save folder",MB_ICONWARNING);
                    Layout(window,*dialog,General);
                    SetFocus(dialog->folder);
                    return 0;
                }
            }
            if (values.name.empty() || values.name.size() > 180 ||
                values.name.find_first_of(L"<>:\"/\\|?*\r\n") != std::wstring::npos) {
                MessageBoxW(window,L"Enter a filename template with up to 180 characters.",
                    L"Filename template",MB_ICONWARNING);
                Layout(window,*dialog,Advanced);
                SetFocus(dialog->name);
                return 0;
            }
            for (size_t i=0;i<std::size(Options);++i) {
                const auto index=SendMessageW(dialog->choices[i],CB_GETCURSEL,0,0);
                if (index!=CB_ERR) values.*Options[i].value=unsigned(index);
            }
            const auto language=SendMessageW(dialog->language,CB_GETCURSEL,0,0);
            if (language!=CB_ERR) values.ocrLanguage=dialog->languages[size_t(language)];
            dialog->accept = true;
            DestroyWindow(window);
            return 0;
        }
        }
    }
    return DefWindowProcW(window,message,wp,lp);
}
}
NativeSettings DefaultSettings() {
    NativeSettings out;
    for (size_t i = 0; i<8; ++i)
        out.shortcuts[i] = {MOD_CONTROL|MOD_ALT|MOD_SHIFT,UINT('1'+i)};
    return out;
}
NativeSettings ReadSettingsFile(const std::wstring& path) { return ReadFile(path); }
unsigned RecordingFps(const NativeSettings& settings, bool gif) {
    constexpr unsigned videoRates[]{60,30,24}, gifRates[]{12,6,24};
    return gif ? gifRates[settings.gifRate] : videoRates[settings.recordingRate];
}
NativeSettings TraySettings() { return ReadSettings(true); }
NativeSettings& Settings() {
    static auto settings = ReadSettings();
    return settings;
}
std::wstring SettingsFolder() {
    wchar_t folder[32768]{};
    const auto size = GetEnvironmentVariableW(L"APPDATA",folder,DWORD(std::size(folder)));
    return size && size < std::size(folder) ? std::wstring(folder) + L"\\WinShot" : std::wstring{};
}
std::wstring ShortcutText(Shortcut shortcut) {
    if (!shortcut.key) return L"Unassigned";
    std::wstring text;
    if (shortcut.modifiers & MOD_CONTROL) text += L"Ctrl+";
    if (shortcut.modifiers & MOD_ALT) text += L"Alt+";
    if (shortcut.modifiers & MOD_SHIFT) text += L"Shift+";
    if (shortcut.modifiers & MOD_WIN) text += L"Win+";
    if (shortcut.key >= VK_F1 && shortcut.key <= VK_F24) text += L"F" + std::to_wstring(shortcut.key - VK_F1 + 1);
    else text += wchar_t(shortcut.key);
    return text;
}
std::wstring CaptureFilename(std::wstring_view pattern, std::wstring_view kind, std::wstring_view extension,
    SYSTEMTIME time) {
    wchar_t date[16]{}, clock[16]{};
    swprintf_s(date,L"%04u-%02u-%02u",unsigned(time.wYear),unsigned(time.wMonth),unsigned(time.wDay));
    swprintf_s(clock,L"%02u.%02u.%02u",unsigned(time.wHour),unsigned(time.wMinute),unsigned(time.wSecond));
    std::wstring result(pattern);
    for (const auto& [token,value] : std::array<std::pair<std::wstring_view,std::wstring_view>,3>{
        {{L"{kind}",kind},{L"{date}",date},{L"{time}",clock}}}) {
        size_t offset{};
        while (offset+token.size()<=result.size()) {
            if (_wcsnicmp(result.c_str()+offset,token.data(),token.size())) { ++offset; continue; }
            result.replace(offset,token.size(),value);
            offset += value.size();
        }
    }
    if (result.empty() || result.size() > 220 || result.find_first_of(L"<>:\"/\\|?*\r\n") != std::wstring::npos)
        result = L"WinShot X";
    result.append(extension);
    return result;
}
void WriteSettingsFile(const std::wstring& path, const NativeSettings& settings) {
    auto text = std::wstring(L"\uFEFF[Native]\r\nFolder=")+settings.folder+L"\r\nName="+settings.name+L"\r\n";
    for (size_t i = 0; i < settings.shortcuts.size(); ++i)
        text += L"Hotkey"+std::to_wstring(i)+L"="+ShortcutText(settings.shortcuts[i])+L"\r\n";
    const auto append=[&](std::wstring key, unsigned value) {
        text+=key+L"="+std::to_wstring(value)+L"\r\n";
    };
    for (size_t i=0;i<std::size(BehaviorFlags);++i) append(BehaviorKeys[i],settings.*BehaviorFlags[i]);
    append(L"ShutterSound",settings.shutterSound);
    for (const auto& option : Options) append(option.key,settings.*option.value);
    text+=L"OcrLanguage="+settings.ocrLanguage+L"\r\n";
    for (size_t i=0;i<settings.screenshot.size();++i) {
        append(L"Screenshot"+std::to_wstring(i),settings.screenshot[i]);
        if (i!=2) append(L"Recording"+std::to_wstring(i),settings.recording[i]);
    }
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(text.data()),text.size()*sizeof(wchar_t));
}
void StoreSettings(const NativeSettings& settings) {
    const auto folder = SettingsFolder();
    if (folder.empty()) Check(E_FAIL);
    if (!CreateDirectoryW(folder.c_str(),nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    WriteSettingsFile(folder+L"\\Native.ini",settings);
}
std::wstring PickFolder(HWND owner, PCWSTR title) {
    wchar_t name[MAX_PATH]{};
    BROWSEINFOW browse{owner,nullptr,name,title,BIF_RETURNONLYFSDIRS,nullptr,0,0};
    const auto item=SHBrowseForFolderW(&browse);
    if (!item) return {};
    const auto found=SHGetPathFromIDListW(item,name);
    CoTaskMemFree(item);
    return found ? std::wstring(name) : std::wstring{};
}
bool EditSettings(HWND owner, NativeSettings& candidate) {
    Dialog dialog{};
    dialog.values=candidate;
    dialog.device=ui::SurfaceDevice(dialog.graphics);
    const auto instance = GetModuleHandleW(nullptr);
    const auto clsName = L"WinShotX.Native.Settings";
    const WNDCLASSW cls{0,SettingsProc,0,0,instance,nullptr,LoadCursorW(nullptr,IDC_ARROW),
        nullptr,nullptr,clsName};
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    RECT size{0,0,660,720};
    AdjustWindowRectEx(&size,WS_CAPTION|WS_SYSMENU,FALSE,WS_EX_CONTROLPARENT);
    const auto window = CreateWindowExW(WS_EX_CONTROLPARENT,clsName,L"WinShot X Settings",
        WS_CAPTION|WS_SYSMENU,CW_USEDEFAULT,CW_USEDEFAULT,Width(size),Height(size),owner,nullptr,instance,nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    const BOOL dark = TRUE;
    DwmSetWindowAttribute(window,DWMWA_USE_IMMERSIVE_DARK_MODE,&dark,sizeof(dark));
    struct Scope {
        HWND hwnd, owner;
        ~Scope() { if (IsWindow(hwnd)) DestroyWindow(hwnd); EnableWindow(owner,TRUE); }
    } scope{window,owner};
    const auto child = [&](PCWSTR kind, PCWSTR text, DWORD flags, int x, int y, int w, int h, UINT id = 0) {
        const auto control = CreateWindowExW(0,kind,text,WS_CHILD|WS_VISIBLE|flags,x,y,w,h,window,
            reinterpret_cast<HMENU>(UINT_PTR(id)),instance,nullptr);
        if (!control) Check(HRESULT_FROM_WIN32(GetLastError()));
        SendMessageW(control,WM_SETFONT,reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)),TRUE);
        return control;
    };
    for (size_t i=0; i<dialog.keys.size(); ++i) {
        const int y=143+42*int(i);
        const auto value=ShortcutText(candidate.shortcuts[i]);
        dialog.keys[i]=child(L"EDIT",value.c_str(),WS_TABSTOP|ES_AUTOHSCROLL,216,y+5,151,19);
    }
    dialog.folder=child(L"EDIT",candidate.folder.c_str(),WS_TABSTOP|ES_AUTOHSCROLL,216,337,279,19);
    dialog.name=child(L"EDIT",candidate.name.c_str(),WS_TABSTOP|ES_AUTOHSCROLL,216,149,380,19);
    constexpr DWORD combo=WS_TABSTOP|WS_VSCROLL|CBS_DROPDOWNLIST;
    for (size_t i=0;i<std::size(Options);++i) {
        const auto& option=Options[i];
        const auto list=dialog.choices[i]=child(L"COMBOBOX",L"",combo,314,324+38*int(option.row),294,170);
        for (const auto label : option.labels)
            SendMessageW(list,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(label));
        SendMessageW(list,CB_SETCURSEL,candidate.*option.value,0);
    }
    dialog.language=child(L"COMBOBOX",L"",combo,314,324,294,170);
    dialog.languages=OcrLanguages();
    dialog.languages.insert(dialog.languages.begin(),std::wstring{});
    if (std::find(dialog.languages.begin(),dialog.languages.end(),candidate.ocrLanguage)==dialog.languages.end())
        dialog.languages.push_back(candidate.ocrLanguage);
    size_t languageIndex{};
    for (size_t i=0;i<dialog.languages.size();++i) {
        const auto& tag=dialog.languages[i];
        SendMessageW(dialog.language,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(tag.empty() ? L"Auto" : tag.c_str()));
        if (tag==candidate.ocrLanguage) languageIndex=i;
    }
    SendMessageW(dialog.language,CB_SETCURSEL,languageIndex,0);
    dialog.browse=child(L"BUTTON",L"Browse...",WS_TABSTOP|BS_OWNERDRAW,523,331,84,30,Browse);
    child(L"BUTTON",L"Restore defaults",WS_TABSTOP|BS_OWNERDRAW,24,640,125,30,RestoreDefaults);
    child(L"BUTTON",L"Close",WS_TABSTOP|BS_OWNERDRAW,486,640,64,30,IDCANCEL);
    child(L"BUTTON",L"Done",WS_TABSTOP|BS_OWNERDRAW,560,642,60,26,IDOK);
    SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(&dialog));
    Layout(window,dialog,General);
    EnableWindow(owner,FALSE);
    ShowWindow(window,SW_SHOW);
    SetFocus(dialog.folder);
    MSG msg{};
    while (IsWindow(window)) {
        const auto status = GetMessageW(&msg,nullptr,0,0);
        if (status <= 0) { if (!status) PostQuitMessage(int(msg.wParam)); break; }
        if (!IsDialogMessageW(window,&msg)) { TranslateMessage(&msg); DispatchMessageW(&msg); }
    }
    if (dialog.accept) candidate = std::move(dialog.values);
    return dialog.accept;
}
Image SettingsVisual(ID3D11Device* device) {
    Dialog dialog{};
    dialog.values=DefaultSettings();
    dialog.values.folder=L"C:\\Pictures\\WinShot";
    dialog.device=device;
    dialog.graphics.Open(device);
    dialog.graphics.Text();
    return SettingsPixels(dialog,true);
}
void TestSettingsPersistence(PCWSTR base) {
    const auto path=std::wstring(base)+L".settings.ini";
    struct Cleanup { PCWSTR path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    constexpr wchar_t seed[]=L"\uFEFF[Native]\r\nHotkey0=Ctrl+Alt+F8\r\nHotkey1=invalid\r\n"
        L"Name={kind} prior\r\nFolder=C:\\Fixture\r\nShowIcon=0\r\nRecording2=0\r\n";
    WriteLocalFile(path.c_str(),reinterpret_cast<const BYTE*>(seed),sizeof(seed)-sizeof(wchar_t));
    const auto defaults=DefaultSettings();
    auto legacy=ReadSettingsFile(path);
    if (legacy.shortcuts[0]!=Shortcut{MOD_CONTROL|MOD_ALT,VK_F8} ||
        legacy.shortcuts[1]!=defaults.shortcuts[1] || legacy.name!=L"{kind} prior" ||
        legacy.folder!=L"C:\\Fixture" || legacy.showIcon || legacy.screenshot!=defaults.screenshot ||
        legacy.recording!=defaults.recording || legacy.checkUpdates!=defaults.checkUpdates) Check(E_FAIL);
    legacy.screenshot={false,false,true,true};
    legacy.recording={false,true,true,true};
    legacy.shutterSound=2;
    legacy.playSounds=true;
    WriteSettingsFile(path,legacy);
    const auto reopened=ReadSettingsFile(path);
    const auto tray=ReadFile(path,true);
    if (reopened.shortcuts!=legacy.shortcuts || reopened.folder!=legacy.folder || reopened.name!=legacy.name ||
        reopened.showIcon!=legacy.showIcon || reopened.screenshot!=legacy.screenshot ||
        reopened.recording!=legacy.recording || reopened.shutterSound!=2 || !reopened.playSounds ||
        tray.shortcuts!=legacy.shortcuts || tray.showIcon!=legacy.showIcon) Check(E_FAIL);
}
void TestSettings() {
    if (ParseShortcut(L"ctrl+alt+F8") != Shortcut{MOD_CONTROL|MOD_ALT,VK_F8} ||
        ParseShortcut(L"Ctrl+Ctrl+A") || ParseShortcut(L"Q") ||
        CaptureFilename(L"{kind} {date} {time}",L"capture",L".png",{2026,12,0,19,23,1,2,0}) !=
            L"capture 2026-12-19 23.01.02.png") Check(E_FAIL);
}
}
