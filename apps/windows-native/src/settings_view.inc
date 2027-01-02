INT_PTR CALLBACK NoticesProc(HWND window,UINT message,WPARAM wp,LPARAM) {
    if (message==WM_INITDIALOG) {
        const auto module=GetModuleHandleW(nullptr);
        const auto resource=FindResourceW(module,MAKEINTRESOURCEW(IDR_NOTICES),RT_RCDATA);
        const auto bytes=static_cast<const char*>(LockResource(LoadResource(module,resource)));
        const auto count=int(SizeofResource(module,resource));
        if (bytes && count) {
            std::wstring value(count,L'\0');
            value.resize(MultiByteToWideChar(CP_UTF8,0,bytes,count,value.data(),count));
            std::wstring lines;
            for (auto c : value) {
                if (c==L'\r') continue;
                if (c==L'\n') lines+=L'\r';
                lines+=c;
            }
            SetDlgItemTextW(window,IDC_NOTICES,lines.c_str());
        }
        return TRUE;
    }
    if (message==WM_COMMAND && (LOWORD(wp)==IDOK || LOWORD(wp)==IDCANCEL)) {
        EndDialog(window,LOWORD(wp));
        return TRUE;
    }
    return FALSE;
}

constexpr int SettingsWidth=760, SettingsHeight=740;
constexpr float SettingsPageScale=712.f/672.f;
constexpr float TabWidth=(712.f-21.f)/8.f;
constexpr float PageX(float x) { return 24+(x-232)*SettingsPageScale; }
constexpr D2D1_RECT_F TabBox(unsigned index) {
    const float left=24+index*(TabWidth+3);
    return {left,10,left+TabWidth,59};
}
constexpr D2D1_RECT_F SliderBox{558,385,842,418};
constexpr PCWSTR Corners[]{L"Top left",L"Top right",L"Bottom left",L"Bottom right"};
constexpr PCWSTR Tokens[]{L"{kind}",L"{date}",L"{time}",L"{n}",L"{app}",L"{title}"};
struct Tab { PCWSTR name, subtitle, file; ui::Icon icon; };
constexpr Tab Tabs[]{
    {L"General",L"Startup, sounds, and what happens after a capture",L"general",ui::Icon::Gear},
    {L"Shortcuts",L"Click a shortcut to edit it. Clear the field to unbind it.",L"shortcuts",ui::Icon::Keyboard},
    {L"Quick Access",L"Choose where the preview card appears on your screen.",L"quickaccess",ui::Icon::TaskView},
    {L"Recording",L"Set the starting options for your next recording.",L"recording",ui::Icon::Video},
    {L"Screenshots",L"Choose a file format and how WinShot names your captures.",L"screenshots",ui::Icon::Camera},
    {L"Annotate",L"Set the tools and safety defaults for new edits.",L"annotate",ui::Icon::Pen},
    {L"Advanced",L"Fine-tune region selection and text recognition.",L"advanced",ui::Icon::Sliders},
    {L"About",L"",L"about",ui::Icon::Info},
};
struct Hit {
    D2D1_RECT_F box;
    std::function<void()> act;
};
constexpr int NoEdit=-1, EditName=20, EditFolder=21;
struct Dialog {
    NativeSettings values;
    std::array<std::wstring,std::tuple_size_v<decltype(NativeSettings::shortcuts)>> keys;
    std::vector<std::wstring> languages;
    std::vector<Hit> hits;
    unsigned page{};
    struct ToggleMotion { unsigned page; float x,y; motion::Tween amount; };
    std::vector<ToggleMotion> toggles;
    motion::Tween tab;
    motion::FrameTimer timer;

    double ToggleAmount(float x,float y,bool on) {
        if (!window) return on;
        auto found=std::find_if(toggles.begin(),toggles.end(),[&](const ToggleMotion& entry) {
            return entry.page==page && entry.x==x && entry.y==y;
        });
        if (found==toggles.end()) {
            toggles.push_back({page,x,y,motion::Tween(double(on))});
            return on;
        }
        found->amount.Start(double(on),motion::Quick,motion::EaseOutCubic,motion::Time(),motion::Enabled());
        return found->amount.value;
    }
    int focus{-1}, editing{NoEdit};
    bool captureOptions{}, recordingOptions{}, accept{}, dragging{}, hardware{};
    HWND window{}, field{};
    HFONT editFont{};
    Graphics graphics;
    ComPtr<ID3D11Device> device;
    ComPtr<ID2D1Bitmap1> icon;
    Image surface;

    void SetValues(const NativeSettings& settings) {
        values=settings;
        for (size_t i=0;i<keys.size();++i) keys[i]=ShortcutText(values.shortcuts[i]);
    }
    bool Conflict(size_t index) const {
        const auto value=ParseShortcut(keys[index]);
        if (!value) return true;
        if (!value->key) return false;
        for (size_t i=0;i<keys.size();++i)
            if (i!=index && ParseShortcut(keys[i])==value) return true;
        return false;
    }
};

void Refresh(Dialog& d);
void EndEdit(Dialog& d) {
    d.editing=NoEdit;
    if (d.field) ShowWindow(d.field,SW_HIDE);
}
void EditField(Dialog& d, int id, D2D1_RECT_F box, bool selectAll=true) {
    if (!d.field) return;
    const auto value=id==EditName ? d.values.name : id==EditFolder ? d.values.folder : d.keys[id];
    EndEdit(d);
    RECT r{};
    GetClientRect(d.window,&r);
    const auto x=[&](float v){return LONG(PageX(v)*Width(r)/SettingsWidth);};
    const auto y=[&](float v){return LONG(v*Height(r)/SettingsHeight);};
    MoveWindow(d.field,x(box.left+8),y(box.top+6),x(box.right-8)-x(box.left+8),y(box.bottom-4)-y(box.top+6),TRUE);
    SendMessageW(d.field,EM_SETLIMITTEXT,id==EditName ? 180 : id==EditFolder ? 32767 : 48,0);
    SetWindowTextW(d.field,value.c_str());
    d.editing=id;
    ShowWindow(d.field,SW_SHOW);
    SetFocus(d.field);
    SendMessageW(d.field,EM_SETSEL,selectAll ? 0 : value.size(),-1);
}
void Navigate(Dialog& d, unsigned page) {
    if (d.page!=page)
        d.tab.Start(double(page),motion::Quick,motion::EaseOutCubic,motion::Time(),d.window && motion::Enabled());
    EndEdit(d);
    d.page=page;
    d.focus=int(page);
}
void SetScale(Dialog& d,float x) {
    const auto ratio=std::clamp((x-SliderBox.left)/(SliderBox.right-SliderBox.left),0.0f,1.0f);
    d.values.quickScale=75+unsigned(ratio*75+0.5f);
}
Image SettingsPixels(Dialog& d) {
    auto& g=d.graphics;
    auto& v=d.values;
    d.hits.clear();
    g.draw->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    const auto headline=ui::Format(g,25,false,true);
    const auto heading=ui::Format(g,16,false,true), label=ui::Format(g,14);
    const auto caption=ui::Format(g,12), middle=ui::Format(g,13,true,true);
    const auto bigCenter=ui::Format(g,31,true,true), center=ui::Format(g,14,true);
    const auto mono=ui::Format(g,13,false,false,L"Consolas");
    const auto tabLabel=ui::Format(g,11,true,true);
    return RenderPixels(g,d.device.Get(),SettingsWidth,SettingsHeight,[&] {
        auto text=[&](std::wstring_view value,D2D1_RECT_F box,IDWriteTextFormat* f=nullptr,D2D1_COLOR_F color=ui::Ink) {
            ui::Text(g,value,box,f ? f : label.Get(),color);
        };
        bool inPage{};
        auto click=[&](D2D1_RECT_F box,std::function<void()> action) {
            if (d.focus==int(d.hits.size())) ui::Outline(g,box,7,ui::Ink);
            if (inPage) { box.left=PageX(box.left); box.right=PageX(box.right); }
            d.hits.push_back({box,std::move(action)});
        };
        auto pill=[&](std::wstring_view title,D2D1_RECT_F box,std::function<void()> action,
            bool active=false,bool enabled=true,D2D1_COLOR_F activeColor=ui::Primary) {
            g.Round(box,7,active ? activeColor : ui::Raised);
            if (!active) ui::Outline(g,box,7);
            text(title,box,middle.Get(),enabled ? ui::Ink : ui::Disabled);
            if (enabled) click(box,std::move(action));
        };
        auto rect=[](float x,float y,float w,float h){return D2D1_RECT_F{x,y,x+w,y+h};};
        auto card=[&](float top,float bottom,PCWSTR title,PCWSTR subtitle=L"") {
            const auto box=rect(232,top,672,bottom-top);
            g.Round(box,13,ui::Chrome);
            ui::Outline(g,box,13);
            const std::wstring_view name=title;
            const auto symbol=name==L"After Text Capture (OCR)" ? ui::Icon::ExtractText :
                name==L"Region selection" ? ui::Icon::SelectBox :
                name==L"Window captures" ? ui::Icon::TaskView :
                name==L"Image files" ? ui::Icon::Photo :
                name==L"Notifications" ? ui::Icon::Info :
                name==L"Screenshot background" ? ui::Icon::Background : Tabs[d.page].icon;
            ui::Glyph(g,symbol,rect(250,top+10,20,31),17);
            text(title,rect(278,top+10,584,31),heading.Get());
            if (*subtitle) text(subtitle,rect(252,top+37,630,19),caption.Get(),ui::Muted);
        };
        auto line=[&](float y){g.Fill({252,y,884,y+1},ui::Hairline);};
        auto toggle=[&](float x,float y,bool on,std::function<void()> action,D2D1_RECT_F hit={}) {
            const auto box=rect(x,y-11,40,22);
            const auto amount=d.ToggleAmount(x,y,on);
            g.Round(box,11,motion::MixColor(ui::Field,ui::Accent,amount));
            ui::Outline(g,box,11);
            g.Round(rect(x+3+float(amount)*18,y-8,16,16),8,ui::Ink);
            click(hit.right ? hit : box,std::move(action));
        };
        auto row=[&](PCWSTR title,float y,bool on,std::function<void()> action,PCWSTR hint=L"") {
            text(title,rect(252,y-14,470,28));
            if (*hint) text(hint,rect(565,y-14,263,28),caption.Get(),ui::Muted);
            toggle(844,y,on,std::move(action),rect(248,y-15,641,30));
        };
        auto choices=[&](PCWSTR title,float y,float left,float size,unsigned& selected,
            std::initializer_list<PCWSTR> labels,std::initializer_list<unsigned> values={},int disabled=-1) {
            text(title,rect(252,y-14,left-264,28));
            unsigned i{};
            for (const auto name:labels) {
                const auto value=values.size() ? *(values.begin()+i) : i;
                pill(name,rect(left,y-14,size,28),[&selected,value]{selected=value;},selected==value,int(value)!=disabled);
                left+=size+6;
                ++i;
            }
        };
        auto icon=[&](D2D1_RECT_F box) {g.draw->DrawBitmap(d.icon.Get(),box,1,D2D1_INTERPOLATION_MODE_HIGH_QUALITY_CUBIC);};

        g.draw->Clear(ui::Canvas);
        g.Fill({0,67,SettingsWidth,68},ui::Hairline);
        const auto tabPosition=d.window ? d.tab.value : double(d.page);
        const float tabLeft=24+float(tabPosition)*(TabWidth+3);
        g.Round({tabLeft,10,tabLeft+TabWidth,59},9,ui::Color(0x25384F));
        for (unsigned i=0;i<std::size(Tabs);++i) {
            const auto item=TabBox(i);
            const double active=1-std::min(1.,std::abs(tabPosition-i));
            ui::Glyph(g,Tabs[i].icon,{item.left,15,item.right,39},17,motion::MixColor(ui::Muted,ui::Ink,active));
            text(Tabs[i].name,{item.left,36,item.right,55},tabLabel.Get(),motion::MixColor(ui::Muted,ui::Ink,active));
            click(item,[&d,i]{Navigate(d,i);});
        }
        inPage=true;
        g.draw->SetTransform(D2D1::Matrix3x2F(SettingsPageScale,0,0,1,PageX(0),0));
        text(Tabs[d.page].name,{232,75,904,109},headline.Get());
        if (d.page==General) {
            card(116,421,L"App behavior");
            constexpr PCWSTR names[]{L"Start WinShot at login",L"Check for updates on startup",L"Play a capture sound",
                L"Show the system tray icon",L"Hide desktop icons while capturing"};
            for (unsigned i=0;i<std::size(BehaviorFlags);++i) {
                const float y=176+38.f*i+(i>=3 ? 38.f : 0.f);
                const auto member=BehaviorFlags[i];
                row(names[i],y,v.*member,[&v,member]{v.*member=!(v.*member);});
                if (i!=4) line(y+19);
            }
            choices(L"Shutter sound",290,510,89,v.shutterSound,{L"Default",L"Classic",L"Subtle",L"Silent"});
            line(309);
            line(388);
            text(L"Export location",rect(252,388,140,30));
            const auto folderBox=rect(390,391,402,26);
            pill(v.folder.empty()? L"Default capture folder" : v.folder,folderBox,
                [&d,folderBox]{EditField(d,EditFolder,folderBox);});
            pill(L"Browse…",rect(799,391,85,26),[&d,&v] {
                if (!d.window) return;
                const auto folder=PickFolder(d.window,L"Choose an export folder",v.folder.c_str());
                if (!folder.empty()) v.folder=folder;
            });
            const auto group=[&](float x,float top,float width,float height,PCWSTR title) {
                const auto box=rect(x,top,width,height);
                g.Round(box,14,ui::Chrome);
                ui::Outline(g,box,14);
                ui::Glyph(g,width>300 ? ui::Icon::Camera : top>550 ? ui::Icon::ExtractText : ui::Icon::Pin,
                    rect(x+14,top+8,20,29),17);
                text(title,rect(x+42,top+8,width-54,29),heading.Get());
            };
            group(232,434,407,230,L"After Screenshot Capture");
            group(651,434,253,121,L"Pinned images");
            group(651,568,253,96,L"Text capture");
            text(L"Screenshot",rect(448,465,76,23),middle.Get(),ui::Muted);
            text(L"Recording",rect(546,465,76,23),middle.Get(),ui::Muted);
            constexpr PCWSTR labels[]{L"Show Quick Access Overlay",L"Copy to clipboard",L"Save automatically",
                L"Open in Editor",L"Pin",L"Open recording editor"};
            for (unsigned i=0;i<std::size(labels);++i) {
                const float y=500+28.f*i;
                g.Fill({248,y-14,623,y-13},ui::Hairline);
                text(labels[i],rect(248,y-13,192,26));
                if (i<4) toggle(466,y,v.screenshot[i],[&v,i]{v.screenshot[i]=!v.screenshot[i];});
                else if (i==4) toggle(466,y,v.screenshotPin,[&v]{v.screenshotPin^=1;});
                else text(L"—",rect(466,y-13,40,26),middle.Get(),ui::Muted);
                if (i<2 || i==5) {
                    const unsigned output=i==5 ? 3 : i;
                    toggle(564,y,v.recording[output],[&v,output]{v.recording[output]=!v.recording[output];});
                } else text(i==2 ? L"Always" : L"—",rect(564,y-13,40,26),middle.Get(),ui::Muted);
            }
            text(L"Round pin corners",rect(666,468,165,26));
            toggle(848,481,v.pinCorners,[&v]{v.pinCorners^=1;});
            text(L"Show pin shadow",rect(666,495,165,26));
            toggle(848,508,v.pinShadow,[&v]{v.pinShadow^=1;});
            text(L"Show pin border",rect(666,522,165,26));
            toggle(848,535,v.pinBorder,[&v]{v.pinBorder^=1;});
            text(L"Join recognized lines",rect(666,602,165,26));
            toggle(848,615,v.ocrJoin,[&v]{v.ocrJoin^=1;});
            text(L"Detect links",rect(666,629,165,26));
            toggle(848,642,v.ocrDetectLinks,[&v]{v.ocrDetectLinks^=1;});
        } else if (d.page==Shortcuts) {
            constexpr unsigned order[]{0,1,7,5,6,9,13,2,3,4,8,10,11,12,14,15};
            constexpr PCWSTR titles[]{L"Capture",L"Recording",L"Tools"};
            constexpr float tops[]{103,345,417}, bottoms[]{338,410,672};
            unsigned occurrence{};
            for (unsigned group=0;group<3;++group) {
                card(tops[group],bottoms[group],titles[group]);
                const auto count=group==0 ? 7u : group==1 ? 1u : 8u;
                for (unsigned j=0;j<count;++j) {
                    const auto i=order[occurrence++];
                    const auto y=tops[group]+49+float(j)*27;
                    const auto area=rect(584,y-14,229,28);
                    text(Fields[i],rect(252,y-14,269,28));
                    const bool conflict=d.Conflict(i);
                    if (conflict) text(L"Fix shortcut",rect(487,y-12,94,24),caption.Get(),ui::Color(0xFF766E));
                    g.Round(area,7,ui::Color(0x1F1F21));
                    ui::Outline(g,area,7,conflict ? ui::Destructive : ui::Hairline);
                    const auto& value=d.keys[i];
                    float x=591;
                    if (conflict) text(value,rect(x,y-11,216,22),caption.Get());
                    else {
                        for (size_t start=0;start<value.size();) {
                            const auto stop=value.find(L'+',start);
                            const auto part=std::wstring_view(value).substr(start,stop==std::wstring::npos ? stop : stop-start);
                            const float w=std::max(24.f,14.f+float(part.size())*7);
                            g.Round(rect(x,y-10,w,20),4,ui::Field);
                            text(part,rect(x,y-10,w,20),middle.Get());
                            x+=w+5;
                            if (stop==std::wstring::npos) break;
                            start=stop+1;
                        }
                    }
                    click(area,[&d,i,area]{EditField(d,int(i),area);});
                    pill(L"Reset",rect(823,y-13,61,26),[&d,i]{d.keys[i]=ShortcutText(DefaultSettings().shortcuts[i]);});
                }
            }
        } else if (d.page==QuickAccessPage) {
            card(116,576,L"Card position and size",L"Click a corner on the display or use the buttons.");
            const auto monitor=rect(254,193,272,170);
            g.Round(monitor,12,ui::Color(0x14171D));
            ui::Outline(g,monitor,12,ui::Color(0x656A76));
            g.Round(rect(263,202,254,152),6,ui::Color(0x232B3D));
            g.Fill(rect(263,344,254,10),ui::Color(0x1C2230));
            g.Round(rect(373,364,34,15),5,ui::Field);
            g.Round(rect(345,379,90,4),2,ui::Hairline);
            for (unsigned i=0;i<4;++i) {
                const float x=i&1 ? 414.f : 273.f, y=i&2 ? 279.f : 211.f;
                const auto zone=rect(x,y,93,65);
                if (v.quickCorner==i) {
                    const float scale=float(v.quickScale)/100;
                    const float w=56*scale, h=35*scale;
                    const float left=i&1 ? zone.right-w : zone.left, top=i&2 ? zone.bottom-h : zone.top;
                    g.Round(rect(left-3,top-3,w+6,h+6),8,ui::Color(0x0A84FF,.35f));
                    g.Round(rect(left,top,w,h),6,ui::Accent);
                    g.Round(rect(left+5,top+5,w-10,h-10),3,ui::Color(0x17385C));
                    g.Round(rect(left+9,top+9,w*.39f,3),1.5f,ui::Color(0xA3CEFF));
                } else {
                    const float dotX=i&1 ? zone.right-20 : zone.left;
                    const float dotY=i&2 ? zone.bottom-20 : zone.top;
                    ui::Outline(g,rect(dotX,dotY,20,20),5,ui::Color(0x8B94A5,.62f));
                }
                click(zone,[&v,i]{v.quickCorner=i;});
                pill(Corners[i],rect(558+165.f*(i&1),211+45.f*(i>>1),155,35),
                    [&v,i]{v.quickCorner=i;},v.quickCorner==i);
            }
            text(L"Card scale",rect(558,347,224,30),heading.Get());
            text(std::to_wstring(v.quickScale)+L"%",rect(821,347,63,30),center.Get(),ui::Muted);
            const float thumb=SliderBox.left+float(v.quickScale-75)*(SliderBox.right-SliderBox.left)/75;
            g.Round(rect(SliderBox.left,399,SliderBox.right-SliderBox.left,5),2.5f,ui::Field);
            if (thumb>SliderBox.left) g.Round({SliderBox.left,399,thumb,404},2.5f,ui::Accent);
            g.Round(rect(thumb-8,394,16,16),8,ui::Ink);
            click(SliderBox,[&v]{v.quickScale=v.quickScale>=150 ? 75 : v.quickScale+5;});
            line(420);
            choices(L"Display",437,651,112,v.quickActiveDisplay,{L"Primary",L"Active"});
            row(L"Auto-dismiss the card",468,v.quickDismiss!=0,[&v]{v.quickDismiss^=1;});
            choices(L"Dismiss after",498,580,72,v.quickDismissSeconds,{L"3 sec",L"5 sec",L"8 sec",L"15 sec"},{3,5,8,15});
            choices(L"On auto-dismiss",528,596,92,v.quickDismissAction,{L"Close",L"Save",L"Copy"});
            row(L"Save images directly to the capture folder",558,v.quickSaveImmediately!=0,[&v]{v.quickSaveImmediately^=1;});
            card(580,666,L"Drag out");
            row(L"Close card after a successful drop",636,v.quickCloseAfterDrag!=0,[&v]{v.quickCloseAfterDrag^=1;});
        } else if (d.page==RecordingPage && d.recordingOptions) {
            pill(L"Video and audio",rect(692,75,192,30),[&d]{d.recordingOptions=false;});
            card(116,314,L"Recording controls");
            choices(L"Countdown",181,475,63,v.countdown,{L"Off",L"1 s",L"2 s",L"3 s",L"4 s",L"5 s"});
            row(L"Show floating controls",230,v.recordingControls!=0,[&v]{v.recordingControls^=1;},
                L"Stop from the tray when hidden");
            row(L"Remember last recording area",276,v.rememberRecording!=0,[&v]{
                if (!(v.rememberRecording^=1)) v.lastRecording={};
            });
            card(324,462,L"Video dimensions");
            choices(L"Maximum resolution",390,492,93,v.maxResolution,{L"Original",L"4K",L"1080p",L"720p"});
            row(L"Scale high-DPI video to 1x",434,v.scaleVideo!=0,[&v]{v.scaleVideo^=1;});
            card(472,663,L"Input overlays");
            row(L"Hide cursor while typing",534,v.hideCursorTyping!=0,[&v]{v.hideCursorTyping^=1;});
            row(L"Show commands only",575,v.commandsOnly!=0,[&v]{v.commandsOnly^=1;},
                L"Off also shows a typing indicator");
            choices(L"Key position",627,350,84,v.keyPosition,
                {L"Top left",L"Top",L"Top right",L"Lower left",L"Bottom",L"Lower right"});
        } else if (d.page==RecordingPage) {
            pill(L"Controls and sizing",rect(692,75,192,30),[&d]{d.recordingOptions=true;});
            card(116,294,L"Video and GIF");
            const auto badge=rect(689,128,195,29);
            g.Round(badge,14,d.hardware ? ui::Color(0x233C31) : ui::Field);
            text(d.hardware ? L"Hardware encoder detected" : L"No hardware encoder detected",badge,middle.Get(),
                d.hardware ? ui::Color(0x9BE1B7) : ui::Muted);
            choices(L"Frame rate",177,608,88,v.recordingRate,{L"30 fps",L"60 fps",L"24 fps"},{1,0,2});
            line(196);
            choices(L"Quality",216,554,106,v.recordingQuality,{L"Standard",L"Smaller",L"Higher"});
            line(234);
            choices(L"GIF frame rate",248,608,88,v.gifRate,{L"6 fps",L"12 fps",L"24 fps"},{1,0,2});
            choices(L"GIF quality",277,608,88,v.gifQuality,{L"Best",L"Medium",L"Small"});
            card(300,410,L"");
            text(L"Audio and GIF size",rect(252,303,610,25),heading.Get());
            row(L"Microphone",337,v.recordingInputs[0]!=0,[&v]{v.recordingInputs[0]^=1;});
            line(351);
            row(L"System audio",367,v.recordingInputs[1]!=0,[&v]{v.recordingInputs[1]^=1;});
            choices(L"GIF maximum edge",394,554,78,v.gifSize,{L"Auto",L"480 px",L"720 px",L"1080 px"});
            card(418,654,L"");
            text(L"Camera and overlays",rect(252,420,610,22),heading.Get());
            row(L"Webcam",449,v.recordingInputs[2]!=0,[&v]{v.recordingInputs[2]^=1;});
            choices(L"Webcam position",482,458,102,v.cameraCorner,
                {Corners[0],Corners[1],Corners[2],Corners[3]});
            line(498);
            row(L"Show mouse clicks",515,v.recordingInputs[3]!=0,[&v]{v.recordingInputs[3]^=1;});
            line(531);
            row(L"Show keystrokes",548,v.recordingInputs[4]!=0,[&v]{v.recordingInputs[4]^=1;});
            line(564);
            row(L"Show cursor in recording",581,v.recordingCursor!=0,[&v]{v.recordingCursor^=1;});
            line(597);
            row(L"Show elapsed time",614,v.recordingTimer!=0,[&v]{v.recordingTimer^=1;});
            row(L"Optimize GIF palettes",641,v.optimizeGif!=0,[&v]{v.optimizeGif^=1;});
        } else if (d.page==Screenshots && d.captureOptions) {
            pill(L"File settings",rect(720,75,164,30),[&d]{d.captureOptions=false;});
            card(116,304,L"Screenshot background");
            choices(L"Background",175,585,146,v.screenshotBackground,{L"None",L"Solid color"});
            choices(L"Color",219,464,100,v.backgroundColor,{L"Sky",L"Coral",L"Charcoal",L"White"});
            row(L"Add a shadow on the background",266,v.backgroundShadow!=0,[&v]{v.backgroundShadow^=1;});
            card(315,487,L"Window captures");
            row(L"Use desktop wallpaper as the background",372,v.windowBackground!=0,[&v]{v.windowBackground^=1;});
            choices(L"Wallpaper padding",414,571,100,v.windowPadding,{L"16 px",L"32 px",L"64 px"});
            row(L"Trim shadows outside rounded corners",455,v.trimWindowShadow!=0,[&v]{v.trimWindowShadow^=1;});
            card(498,666,L"Notifications");
            choices(L"Text capture (card off)",551,571,100,v.notifyOcr,{L"In app",L"System",L"Off"});
            choices(L"Image copied",593,571,100,v.notifyCopy,{L"In app",L"System",L"Off"});
            choices(L"Image saved",635,571,100,v.notifySave,{L"In app",L"System",L"Off"});
        } else if (d.page==Screenshots) {
            pill(L"Background and notifications",rect(632,75,252,30),[&d]{d.captureOptions=true;});
            card(116,222,L"Image files");
            constexpr unsigned webp=unsigned(ImageFormat::WebP);
            if (v.imageFormat==unsigned(ImageFormat::Bmp))
                choices(L"Export format",175,501,91,v.imageFormat,{L"PNG",L"WebP",L"JPEG",L"BMP"},{0,2,3,1},
                    WebPExportAvailable() ? -1 : int(webp));
            else choices(L"Export format",175,603,90,v.imageFormat,{L"PNG",L"WebP",L"JPEG"},{0,2,3},
                WebPExportAvailable() ? -1 : int(webp));
            if (!WebPExportAvailable()) text(L"WebP is available in the Rust-linked build.",rect(252,193,570,21),caption.Get(),ui::Muted);
            card(236,511,L"File names and location");
            const auto edit=rect(252,287,632,31);
            g.Round(edit,7,ui::Field);
            text(v.name,rect(261,287,610,31),mono.Get());
            click(edit,[&d,edit]{EditField(d,EditName,edit);});
            for (unsigned i=0;i<std::size(Tokens);++i)
                pill(Tokens[i],rect(252+83.f*i,329,75,26),[&d,&v,i,edit] {
                    if (v.name.size()+wcslen(Tokens[i])>180) return;
                    if (!v.name.empty() && v.name.back()!=L' ' && v.name.size()+wcslen(Tokens[i])<180) v.name+=L' ';
                    v.name+=Tokens[i];
                    EditField(d,EditName,edit,false);
                });
            text(L"Filename preview",rect(253,369,156,30),caption.Get(),ui::Muted);
            const auto sample=CaptureFilename(v.name,L"capture",ScreenshotExtension(v.imageFormat),{2026,12,0,20,14,32,8,0});
            text(sample,rect(410,369,473,30),mono.Get());
            row(L"Ask for a name when saving after capture",435,v.askForName!=0,[&v]{v.askForName^=1;});
            row(L"Freeze screen during selection",479,v.freezeScreen!=0,[&v]{v.freezeScreen^=1;});
            card(517,666,L"Capture timer and history");
            row(L"Keep local history",567,v.historyEnabled!=0,[&v]{v.historyEnabled^=1;});
            choices(L"Keep history for days",602,500,91,v.historyAge,{L"No time limit",L"7 days",L"30 days",L"90 days"});
            choices(L"Capture timer",641,580,72,v.selfTimerSeconds,
                {L"1 sec",L"3 sec",L"5 sec",L"10 sec"},{1,3,5,10});
        } else if (d.page==Annotate) {
            card(116,319,L"Drawing");
            text(L"Default color",rect(252,161,380,33));
            for (unsigned i=0;i<std::size(AnnotationColors);++i) {
                const auto box=rect(600+48.f*i,164,28,28);
                g.Round(box,14,ui::Color(AnnotationColors[i]));
                ui::Outline(g,box,14,v.annotateColor==i ? ui::Ink : ui::Hairline);
                if (v.annotateColor==i) ui::Glyph(g,ui::Icon::Check,box,14,
                    i==5 ? ui::Canvas : ui::Ink);
                click(box,[&v,i]{v.annotateColor=i;});
            }
            line(205);
            choices(L"Default stroke",227,536,82,v.annotateStroke,{L"Auto",L"2 px",L"4 px",L"6 px"});
            line(248);
            row(L"Keep editor above other windows",269,v.editorTopmost!=0,[&v]{v.editorTopmost^=1;});
            line(281);
            row(L"Expand canvas when adding a capture",300,v.autoExpandCanvas!=0,[&v]{v.autoExpandCanvas^=1;});
            card(327,457,L"Redaction");
            choices(L"Default style",368,550,107,v.redactionStyle,{L"Black Out",L"Blur",L"Pixelate"});
            line(392);
            row(L"Sanitize shared images",418,v.sanitizedExport!=0,[&v]{v.sanitizedExport^=1;});
            text(L"Replace blurred or pixelated redactions with solid black when sharing.",
                rect(252,431,602,20),caption.Get(),ui::Muted);
            card(472,602,L"Input");
            row(L"Smooth pencil strokes",526,v.smoothPen!=0,[&v]{v.smoothPen^=1;});
            row(L"Reverse arrow direction",565,v.inverseArrow!=0,[&v]{v.inverseArrow^=1;});
        } else if (d.page==Advanced) {
            card(116,427,L"Region selection");
            choices(L"Crosshair mode",169,555,105,v.crosshairMode,{L"Hold Ctrl",L"Always",L"Never"});
            row(L"Show crosshair",203,v.showCrosshair!=0,[&v]{v.showCrosshair^=1;});
            choices(L"Magnifier",237,467,135,v.showMagnifier,{L"With Ctrl or Alt",L"Always",L"Never"});
            row(L"Adjust region before capture",271,v.adjustSelection!=0,[&v]{v.adjustSelection^=1;});
            row(L"Reuse region in All-in-One",305,v.rememberAllInOne!=0,[&v]{v.rememberAllInOne^=1;});
            choices(L"Snap guides to edges",339,516,88,v.measureTolerance,{L"Off",L"Strong",L"Medium",L"Soft"});
            row(L"Save high-DPI captures at 1x",373,v.downscaleHiDpi!=0,[&v]{v.downscaleHiDpi^=1;});
            row(L"Include the cursor in screenshots",407,v.screenshotCursor!=0,[&v]{v.screenshotCursor^=1;});
            card(440,666,L"After Text Capture (OCR)");
            text(L"OCR language",rect(252,479,380,30));
            pill(v.ocrLanguage.empty() ? L"Auto  ▾" : v.ocrLanguage+L"  ▾",rect(658,479,226,30),[&d,&v] {
                if (!d.window) return;
                const auto menu=CreatePopupMenu();
                if (!menu) return;
                for (size_t i=0;i<d.languages.size();++i)
                    AppendMenuW(menu,MF_STRING|(v.ocrLanguage==d.languages[i] ? MF_CHECKED : 0),
                        i+1,d.languages[i].empty() ? L"Auto" : d.languages[i].c_str());
                RECT client{};
                GetClientRect(d.window,&client);
                POINT point{MulDiv(LONG(PageX(658)),Width(client),SettingsWidth),MulDiv(509,Height(client),SettingsHeight)};
                ClientToScreen(d.window,&point);
                const auto result=TrackPopupMenu(menu,TPM_RETURNCMD,point.x,point.y,0,d.window,nullptr);
                DestroyMenu(menu);
                if (result) v.ocrLanguage=d.languages[result-1];
            });
            row(L"Automatically copy captured text",530,v.ocrAutoCopy!=0,[&v]{v.ocrAutoCopy^=1;});
            row(L"Show result card in the bottom-right corner",566,v.ocrShowCard!=0,[&v]{v.ocrShowCard^=1;});
            row(L"Detect QR codes",602,v.ocrDetectQr!=0,[&v]{v.ocrDetectQr^=1;});
            choices(L"Dismiss card after",638,516,88,v.ocrDismissSeconds,{L"3 s",L"5 s",L"8 s",L"Manual"},{3,5,8,0});
        } else {
            const auto box=rect(232,116,672,456);
            g.Round(box,13,ui::Chrome);
            ui::Outline(g,box,13);
            icon(rect(526,174,84,84));
            text(L"WinShot X",rect(252,290,632,48),bigCenter.Get());
            text(L"Version " WINSHOT_NATIVE_VERSION,rect(252,348,632,24),center.Get(),ui::Muted);
            text(L"Free & MIT Open Source by Kal Voe",rect(252,382,632,27),center.Get());
            const auto badge=rect(462,426,212,30);
            g.Round(badge,15,ui::Color(0x203950));
            const auto abi=CoreVersion();
            text(abi ? L"Shared Rust core · ABI "+std::to_wstring(abi) : L"Standalone Windows build",
                badge,middle.Get(),ui::Color(0xA3CEFF));
            pill(L"Third-party notices",rect(457,535,222,30),[&d] {
                if (d.window) DialogBoxW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_NOTICES),d.window,NoticesProc);
            });
            pill(L"View benchmarks ↗",rect(391,493,170,35),[&d] {
                if (d.window) ShellExecuteW(d.window,L"open",
                    L"https://github.com/Kal-Voe/WinShot/blob/xplat-rust-hillclimb/apps/windows-native/native-baseline.json",
                    nullptr,nullptr,SW_SHOWNORMAL);
            });
            pill(L"GitHub ↗",rect(573,493,170,35),[&d] {
                if (d.window) ShellExecuteW(d.window,L"open",L"https://github.com/Kal-Voe/WinShot",nullptr,nullptr,SW_SHOWNORMAL);
            });
        }

        g.Fill({232,679,904,680},ui::Hairline);
        if (d.page!=About && d.page!=Advanced) pill(L"Restore defaults",rect(232,694,139,32),[&d,&v]{
            EndEdit(d);
            if (d.window && MessageBoxW(d.window,L"Restore defaults for this page?",L"WinShot X Settings",
                MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2)!=IDYES) return;
            const auto defaults=DefaultSettings();
            for (const auto& option:Options) if (option.page==d.page) v.*option.value=defaults.*option.value;
            switch (d.page) {
            case General:
                for (const auto member:BehaviorFlags) v.*member=defaults.*member;
                v.shutterSound=defaults.shutterSound;
                v.screenshot=defaults.screenshot; v.recording=defaults.recording;
                v.folder=defaults.folder; v.screenshotPin=defaults.screenshotPin;
                v.pinCorners=defaults.pinCorners; v.pinShadow=defaults.pinShadow; v.pinBorder=defaults.pinBorder;
                v.ocrJoin=defaults.ocrJoin; v.ocrDetectLinks=defaults.ocrDetectLinks;
                break;
            case Shortcuts:
                v.shortcuts=defaults.shortcuts;
                for (size_t i=0;i<d.keys.size();++i) d.keys[i]=ShortcutText(v.shortcuts[i]);
                break;
            case QuickAccessPage:
                v.quickCorner=defaults.quickCorner; v.quickScale=defaults.quickScale; v.quickDismiss=defaults.quickDismiss;
                v.quickDismissSeconds=defaults.quickDismissSeconds;
                v.quickSaveImmediately=defaults.quickSaveImmediately;
                v.quickCloseAfterDrag=defaults.quickCloseAfterDrag;
                break;
            case RecordingPage:
                v.countdown=defaults.countdown; v.recordingControls=defaults.recordingControls;
                v.scaleVideo=defaults.scaleVideo; v.maxResolution=defaults.maxResolution;
                v.rememberRecording=defaults.rememberRecording; v.lastRecording={};
                v.commandsOnly=defaults.commandsOnly; v.keyPosition=defaults.keyPosition;
                v.hideCursorTyping=defaults.hideCursorTyping;
                v.recordingCursor=defaults.recordingCursor; v.recordingTimer=defaults.recordingTimer;
                v.recordingInputs=defaults.recordingInputs; v.cameraCorner=defaults.cameraCorner;
                v.recordingQuality=defaults.recordingQuality;
                v.gifQuality=defaults.gifQuality; v.gifSize=defaults.gifSize; v.optimizeGif=defaults.optimizeGif;
                break;
            case Screenshots:
                v.name=defaults.name; v.folder=defaults.folder; v.askForName=defaults.askForName;
                v.freezeScreen=defaults.freezeScreen; v.screenshotBackground=defaults.screenshotBackground;
                v.backgroundColor=defaults.backgroundColor; v.backgroundShadow=defaults.backgroundShadow;
                v.windowBackground=defaults.windowBackground; v.windowPadding=defaults.windowPadding;
                v.trimWindowShadow=defaults.trimWindowShadow; v.notifyOcr=defaults.notifyOcr;
                v.notifyCopy=defaults.notifyCopy; v.notifySave=defaults.notifySave;
                break;
            case Annotate:
                v.autoExpandCanvas=defaults.autoExpandCanvas;
                v.annotateColor=defaults.annotateColor; v.annotateStroke=defaults.annotateStroke;
                v.redactionStyle=defaults.redactionStyle; v.sanitizedExport=defaults.sanitizedExport;
                break;
            case Advanced: v.ocrLanguage=defaults.ocrLanguage; break;
            }
        });
        pill(L"Done",rect(821,694,83,32),[&d,&v]{
            EndEdit(d);
            for (size_t i=0;i<d.keys.size();++i) {
                if (d.Conflict(i)) {
                    Navigate(d,Shortcuts);
                    return;
                }
                v.shortcuts[i]=*ParseShortcut(d.keys[i]);
            }
            if (!v.folder.empty()) {
                const auto attrs=GetFileAttributesW(v.folder.c_str());
                if (v.folder.find_first_of(L"\r\n")!=std::wstring::npos ||
                    attrs==INVALID_FILE_ATTRIBUTES || !(attrs&FILE_ATTRIBUTE_DIRECTORY)) {
                    Navigate(d,General);
                    if (d.window) MessageBoxW(d.window,L"Enter an existing save folder or clear the field.",L"Save folder",MB_ICONWARNING);
                    return;
                }
            }
            if (v.name.empty() || v.name.size()>180 || v.name.find_first_of(L"<>:\"/\\|?*\r\n")!=std::wstring::npos) {
                Navigate(d,Screenshots);
                if (d.window) MessageBoxW(d.window,L"Use a filename template with up to 180 characters and no reserved filename symbols.",
                    L"Filename template",MB_ICONWARNING);
                return;
            }
            d.accept=true;
            if (d.window) DestroyWindow(d.window);
        },true);
        g.draw->SetTransform(D2D1::Matrix3x2F::Identity());
    });
}

void Refresh(Dialog& d) {
    d.surface=SettingsPixels(d);
    if (d.window) {
        d.timer.Sync(d.window,d.tab.active || std::any_of(d.toggles.begin(),d.toggles.end(),
            [](const auto& entry){ return entry.amount.active; }));
        InvalidateRect(d.window,nullptr,FALSE);
    }
}
bool Activate(Dialog& d,D2D1_POINT_2F point) {
    for (size_t i=0;i<d.hits.size();++i) if (ui::Contains(d.hits[i].box,point)) {
        d.focus=int(i);
        const auto action=d.hits[i].act;
        action();
        return true;
    }
    return false;
}
LRESULT CALLBACK SettingsProc(HWND window,UINT message,WPARAM wp,LPARAM lp) {
    const auto d=reinterpret_cast<Dialog*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    if (!d) return DefWindowProcW(window,message,wp,lp);
    const auto point=[&] {
        RECT r{};
        GetClientRect(window,&r);
        return D2D1_POINT_2F{float(GET_X_LPARAM(lp))*SettingsWidth/Width(r),
            float(GET_Y_LPARAM(lp))*SettingsHeight/Height(r)};
    };
    try {
        switch (message) {
        case WM_TIMER:
            if (wp==motion::TimerId) {
                const auto now=motion::Time();
                d->tab.Tick(now);
                for (auto& entry : d->toggles) entry.amount.Tick(now);
                Refresh(*d);
            }
            return 0;
        case WM_NCDESTROY:
            d->timer.Sync(nullptr,false);
            break;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            const auto dc=BeginPaint(window,&paint);
            RECT r{};
            GetClientRect(window,&r);
            ui::Blit(dc,d->surface,r);
            EndPaint(window,&paint);
            return 0;
        }
        case WM_CTLCOLOREDIT: return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp),true));
        case WM_COMMAND:
            if (reinterpret_cast<HWND>(lp)==d->field && HIWORD(wp)==EN_CHANGE && d->editing!=NoEdit) {
                std::wstring value(size_t(GetWindowTextLengthW(d->field))+1,L'\0');
                value.resize(GetWindowTextW(d->field,value.data(),int(value.size())));
                if (d->editing==EditName) d->values.name=std::move(value);
                else if (d->editing==EditFolder) d->values.folder=std::move(value);
                else d->keys[d->editing]=std::move(value);
                Refresh(*d);
            }
            return 0;
        case WM_LBUTTONDOWN:
            if (d->page==QuickAccessPage && ui::Contains(SliderBox,{(point().x-24)/SettingsPageScale+232,point().y})) {
                d->dragging=true;
                SetCapture(window);
                SetScale(*d,(point().x-24)/SettingsPageScale+232);
                Refresh(*d);
            }
            return 0;
        case WM_MOUSEMOVE:
            if (d->dragging) { SetScale(*d,(point().x-24)/SettingsPageScale+232); Refresh(*d); }
            return 0;
        case WM_CAPTURECHANGED: d->dragging=false; return 0;
        case WM_LBUTTONUP:
            if (d->dragging) {
                d->dragging=false;
                SetScale(*d,(point().x-24)/SettingsPageScale+232);
                ReleaseCapture();
            }
            else {
                EndEdit(*d);
                SetFocus(window);
                Activate(*d,point());
            }
            if (IsWindow(window)) Refresh(*d);
            return 0;
        case WM_KEYDOWN:
            if (wp==VK_ESCAPE) { DestroyWindow(window); return 0; }
            if (wp==VK_TAB && !d->hits.empty()) {
                const auto count=int(d->hits.size());
                const bool reverse=GetKeyState(VK_SHIFT)<0;
                d->focus=d->focus<0 ? (reverse ? count-1 : 0) : (d->focus+count+(reverse ? -1 : 1))%count;
                Refresh(*d);
            } else if (d->focus>=0 && d->focus<int(d->hits.size())) {
                const auto& hit=d->hits[d->focus];
                if (wp==VK_RETURN || wp==VK_SPACE) {
                    const auto act=hit.act;
                    act();
                    if (IsWindow(window)) Refresh(*d);
                } else if ((wp==VK_LEFT || wp==VK_RIGHT) && hit.box.left==PageX(SliderBox.left) && hit.box.top==SliderBox.top) {
                    d->values.quickScale=unsigned(std::clamp(int(d->values.quickScale)+(wp==VK_LEFT ? -1 : 1),75,150));
                    Refresh(*d);
                }
            }
            return 0;
        }
    } catch (...) {
        MessageBoxW(window,L"WinShot X could not update this setting.",L"WinShot X Settings",MB_ICONERROR);
    }
    return DefWindowProcW(window,message,wp,lp);
}
void OpenSettingsGraphics(Dialog& d,ID3D11Device* device=nullptr) {
    if (device) {
        d.device=device;
        d.graphics.Open(device);
        d.graphics.Text();
    } else d.device=ui::SurfaceDevice(d.graphics);
    d.icon=ImageBitmap(d.graphics,AppIconPixels(128));
}
