namespace {
HWND activeOcr{};
constexpr int ResultWidth=360,ResultHeight=180;
constexpr RECT DismissBox{318,8,352,40},CopyBox{16,134,98,165},SingleBox{106,134,218,165},LinkBox{226,134,338,165};

std::wstring SingleLine(std::wstring_view text) {
    std::wstring out;
    bool pending=false;
    for (auto ch:text) {
        if (ch==L'\r' || ch==L'\n') pending=!out.empty();
        else if (!(pending && iswspace(ch))) {
            if (pending && !iswspace(out.back())) out+=L' ';
            pending=false;
            out+=ch;
        }
    }
    return out;
}
struct ResultCard {
    std::wstring text;
    bool copied{},links{},inside{};
    unsigned confirmation{};
    ULONGLONG remaining{},started{};
    UINT dpi=96;
    ui::LayeredWindow layer;
    int Px(int value) const { return MulDiv(value,dpi,96); }
    ui::RoundedPanel Panel() const { return {{0,0,Px(ResultWidth),Px(ResultHeight)},float(Px(16))}; }
    ui::RoundedFrame Paint() const {
        auto& cache=UiGraphics();
        auto& g=cache.card;
        const auto panel=Panel();
        const auto image=RenderPixels(g,cache.device.Get(),panel.box.right,panel.box.bottom,[&] {
            g.draw->SetTransform(D2D1::Matrix3x2F::Scale(dpi/96.f,dpi/96.f));
            g.draw->Clear(ui::Chrome);
            const auto heading=ui::Format(g,16,false,true),body=ui::Format(g,14);
            const auto button=ui::Format(g,13,true,true);
            ui::Glyph(g,ui::Icon::ExtractText,{15,10,39,38},21,ui::Color(0x72BDFF));
            ui::Text(g,text.empty() ? L"No text found" : copied ? L"Text copied" : L"Text captured",
                {48,9,315,39},heading.Get());
            ui::Text(g,L"×",{318,8,352,40},ui::Format(g,21,true).Get());
            body->SetWordWrapping(DWRITE_WORD_WRAPPING_WRAP);
            body->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_NEAR);
            ui::Text(g,text.empty() ? L"Try selecting a larger area." : text.substr(0,360),{16,47,344,103},body.Get());
            if (!text.empty()) {
                const auto lines=1+std::count(text.begin(),text.end(),L'\n');
                const auto count=std::to_wstring(text.size())+L" characters  ·  "+std::to_wstring(lines)+(lines==1 ? L" line" : L" lines");
                ui::Text(g,count,{16,104,344,127},ui::Format(g,12).Get(),ui::Muted);
                const auto action=[&](RECT rect,PCWSTR label,unsigned id) {
                    const D2D1_RECT_F box{float(rect.left),float(rect.top),float(rect.right),float(rect.bottom)};
                    g.Round(box,7,id==1 ? ui::Primary : ui::Field);
                    ui::Text(g,confirmation==id ? L"Copied" : label,box,button.Get());
                };
                action(CopyBox,L"Copy",1);
                action(SingleBox,L"Copy 1-Line",2);
                if (links) action(LinkBox,L"Open link",3);
            }
            g.draw->SetTransform(D2D1::Matrix3x2F::Identity());
        });
        return ui::RoundFrame(image,{&panel,1},ui::ShadowMargin(dpi));
    }
    void Arm(HWND hwnd) {
        started=GetTickCount64();
        if (remaining) SetTimer(hwnd,1,UINT(remaining),nullptr);
    }
};

LRESULT CALLBACK ResultProc(HWND hwnd,UINT msg,WPARAM wp,LPARAM lp) {
    auto card=reinterpret_cast<ResultCard*>(GetWindowLongPtrW(hwnd,GWLP_USERDATA));
    if (!card) return DefWindowProcW(hwnd,msg,wp,lp);
    try {
        switch (msg) {
        case WM_NCDESTROY:
            UnregisterHotKey(hwnd,1);
            if (activeOcr==hwnd) activeOcr=nullptr;
            SetWindowLongPtrW(hwnd,GWLP_USERDATA,0);
            delete card;
            break;
        case WM_HOTKEY: case WM_CLOSE: DestroyWindow(hwnd); return 0;
        case WM_KEYDOWN: if (wp==VK_ESCAPE) DestroyWindow(hwnd); return 0;
        case WM_MOUSEMOVE:
            if (!card->inside) {
                card->inside=true;
                TRACKMOUSEEVENT event{sizeof(event),TME_LEAVE,hwnd,0};
                TrackMouseEvent(&event);
                KillTimer(hwnd,1);
                const auto elapsed=GetTickCount64()-card->started;
                if (card->remaining) card->remaining=elapsed>=card->remaining ? 1 : card->remaining-elapsed;
            }
            return 0;
        case WM_MOUSELEAVE: card->inside=false; card->Arm(hwnd); return 0;
        case WM_TIMER:
            if (wp==1 && !card->inside && GetTickCount64()-card->started>=card->remaining) DestroyWindow(hwnd);
            else if (wp==2) { KillTimer(hwnd,2); card->confirmation=0; card->layer.Present(hwnd,card->Paint()); }
            return 0;
        case WM_LBUTTONUP: {
            const auto margin=ui::ShadowMargin(card->dpi);
            const POINT point{MulDiv(GET_X_LPARAM(lp)-margin,96,card->dpi),MulDiv(GET_Y_LPARAM(lp)-margin,96,card->dpi)};
            if (PtInRect(&DismissBox,point)) { DestroyWindow(hwnd); return 0; }
            if (card->text.empty()) return 0;
            if (PtInRect(&CopyBox,point) || PtInRect(&SingleBox,point)) {
                const bool single=PtInRect(&SingleBox,point)!=0;
                try {
                    CopyText(hwnd,single ? SingleLine(card->text) : card->text);
                    card->confirmation=single ? 2 : 1;
                    SetTimer(hwnd,2,1000,nullptr);
                    card->layer.Present(hwnd,card->Paint());
                } catch (...) { MessageBeep(MB_ICONWARNING); }
            } else if (card->links && PtInRect(&LinkBox,point)) {
                const auto text=card->text;
                const auto urls=OcrLinks(text,true);
                if (auto menu=OcrLinkMenu(urls)) {
                    POINT cursor{}; GetCursorPos(&cursor);
                    const auto picked=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,cursor.x,cursor.y,0,hwnd,nullptr);
                    DestroyMenu(menu);
                    if (picked && size_t(picked)<=urls.size())
                        ShellExecuteW(hwnd,L"open",std::wstring(urls[picked-1]).c_str(),nullptr,nullptr,SW_SHOWNORMAL);
                }
            }
            return 0;
        }
        }
    } catch (...) { DestroyWindow(hwnd); return 0; }
    return DefWindowProcW(hwnd,msg,wp,lp);
}
}
void DismissOcrCard() { if (activeOcr) DestroyWindow(activeOcr); }
void ShowOcrCard(HWND owner,const std::wstring& text,bool copied) {
    DismissOcrCard();
    const auto instance=GetModuleHandleW(nullptr);
    constexpr auto name=L"WinShotX.Native.OcrResult";
    const WNDCLASSW cls{0,ResultProc,0,0,instance,nullptr,LoadCursorW(nullptr,IDC_ARROW),nullptr,nullptr,name};
    if (!RegisterClassW(&cls) && GetLastError()!=ERROR_CLASS_ALREADY_EXISTS) Check(E_FAIL);
    POINT cursor{}; GetCursorPos(&cursor);
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromPoint(cursor,MONITOR_DEFAULTTONEAREST),&monitor)) Check(E_FAIL);
    auto card=std::make_unique<ResultCard>();
    card->text=text;
    card->copied=copied;
    card->links=!OcrLinks(text,Settings().ocrDetectLinks!=0).empty();
    const auto seconds=Settings().ocrDismissSeconds;
    card->remaining=(seconds==0 || seconds==3 || seconds==8 ? seconds : 5)*1000ull;
    const auto hwnd=CreateWindowExW(WS_EX_LAYERED|WS_EX_TOOLWINDOW|WS_EX_TOPMOST,
        name,L"Text capture",WS_POPUP,cursor.x,cursor.y,1,1,owner,nullptr,instance,nullptr);
    if (!hwnd) Check(E_FAIL);
    activeOcr=hwnd;
    auto& state=*card;
    SetWindowLongPtrW(hwnd,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(card.release()));
    try {
        state.dpi=std::min(GetDpiForWindow(hwnd),UINT(Width(monitor.rcWork)*96/(ResultWidth+38)));
        const auto frame=state.Paint();
        const POINT origin{monitor.rcWork.right-LONG(frame.face.width)-state.Px(6),
            monitor.rcWork.bottom-LONG(frame.face.height)-state.Px(6)};
        SetWindowDisplayAffinity(hwnd,WDA_EXCLUDEFROMCAPTURE);
        state.layer.Present(hwnd,frame,&origin);
        ShowWindow(hwnd,SW_SHOWNOACTIVATE);
        state.layer.Follow(hwnd);
        RegisterHotKey(hwnd,1,MOD_NOREPEAT,VK_ESCAPE);
        state.Arm(hwnd);
    } catch (...) { DestroyWindow(hwnd); throw; }
}

void TestResultCard(PCWSTR report) {
    if (SingleLine(L"one\r\n\r\n two")!=L"one two") Check(E_FAIL);
    ResultCard card;
    card.text=L"Capture text in any window.\nKeep the original lines or copy one line.";
    card.copied=true;
    for (UINT dpi:{96u,144u,192u}) {
        card.dpi=dpi;
        const auto panel=card.Panel();
        const DWORD color=0x262628;
        ui::CheckCornerFrame(card.Paint(),{&panel,1},{&color,1},ui::ShadowMargin(dpi),report,
            (L"ocr-"+std::to_wstring(dpi)).c_str());
    }
}
