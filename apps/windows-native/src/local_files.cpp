#include "chrome.hpp"
#include "settings.hpp"
#include "resource.h"
#include "media_files.hpp"
#include <windowsx.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <shlwapi.h>
#include <cwctype>
#include <commdlg.h>
#include <dwmapi.h>
#include <wincodec.h>
#include <algorithm>
#include <cwchar>
#include <condition_variable>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>

namespace ws {
namespace {
struct OpenWithApp {
    std::wstring label;
    ComPtr<IAssocHandler> handler;
};

std::vector<OpenWithApp> RegisteredApps(PCWSTR path) {
    ComPtr<IEnumAssocHandlers> list;
    Check(SHAssocEnumHandlers(PathFindExtensionW(path),ASSOC_FILTER_NONE,&list));
    std::vector<OpenWithApp> apps;
    for (;;) {
        ComPtr<IAssocHandler> handler;
        const auto result=list->Next(1,&handler,nullptr);
        if (result==S_FALSE) break;
        Check(result);
        PWSTR raw{};
        if (SUCCEEDED(handler->GetUIName(&raw)) && raw && *raw) {
            struct Free { PWSTR value; ~Free() { CoTaskMemFree(value); } } free{raw};
            apps.push_back({raw,std::move(handler)});
        } else CoTaskMemFree(raw);
    }
    return apps;
}

}
ComPtr<IDataObject> ShellFileData(PCWSTR path) {
    ComPtr<IShellItem> item;
    Check(SHCreateItemFromParsingName(path,nullptr,IID_PPV_ARGS(&item)));
    ComPtr<IDataObject> file;
    Check(item->BindToHandler(nullptr,BHID_DataObject,IID_PPV_ARGS(&file)));
    return file;
}

namespace {
struct OpenWithPicker {
    PCWSTR filename;
    const std::vector<OpenWithApp>& apps;
};
INT_PTR CALLBACK OpenWithProc(HWND window,UINT message,WPARAM wp,LPARAM lp) {
    const auto list=GetDlgItem(window,IDC_OPEN_WITH_APPS);
    if (message==WM_INITDIALOG) {
        const auto& data=*reinterpret_cast<const OpenWithPicker*>(lp);
        SetDlgItemTextW(window,IDC_OPEN_WITH_FILE,data.filename);
        for (const auto& app : data.apps)
            SendMessageW(list,LB_ADDSTRING,0,reinterpret_cast<LPARAM>(app.label.c_str()));
        SendMessageW(list,LB_SETCURSEL,0,0);
        return TRUE;
    }
    if (message==WM_COMMAND && LOWORD(wp)==IDCANCEL) {
        EndDialog(window,0);
        return TRUE;
    }
    if (message==WM_COMMAND && (LOWORD(wp)==IDOK ||
        (LOWORD(wp)==IDC_OPEN_WITH_APPS && HIWORD(wp)==LBN_DBLCLK))) {
        const auto selected=SendMessageW(list,LB_GETCURSEL,0,0);
        if (selected!=LB_ERR) EndDialog(window,selected+1);
        return TRUE;
    }
    return FALSE;
}
}

void OpenWithRegisteredApp(HWND owner,PCWSTR path) {
    const auto apps=RegisteredApps(path);
    if (apps.empty()) {
        MessageBoxW(owner,L"Windows has no registered app for this file type.",L"Open with",MB_ICONINFORMATION);
        return;
    }
    const auto file=ShellFileData(path);
    const OpenWithPicker data{PathFindFileNameW(path),apps};
    const auto choice=DialogBoxParamW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_OPEN_WITH),owner,
        OpenWithProc,reinterpret_cast<LPARAM>(&data));
    if (choice==-1) Check(HRESULT_FROM_WIN32(GetLastError()));
    if (choice>0) Check(apps[size_t(choice-1)].handler->Invoke(file.Get()));
}

void TestOpenWithFile(PCWSTR path) {
    const auto file=ShellFileData(path);
    FORMATETC format{CF_HDROP,nullptr,DVASPECT_CONTENT,-1,TYMED_HGLOBAL};
    STGMEDIUM medium{};
    Check(file->GetData(&format,&medium));
    struct Release { STGMEDIUM& medium; ~Release() { ReleaseStgMedium(&medium); } } release{medium};
    const auto drop=static_cast<HDROP>(medium.hGlobal);
    wchar_t actual[32768]{};
    if (DragQueryFileW(drop,UINT_MAX,nullptr,0)!=1 ||
        !DragQueryFileW(drop,0,actual,DWORD(std::size(actual))) || _wcsicmp(path,actual)) Check(E_FAIL);
}

void RevealLocalFile(PCWSTR path) {
    PIDLIST_ABSOLUTE item{};
    Check(SHParseDisplayName(path,nullptr,&item,0,nullptr));
    const auto result=SHOpenFolderAndSelectItems(item,0,nullptr,0);
    CoTaskMemFree(item);
    Check(result);
}

namespace {
constexpr UINT ThumbnailReady=WM_APP+1;
struct ThumbJob { size_t index; std::wstring path; };
struct ThumbResult { size_t index; Image pixels; };
Image DecodeThumbnail(PCWSTR path,int kind,UINT width,UINT height);
int FileKind(std::wstring_view path);

class ThumbnailLoader {
    HWND window;
    std::mutex mutex;
    std::condition_variable ready;
    std::vector<ThumbJob> pending;
    std::vector<ThumbResult> completed;
    size_t active=SIZE_MAX, generation{};
    bool stopping{};
    std::thread worker;

    void Run() {
        if (FAILED(CoInitializeEx(nullptr,COINIT_MULTITHREADED))) return;
        struct Apartment { ~Apartment() { CoUninitialize(); } } apartment;
        std::unique_lock lock(mutex);
        for (;;) {
            ready.wait(lock,[&] { return stopping || !pending.empty(); });
            if (stopping) return;
            auto job=std::move(pending.back());
            pending.pop_back();
            active=job.index;
            const auto revision=generation;
            lock.unlock();
            Image pixels;
            try { pixels=DecodeThumbnail(job.path.c_str(),FileKind(job.path),520,328); }
            catch (...) {}
            lock.lock();
            if (revision==generation && !stopping) {
                completed.push_back({job.index,std::move(pixels)});
                PostMessageW(window,ThumbnailReady,0,0);
            }
            active=SIZE_MAX;
            ready.notify_all();
        }
    }
public:
    explicit ThumbnailLoader(HWND owner): window(owner),worker([this] { Run(); }) {}
    ~ThumbnailLoader() {
        { std::lock_guard lock(mutex); stopping=true; }
        ready.notify_one();
        worker.join();
    }
    void Queue(std::vector<ThumbJob> jobs) {
        std::lock_guard lock(mutex);
        std::erase_if(jobs,[&](const auto& job) {
            return job.index==active || std::any_of(completed.begin(),completed.end(),
                [&](const auto& result) { return job.index==result.index; });
        });
        pending=std::move(jobs);
        ready.notify_one();
    }
    std::vector<ThumbResult> Take() {
        std::lock_guard lock(mutex);
        return std::exchange(completed,{});
    }
    void FinishCurrent() {
        std::unique_lock lock(mutex);
        pending.clear();
        ready.wait(lock,[&] { return active==SIZE_MAX; });
    }
    void Reset() {
        std::lock_guard lock(mutex);
        ++generation;
        active=SIZE_MAX;
        pending.clear();
        completed.clear();
    }
};

constexpr UINT HistorySearch=101;
constexpr float Top=116, CardWidth=262, CardHeight=218, Gap=14, Footer=52;
enum HistorySort : unsigned { Added, Name, Size };
constexpr PCWSTR SortLabels[]{L"Date",L"Name",L"Size"};
struct HistoryPanel {
    std::vector<std::wstring> paths;
    std::unordered_map<size_t,ComPtr<ID2D1Bitmap1>> thumbs;
    std::vector<size_t> shown;
    std::unordered_set<size_t> bulk;
    std::unique_ptr<ThumbnailLoader> loader;
    std::shared_ptr<FileShare> share;
    HWND search{};
    INT_PTR choice{-1};
    size_t focused{SIZE_MAX}, anchor{SIZE_MAX};
    int filter{}, scroll{};
    HistorySort sort=Added;
    bool reverse{}, selecting{}, list{}, preview{};
    Graphics graphics;
    ComPtr<ID3D11Device> device;
};
constexpr PCWSTR Filters[]{L"All",L"Screenshots",L"Scrolling",L"Videos",L"GIFs"};
constexpr float FilterWidths[]{52,106,88,76,50};
constexpr D2D1_RECT_F SelectBox{22,67,106,93}, OpenBox{118,65,211,95};
enum BulkAction { SelectAll, CopyFilesAction, PinFiles, ExportFiles, DeleteFiles };
struct Command { PCWSTR label; ui::Icon icon; float width; };
constexpr Command Commands[]{
    {L"Select all",ui::Icon::Check,148}, {L"Copy to",ui::Icon::CopyTo,101}, {L"Pin",ui::Icon::Pin,72},
    {L"Share",ui::Icon::Share,107}, {L"Delete",ui::Icon::Trash,92}};
int FileKind(std::wstring_view path) {
    const auto dot=path.find_last_of(L'.');
    const auto ext=dot==path.npos ? std::wstring_view{} : path.substr(dot);
    if (!ext.empty() && !_wcsicmp(ext.data(),L".gif")) return 4;
    if (!ext.empty() && (!_wcsicmp(ext.data(),L".mp4") || !_wcsicmp(ext.data(),L".m4v") ||
        !_wcsicmp(ext.data(),L".mov"))) return 3;
    return path.find(L"scrolling")!=path.npos ? 2 : 1;
}
std::wstring Lowercase(std::wstring text) {
    std::transform(text.begin(),text.end(),text.begin(),[](wchar_t c) { return wchar_t(std::towlower(c)); });
    return text;
}
std::wstring_view Filename(std::wstring_view path) { return path.substr(path.find_last_of(L"\\/")+1); }
void FilterHistory(HistoryPanel& panel) {
    wchar_t search[260]{};
    if (panel.search) GetWindowTextW(panel.search,search,int(std::size(search)));
    const auto term=Lowercase(search);
    panel.shown.clear();
    for (size_t i=0;i<panel.paths.size();++i)
        if ((!panel.filter || FileKind(panel.paths[i])==panel.filter) &&
            Lowercase(panel.paths[i]).find(term)!=std::wstring::npos) panel.shown.push_back(i);
    if (panel.sort==Added) {
        if (panel.reverse) std::reverse(panel.shown.begin(),panel.shown.end());
    } else {
        std::vector<ULONGLONG> sizes(panel.paths.size());
        if (panel.sort==Size) for (const auto index : panel.shown) {
            WIN32_FILE_ATTRIBUTE_DATA info{};
            if (GetFileAttributesExW(panel.paths[index].c_str(),GetFileExInfoStandard,&info))
                sizes[index]=(ULONGLONG(info.nFileSizeHigh)<<32)|info.nFileSizeLow;
        }
        std::stable_sort(panel.shown.begin(),panel.shown.end(),[&](size_t a,size_t b) {
            if (panel.reverse) std::swap(a,b);
            return panel.sort==Name ? _wcsicmp(Filename(panel.paths[a]).data(),Filename(panel.paths[b]).data())<0 :
                sizes[a]>sizes[b];
        });
    }
    panel.scroll=0;
    panel.focused=panel.anchor=SIZE_MAX;
}
bool Selected(const HistoryPanel& panel,size_t index) {
    return panel.bulk.contains(index);
}
void Toggle(HistoryPanel& panel,size_t index) {
    if (!panel.bulk.erase(index)) panel.bulk.insert(index);
}
void SelectPosition(HistoryPanel& panel,size_t pos,bool extend,bool additive,bool toggle) {
    if (extend && panel.anchor<panel.shown.size()) {
        if (!additive) panel.bulk.clear();
        const auto [first,last]=std::minmax(pos,panel.anchor);
        for (auto i=first;i<=last;++i) panel.bulk.insert(panel.shown[i]);
        panel.selecting=true;
    } else {
        panel.anchor=pos;
        if (toggle) Toggle(panel,panel.shown[pos]);
        else if (!additive) {
            panel.bulk.clear();
            if (panel.selecting) panel.bulk.insert(panel.shown[pos]);
        }
        if (toggle) panel.selecting=true;
    }
    panel.focused=pos;
}
bool AllSelected(const HistoryPanel& panel) {
    return !panel.shown.empty() && std::all_of(panel.shown.begin(),panel.shown.end(),
        [&](size_t index) { return Selected(panel,index); });
}
void ToggleAll(HistoryPanel& panel) {
    const auto clear=AllSelected(panel);
    for (const auto index : panel.shown) if (Selected(panel,index)==clear) Toggle(panel,index);
}
float ContentWidth(const HistoryPanel& panel,float width) { return panel.preview ? width-286 : width; }
float RowHeight(const HistoryPanel& panel) { return panel.list ? 62.f : CardHeight+Gap; }
int Columns(const HistoryPanel& panel,float w) {
    return panel.list ? 1 : std::max(1,int((ContentWidth(panel,w)-36+Gap)/(CardWidth+Gap)));
}
int MaxScroll(const HistoryPanel& panel,float w,float h) {
    const auto cols=Columns(panel,w), rows=(int(panel.shown.size())+cols-1)/cols;
    return std::max(0,int(rows*RowHeight(panel)+Top+Footer+12-h));
}
D2D1_RECT_F CardBox(const HistoryPanel& panel,float width,size_t index) {
    const auto cols=size_t(Columns(panel,width));
    const float x=21+float(index%cols)*(CardWidth+Gap);
    const float y=Top+float(index/cols)*RowHeight(panel)-panel.scroll;
    return {x,y,panel.list ? ContentWidth(panel,width)-30 : x+CardWidth,y+RowHeight(panel)-Gap};
}
std::pair<size_t,size_t> VisibleRows(const HistoryPanel& panel,float w,float h) {
    const auto columns=size_t(Columns(panel,w));
    const auto first=size_t(panel.scroll/RowHeight(panel))*columns;
    const auto rows=size_t(std::max(0.f,h-Footer-Top)/RowHeight(panel))+3;
    return {std::min(first,panel.shown.size()),std::min(first+rows*columns,panel.shown.size())};
}
int SearchWidth(int width) { return std::clamp(width-435,86,196); }
D2D1_RECT_F ListBox(float width,float height) { return {width-316,height-40,width-238,height-10}; }
D2D1_RECT_F PreviewBox(float width,float height) { return {width-230,height-40,width-139,height-10}; }
D2D1_RECT_F FilterBox(float width,int i) {
    float x=std::max(12.f,std::min((width-394)/2,width-676));
    for (int j=0;j<i;++j) x+=FilterWidths[j];
    return {x,12,x+FilterWidths[i]-5,46};
}
D2D1_RECT_F BulkBox(float width,int i) {
    const auto scale=std::min(1.f,(width-226)/552);
    float x=218;
    for (int j=0;j<i;++j) x+=(Commands[j].width+8)*scale;
    return {x,65,x+Commands[i].width*scale,95};
}
void QueueThumbnails(HistoryPanel& panel,float w,float h) {
    if (!panel.loader) return;
    const auto [first,last]=VisibleRows(panel,w,h);
    std::unordered_set<size_t> wanted;
    std::vector<ThumbJob> jobs;
    const auto add=[&](size_t pos) {
        const auto index=panel.shown[pos];
        if (wanted.insert(index).second && !panel.thumbs.contains(index))
            jobs.push_back({index,panel.paths[index]});
    };
    if (panel.preview && panel.focused<panel.shown.size()) add(panel.focused);
    for (auto pos=first;pos<last;++pos) add(pos);
    std::erase_if(panel.thumbs,[&](const auto& thumb) { return !wanted.contains(thumb.first); });
    std::reverse(jobs.begin(),jobs.end());
    panel.loader->Queue(std::move(jobs));
}

void DrawThumb(HistoryPanel& panel,size_t index,D2D1_RECT_F box) {
    auto& g=panel.graphics;
    const auto kind=FileKind(panel.paths[index]);
    const auto icon=kind==3 ? ui::Icon::Video : kind==4 ? ui::Icon::Gif :
        kind==2 ? ui::Icon::TaskView : ui::Icon::Photo;
    g.Round(box,7,ui::Field);
    const auto bitmap=panel.thumbs.find(index);
    if (bitmap!=panel.thumbs.end() && bitmap->second) {
        const auto size=bitmap->second->GetSize();
        const auto scale=std::min((box.right-box.left)/size.width,(box.bottom-box.top)/size.height);
        const auto x=(box.left+box.right-size.width*scale)/2, y=(box.top+box.bottom-size.height*scale)/2;
        g.draw->DrawBitmap(bitmap->second.Get(),{x,y,x+size.width*scale,y+size.height*scale});
    } else ui::Glyph(g,icon,box,24,ui::Muted);
}
Image HistoryPixels(HistoryPanel& panel,UINT width,UINT height,bool proof=false) {
    auto& g=panel.graphics;
    g.draw->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    const auto label=ui::Format(g,13), caption=ui::Format(g,11), center=ui::Format(g,12,true);
    const float w=float(width), h=float(height), bottom=h-Footer;
    return RenderPixels(g,panel.device.Get(),width,height,[&] {
        const auto canvas=D2D1::ColorF(0x1B1B1D), chrome=D2D1::ColorF(0x242426);
        g.draw->Clear(canvas);
        g.Fill({0,0,w,107},chrome);
        for (int i=0;i<int(std::size(Filters));++i) {
            const auto box=FilterBox(w,i);
            if (panel.filter==i) g.Round(box,8,ui::Accent);
            ui::Text(g,Filters[i],box,center.Get());
        }
        const auto searchLeft=w-75-SearchWidth(int(w));
        g.Round({searchLeft,13,w-30,44},10,ui::Field);
        ui::Glyph(g,ui::Icon::Search,{searchLeft+3,13,searchLeft+33,44},14,ui::Muted);
        if (proof) ui::Text(g,L"Search",{searchLeft+34,13,w-36,44},caption.Get(),ui::Muted);
        g.Round(SelectBox,7,ui::Primary);
        if (panel.selecting) {
            ui::Glyph(g,ui::Icon::Check,{32,67,55,93},14);
            ui::Text(g,L"Done",{60,67,99,93},label.Get());
            ui::Text(g,std::to_wstring(panel.bulk.size())+L" selected",{132,65,206,95},label.Get());
            g.Fill({205,67,206,93},ui::Hairline);
            for (int i=0;i<int(std::size(Commands));++i) {
                const auto box=BulkBox(w,i);
                const auto color=(i==SelectAll ? !panel.shown.empty() : !panel.bulk.empty()) ? ui::Ink : ui::Disabled;
                g.Round(box,8,ui::Raised);
                ui::Outline(g,box,8);
                ui::Glyph(g,Commands[i].icon,{box.left+8,box.top,box.left+28,box.bottom},15,color);
                ui::Text(g,i==SelectAll && AllSelected(panel) ? L"Clear selection" : Commands[i].label,
                    {box.left+31,box.top,box.right-2,box.bottom},label.Get(),color);
                if (i==ExportFiles && box.right-box.left>90)
                    ui::Glyph(g,ui::Icon::ChevronDown,{box.right-27,box.top,box.right-8,box.bottom},10,color);
            }
        } else {
            ui::Text(g,L"Select",SelectBox,center.Get());
            g.Round(OpenBox,8,ui::Raised);
            ui::Text(g,L"Open image\u2026",OpenBox,center.Get());
        }
        if (!panel.selecting || w>=990) {
            ui::Text(g,L"Sort by:",{w-220,65,w-167,95},caption.Get(),ui::Muted);
            g.Round({w-167,65,w-88,95},8,ui::Raised);
            ui::Outline(g,{w-167,65,w-88,95},8);
            ui::Text(g,SortLabels[panel.sort],{w-151,65,w-111,95},label.Get());
            ui::Glyph(g,ui::Icon::ChevronDown,{w-113,65,w-96,95},10,ui::Muted);
            g.Round({w-80,65,w-34,95},8,ui::Raised);
            if (panel.reverse) ui::Text(g,L"\u2191",{w-80,65,w-34,95},center.Get());
            else ui::Glyph(g,ui::Icon::SortDescending,{w-80,65,w-34,95});
        }
        const auto content=ContentWidth(panel,w);
        g.draw->PushAxisAlignedClip({0,107,content,bottom-3},D2D1_ANTIALIAS_MODE_ALIASED);
        if (panel.shown.empty()) {
            ui::Glyph(g,ui::Icon::Photo,{0,148,content,206},34,ui::Muted);
            ui::Text(g,panel.paths.empty() ? L"No captures yet" : L"No matching captures",
                {0,210,content,247},center.Get(),ui::Muted);
        }
        const auto [first,last]=VisibleRows(panel,w,h);
        for (size_t pos=first;pos<last;++pos) {
            const auto i=panel.shown[pos];
            const auto box=CardBox(panel,w,pos);
            const auto kind=FileKind(panel.paths[i]);
            const D2D1_RECT_F image=panel.list ?
                D2D1_RECT_F{box.left+1,box.top+1,box.left+74,box.bottom-1} :
                D2D1_RECT_F{box.left+1,box.top+1,box.right-1,box.top+165};
            DrawThumb(panel,i,image);
            if (kind==2 && !panel.list) {
                const D2D1_RECT_F badge{box.right-76,box.top+8,box.right-7,box.top+28};
                g.Round(badge,4,D2D1::ColorF(0x000000,.72f));
                ui::Text(g,L"SCROLLING",badge,center.Get());
            }
            const auto textX=box.left+(panel.list ? 91.f : 9.f);
            const auto textY=box.top+(panel.list ? 0.f : 169.f);
            ui::Text(g,proof ? L"Just now" : Filename(panel.paths[i]),
                {textX,textY,box.right-30,textY+23},label.Get());
            ui::Text(g,proof ? (kind==3 ? L"23 B \u00b7 MP4" : L"4.9 KB \u00b7 PNG") : Filters[kind],
                {textX,textY+20,box.right-30,box.bottom-3},caption.Get(),ui::Muted);
            const auto icon=kind==3 ? ui::Icon::Video : kind==4 ? ui::Icon::Gif :
                kind==2 ? ui::Icon::TaskView : ui::Icon::Photo;
            if (!proof) ui::Glyph(g,icon,{box.right-29,textY,box.right-4,textY+24},15,ui::Muted);
            const auto checked=Selected(panel,i);
            if (panel.selecting) {
                const D2D1_RECT_F mark{box.left+11,box.top+10,box.left+35,box.top+34};
                g.Round(mark,5,checked ? ui::Accent : D2D1::ColorF(0x000000,.4f));
                ui::Outline(g,mark,5,ui::Ink);
                if (checked) ui::Glyph(g,ui::Icon::Check,mark,14);
            }
            if (checked || pos==panel.focused) {
                ui::Outline(g,box,11,ui::Accent);
                if (checked) ui::Outline(g,{box.left+1,box.top+1,box.right-1,box.bottom-1},10,ui::Accent);
            }
        }
        const auto max=MaxScroll(panel,w,h);
        if (max) {
            const auto span=bottom-116, thumb=span*span/(span+max), y=109+(span-thumb)*panel.scroll/max;
            g.Round({content-19,y,content-15,y+thumb},2,ui::Hairline);
        }
        g.draw->PopAxisAlignedClip();
        if (panel.preview) {
            g.Fill({content,107,w,bottom},chrome);
            if (panel.focused<panel.shown.size()) {
                const auto index=panel.shown[panel.focused];
                const auto imageBottom=std::max(121.f,std::min(bottom-65,348.f));
                DrawThumb(panel,index,{content+10,120,w-10,imageBottom});
                ui::Text(g,Filename(panel.paths[index]),{content+10,imageBottom+4,w-10,imageBottom+28},center.Get());
                ui::Text(g,FileKind(panel.paths[index])>=3 ? L"Enter to open media" : L"Enter to edit image",
                    {content+10,imageBottom+28,w-10,imageBottom+52},center.Get(),ui::Muted);
            } else ui::Text(g,L"Select a capture",{content,126,w,164},center.Get(),ui::Muted);
        }
        g.Fill({0,bottom,w,h},chrome);
        ui::Text(g,std::to_wstring(panel.shown.size())+L" items",{16,bottom,80,h},caption.Get());
        if (panel.selecting && !panel.bulk.empty()) {
            g.Fill({77,bottom+17,78,h-17},ui::Hairline);
            ui::Text(g,std::to_wstring(panel.bulk.size())+L" selected",{93,bottom,190,h},caption.Get(),ui::Muted);
            if (proof) ui::Text(g,L"14.6 KB",{161,bottom,220,h},caption.Get(),ui::Muted);
        }
        if (!proof) {
            const auto list=ListBox(w,h), preview=PreviewBox(w,h);
            g.Round(list,8,ui::Raised);
            g.Round(preview,8,panel.preview ? ui::Accent : ui::Raised);
            ui::Text(g,panel.list ? L"Grid view" : L"List view",list,center.Get());
            ui::Text(g,L"Preview",preview,center.Get());
        }
        g.Round({w-131,h-40,w-34,h-10},8,ui::Raised);
        ui::Outline(g,{w-131,h-40,w-34,h-10},8);
        ui::Glyph(g,ui::Icon::Refresh,{w-125,h-40,w-92,h-10},15);
        ui::Text(g,L"Refresh",{w-93,h-40,w-35,h-10},label.Get());
    });
}
void AddRecent(std::vector<std::wstring>& paths, std::wstring path) {
    std::erase_if(paths, [&](const auto& old) { return _wcsicmp(old.c_str(), path.c_str()) == 0; });
    paths.insert(paths.begin(), std::move(path));
}
std::wstring HistoryDirectory() {
    wchar_t local[32768]{};
    auto length=GetEnvironmentVariableW(L"WINSHOT_X_LOCAL_ROOT",local,DWORD(std::size(local)));
    if (!length) length=GetEnvironmentVariableW(L"LOCALAPPDATA",local,DWORD(std::size(local)));
    return length && length < std::size(local) ? std::wstring(local)+L"\\WinShot" : std::wstring{};
}
std::vector<std::wstring> ReadHistory(const std::wstring& directory) {
    if (directory.empty()) return {};
    const auto path = directory+L"\\NativeHistory.txt";
    Handle file(CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_DELETE,nullptr,
        OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr));
    if (!file) return {};
    LARGE_INTEGER size{};
    if (!GetFileSizeEx(file.value,&size) || size.QuadPart < 2 || size.QuadPart > MAXDWORD ||
        size.QuadPart % sizeof(wchar_t)) return {};
    std::wstring text(size_t(size.QuadPart)/sizeof(wchar_t),L'\0');
    DWORD read{};
    if (!ReadFile(file.value,text.data(),DWORD(size.QuadPart),&read,nullptr) || read != size.QuadPart ||
        text.front() != L'\uFEFF') return {};
    std::vector<std::wstring> paths;
    for (size_t offset = 1; offset < text.size();) {
        const auto end = text.find(L'\n',offset);
        auto row = text.substr(offset,end == std::wstring::npos ? end : end-offset);
        if (!row.empty() && row.find(L'\0') == std::wstring::npos) paths.push_back(std::move(row));
        if (end == std::wstring::npos) break;
        offset = end+1;
    }
    return paths;
}
int Hex(wchar_t c) {
    if (c >= L'0' && c <= L'9') return c - L'0';
    if (c >= L'a' && c <= L'f') return c - L'a' + 10;
    if (c >= L'A' && c <= L'F') return c - L'A' + 10;
    return -1;
}

ULONGLONG HistoryNow() {
    FILETIME time{};
    GetSystemTimeAsFileTime(&time);
    return (ULONGLONG(time.dwHighDateTime)<<32)|time.dwLowDateTime;
}
void PruneHistory(std::vector<std::wstring>& paths,unsigned age,ULONGLONG now) {
    constexpr unsigned days[]{0,7,30,90};
    if (!age) return;
    const auto span=days[age]*864000000000ULL;
    if (now<span) return;
    std::erase_if(paths,[&](const auto& entry) {
        WIN32_FILE_ATTRIBUTE_DATA attrs{};
        if (!GetFileAttributesExW(entry.c_str(),GetFileExInfoStandard,&attrs)) return true;
        const auto modified=(ULONGLONG(attrs.ftLastWriteTime.dwHighDateTime)<<32)|attrs.ftLastWriteTime.dwLowDateTime;
        return modified<now-span;
    });
}
struct HistoryLock {
    Handle lock{CreateMutexW(nullptr,FALSE,L"Local\\WinShotX.Native.History")};
    HistoryLock() {
        if (!lock) Check(E_FAIL);
        const auto waited=WaitForSingleObject(lock.value,2000);
        if (waited!=WAIT_OBJECT_0 && waited!=WAIT_ABANDONED) Check(E_FAIL);
    }
    ~HistoryLock() { ReleaseMutex(lock.value); }
};
void WriteHistory(const std::wstring& directory,const std::vector<std::wstring>& paths) {
    std::wstring text=L"\uFEFF";
    for (const auto& entry : paths) { text+=entry; text+=L'\n'; }
    if (!CreateDirectoryW(directory.c_str(),nullptr) && GetLastError()!=ERROR_ALREADY_EXISTS)
        Check(HRESULT_FROM_WIN32(GetLastError()));
    WriteLocalFile((directory+L"\\NativeHistory.txt").c_str(),
        reinterpret_cast<const BYTE*>(text.data()),text.size()*sizeof(wchar_t));
}
void StoreHistory(const std::wstring& directory,const std::vector<std::wstring>& removed,std::wstring added={},
    unsigned age=0,ULONGLONG now=0) {
    if (directory.empty()) return;
    const HistoryLock lock;
    auto current=ReadHistory(directory);
    const auto previous=current;
    std::erase_if(current,[&](const auto& entry) {
        return std::any_of(removed.begin(),removed.end(),[&](const auto& path) {
            return !_wcsicmp(entry.c_str(),path.c_str());
        });
    });
    if (!added.empty()) AddRecent(current,std::move(added));
    PruneHistory(current,age,now);
    if (current!=previous) WriteHistory(directory,current);
}

std::wstring RenameCapture(const std::wstring& directory,const std::wstring& source,std::wstring stem) {
    while (!stem.empty() && (stem.back()==L'.' || stem.back()==L' ')) stem.pop_back();
    if (stem.empty() || stem.find_first_of(L"<>:\"/\\|?*")!=std::wstring::npos ||
        std::any_of(stem.begin(),stem.end(),[](wchar_t c) { return c<32; })) Check(E_INVALIDARG);
    const auto filename=Filename(source);
    const auto prefix=source.substr(0,source.size()-filename.size());
    const std::wstring extension=PathFindExtensionW(filename.data());
    const HistoryLock lock;
    auto records=ReadHistory(directory);
    const auto entry=std::find_if(records.begin(),records.end(),[&](const auto& path) {
        return !_wcsicmp(path.c_str(),source.c_str());
    });
    if (entry==records.end()) Check(E_FAIL);
    for (unsigned suffix=1;suffix<=10000;++suffix) {
        const auto target=prefix+stem+(suffix==1 ? L"" : L" ("+std::to_wstring(suffix)+L")")+extension;
        if (target==source) return source;
        if (!MoveFileExW(source.c_str(),target.c_str(),MOVEFILE_WRITE_THROUGH)) {
            const auto error=GetLastError();
            if (error==ERROR_ALREADY_EXISTS || error==ERROR_FILE_EXISTS) continue;
            Check(HRESULT_FROM_WIN32(error));
        }
        try {
            *entry=target;
            const auto renamedPosition=size_t(entry-records.begin());
            size_t position{};
            std::erase_if(records,[&](const auto& path) {
                return position++!=renamedPosition && !_wcsicmp(path.c_str(),target.c_str());
            });
            WriteHistory(directory,records);
        } catch (...) {
            MoveFileExW(target.c_str(),source.c_str(),MOVEFILE_WRITE_THROUGH);
            throw;
        }
        return target;
    }
    Check(HRESULT_FROM_WIN32(ERROR_FILE_EXISTS));
    return {};
}
bool CanRotateCapture(PCWSTR path) {
    const auto ext=PathFindExtensionW(path);
    return !_wcsicmp(ext,L".png") || !_wcsicmp(ext,L".jpg") || !_wcsicmp(ext,L".jpeg") ||
        !_wcsicmp(ext,L".bmp") || !_wcsicmp(ext,L".webp");
}
void RotateCapture(PCWSTR path) {
    const auto source=DecodeLocalImage(path);
    Image rotated{source.height,source.width,std::vector<std::uint8_t>(source.pixels.size())};
    for (UINT y=0;y<source.height;++y) for (UINT x=0;x<source.width;++x)
        std::copy_n(&source.pixels[(size_t(y)*source.width+x)*4],4,
            &rotated.pixels[(size_t(x)*rotated.width+source.height-1-y)*4]);
    const auto bytes=EncodeLocalImageLike(path,rotated);
    WriteLocalFile(path,bytes.data(),bytes.size());
}
INT_PTR CALLBACK RenameCaptureProc(HWND window,UINT message,WPARAM wp,LPARAM lp) {
    auto name=reinterpret_cast<std::wstring*>(GetWindowLongPtrW(window,DWLP_USER));
    if (message==WM_INITDIALOG) {
        name=reinterpret_cast<std::wstring*>(lp);
        SetWindowLongPtrW(window,DWLP_USER,lp);
        SetDlgItemTextW(window,IDC_HISTORY_NAME,name->c_str());
        SendDlgItemMessageW(window,IDC_HISTORY_NAME,EM_SETLIMITTEXT,220,0);
        SendDlgItemMessageW(window,IDC_HISTORY_NAME,EM_SETSEL,0,-1);
        return TRUE;
    }
    if (message==WM_COMMAND && LOWORD(wp)==IDOK && name) {
        wchar_t input[256]{};
        GetDlgItemTextW(window,IDC_HISTORY_NAME,input,int(std::size(input)));
        *name=input;
        EndDialog(window,IDOK);
        return TRUE;
    }
    if (message==WM_COMMAND && LOWORD(wp)==IDCANCEL) {
        EndDialog(window,IDCANCEL);
        return TRUE;
    }
    return FALSE;
}
enum ItemCommand : UINT { RestoreItem=1, CopyItem, EditItem, PinItem, RotateItem, RenameItem,
    PrintItem, ShareItem, OpenItem, OpenWithItem, RevealItem };
bool FilePresent(PCWSTR path) {
    const auto attrs=GetFileAttributesW(path);
    return attrs!=INVALID_FILE_ATTRIBUTES && !(attrs&FILE_ATTRIBUTE_DIRECTORY);
}
bool CanRunItem(ItemCommand command,PCWSTR path) {
    if (!FilePresent(path)) return false;
    if (command==PinItem || command==PrintItem) return FileKind(path)<3;
    if (command==RotateItem) return CanRotateCapture(path);
    return true;
}
void EditCapture(PCWSTR path) {
    if (!EditMediaFile(path,false)) OpenImageFile(path);
}
bool RunItem(HWND window,ItemCommand command,const std::wstring& path,std::shared_ptr<FileShare>& share) {
    if (!CanRunItem(command,path.c_str())) {
        MessageBoxW(window,L"This action is unavailable for the capture.",L"Capture History",MB_ICONINFORMATION);
        return false;
    }
    const auto file=path.c_str();
    switch (command) {
    case RestoreItem: RestoreLocalCapture(window,file); break;
    case CopyItem:
        if (FileKind(file)>=3) CopyFileList(window,{path});
        else CopyImage(window,DecodeLocalImage(file));
        break;
    case EditItem: EditCapture(file); break;
    case PinItem: Pin(DecodeLocalImage(file)); break;
    case RotateItem: RotateCapture(file); return true;
    case RenameItem: {
        std::wstring stem(Filename(path));
        stem.resize(size_t(PathFindExtensionW(stem.c_str())-stem.c_str()));
        if (DialogBoxParamW(GetModuleHandleW(nullptr),MAKEINTRESOURCEW(IDD_HISTORY_RENAME),window,
            RenameCaptureProc,reinterpret_cast<LPARAM>(&stem))==IDOK) {
            RenameCapture(HistoryDirectory(),path,std::move(stem));
            return true;
        }
        break;
    }
    case PrintItem: PrintLocalImage(window,DecodeLocalImage(file)); break;
    case ShareItem: ShareLocalFile(window,path,share); break;
    case OpenItem:
        if (INT_PTR(ShellExecuteW(window,L"open",file,nullptr,nullptr,SW_SHOWNORMAL))<=32) Check(E_FAIL);
        break;
    case OpenWithItem: OpenWithRegisteredApp(window,file); break;
    case RevealItem: RevealLocalFile(file); break;
    }
    return false;
}
constexpr PCWSTR ItemLabels[]{L"Restore to Quick Access",L"Copy",L"Edit",L"Pin to screen",
    L"Rotate right",L"Rename\u2026",L"Print\u2026",L"Share\u2026",L"Open",L"Open with\u2026",L"Show in folder"};

void Reload(HistoryPanel& panel, const std::wstring& path, unsigned age) {
    if (age) StoreHistory(path,{},L"",age,HistoryNow());
    panel.paths=ReadHistory(path);
    if (panel.loader) panel.loader->Reset();
    panel.thumbs.clear();
    panel.bulk.clear();
    FilterHistory(panel);
}
void Reload(HistoryPanel& panel) { Reload(panel,HistoryDirectory(),Settings().historyAge); }
void RunBulkAction(HWND window,HistoryPanel& panel,BulkAction action) {
    if (action==SelectAll) { ToggleAll(panel); return; }
    std::vector<std::wstring> paths;
    for (const auto& index : panel.bulk) paths.push_back(panel.paths[index]);
    if (paths.empty()) return;
    try {
        if (action==CopyFilesAction) CopyFileList(window,paths);
        else if (action==ExportFiles) {
            const auto menu=CreatePopupMenu();
            if (!menu) Check(E_FAIL);
            AppendMenuW(menu,MF_STRING,1,L"Export files to a folder...");
            RECT client{};
            GetClientRect(window,&client);
            const auto box=BulkBox(float(client.right),ExportFiles);
            POINT point{LONG(box.left),LONG(box.bottom)};
            ClientToScreen(window,&point);
            const auto exportFiles=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,point.x,point.y,0,window,nullptr);
            DestroyMenu(menu);
            if (!exportFiles) return;
            const auto folder=PickFolder(window,L"Export selected captures");
            if (folder.empty()) return;
            unsigned failed{};
            for (const auto& path : paths) {
                const auto target=folder+L"\\"+std::wstring(Filename(path));
                if (!CopyFileW(path.c_str(),target.c_str(),TRUE)) ++failed;
            }
            if (failed) MessageBoxW(window,L"Some files could not be exported. Existing files are kept.",
                L"Export captures",MB_ICONWARNING);
        } else if (action==PinFiles) {
            for (const auto& path : paths) if (CanRunItem(PinItem,path.c_str())) Pin(DecodeLocalImage(path.c_str()));
        } else if (action==DeleteFiles) {
            if (MessageBoxW(window,L"Move the selected captures to the Recycle Bin?",L"Delete captures",
                MB_YESNO|MB_ICONWARNING|MB_DEFBUTTON2)!=IDYES) return;
            if (panel.loader) panel.loader->FinishCurrent();
            std::wstring files;
            for (const auto& path : paths) { files+=path; files+=L'\0'; }
            SHFILEOPSTRUCTW operation{};
            operation.hwnd=window;
            operation.wFunc=FO_DELETE;
            operation.pFrom=files.c_str();
            operation.fFlags=FOF_ALLOWUNDO|FOF_WANTNUKEWARNING;
            const auto result=SHFileOperationW(&operation);
            std::erase_if(paths,[](const auto& path) {
                if (GetFileAttributesW(path.c_str())!=INVALID_FILE_ATTRIBUTES) return true;
                const auto error=GetLastError();
                return error!=ERROR_FILE_NOT_FOUND && error!=ERROR_PATH_NOT_FOUND;
            });
            if (!paths.empty()) StoreHistory(HistoryDirectory(),paths);
            Reload(panel);
            if (result || operation.fAnyOperationsAborted)
                MessageBoxW(window,L"Some files remain in History.",L"Delete captures",MB_ICONINFORMATION);
        }
    } catch (...) {
        MessageBoxW(window,L"WinShot could not complete the selected action.",L"Capture History",MB_ICONWARNING);
    }
}
RECT FitHistoryWindow(RECT bounds,RECT work) {
    const auto width=std::clamp(Width(bounds),std::min(720,Width(work)),Width(work));
    const auto height=std::clamp(Height(bounds),std::min(480,Height(work)),Height(work));
    const auto x=std::clamp(bounds.left,work.left,work.right-width);
    const auto y=std::clamp(bounds.top,work.top,work.bottom-height);
    return {x,y,x+width,y+height};
}
RECT PlaceHistoryWindow(RECT bounds) {
    MONITORINFO monitor{sizeof(monitor)};
    return GetMonitorInfoW(MonitorFromRect(&bounds,MONITOR_DEFAULTTONEAREST),&monitor) ?
        FitHistoryWindow(bounds,monitor.rcWork) : bounds;
}
struct HistoryPlacement { RECT bounds; DWORD list; };
void SaveHistoryWindow(HWND window,bool list) {
    HistoryPlacement placement{{},DWORD(list)};
    if (IsZoomed(window) || IsIconic(window) || !GetWindowRect(window,&placement.bounds)) return;
    try {
        const auto directory=HistoryDirectory();
        if (directory.empty()) return;
        CreateDirectoryW(directory.c_str(),nullptr);
        WriteLocalFile((directory+L"\\NativeHistoryWindow.bin").c_str(),
            reinterpret_cast<const BYTE*>(&placement),sizeof(placement));
    } catch (...) {}
}
LRESULT CALLBACK HistoryProc(HWND window,UINT message,WPARAM wp,LPARAM lp) {
    const auto panel=reinterpret_cast<HistoryPanel*>(GetWindowLongPtrW(window,GWLP_USERDATA));
    if (!panel) return DefWindowProcW(window,message,wp,lp);
    if (message==WM_TIMER && wp==ShareTimeout) { CheckShare(window,panel->share); return 0; }
    RECT client{};
    GetClientRect(window,&client);
    const float w=float(client.right), h=float(client.bottom);
    const auto redraw=[&] {
        panel->scroll=std::clamp(panel->scroll,0,MaxScroll(*panel,w,h));
        QueueThumbnails(*panel,w,h);
        InvalidateRect(window,nullptr,FALSE);
    };
    const auto run=[&](ItemCommand command) {
        if (panel->focused>=panel->shown.size()) return;
        const auto position=panel->focused;
        try {
            if (command==RotateItem || command==RenameItem) panel->loader->FinishCurrent();
            if (RunItem(window,command,panel->paths[panel->shown[position]],panel->share)) {
                Reload(*panel);
                if (position<panel->shown.size()) panel->focused=panel->anchor=position;
            }
        } catch (...) {
            MessageBoxW(window,L"WinShot could not complete this action.",L"Capture History",MB_ICONWARNING);
        }
    };
    const auto hit=[&](POINT point) {
        if (point.y<107 || point.y>=h-Footer || point.x>=ContentWidth(*panel,w)) return SIZE_MAX;
        const auto [first,last]=VisibleRows(*panel,w,h);
        for (auto i=first;i<last;++i)
            if (ui::Contains(CardBox(*panel,w,i),{float(point.x),float(point.y)})) return i;
        return SIZE_MAX;
    };
    try {
    switch (message) {
    case ThumbnailReady:
        for (auto& result : panel->loader->Take()) {
            ComPtr<ID2D1Bitmap1> bitmap;
            if (!result.pixels.pixels.empty()) bitmap=ImageBitmap(panel->graphics,result.pixels);
            panel->thumbs.insert_or_assign(result.index,std::move(bitmap));
        }
        redraw(); return 0;
    case WM_CTLCOLOREDIT: return reinterpret_cast<LRESULT>(ui::DarkBrush(reinterpret_cast<HDC>(wp),true));
    case WM_SIZE:
        MoveWindow(panel->search,client.right-40-SearchWidth(client.right),19,SearchWidth(client.right),19,TRUE);
        redraw(); return 0;
    case WM_DISPLAYCHANGE: {
        RECT bounds{};
        if (!IsZoomed(window) && !IsIconic(window) && GetWindowRect(window,&bounds)) {
            bounds=PlaceHistoryWindow(bounds);
            SetWindowPos(window,nullptr,bounds.left,bounds.top,Width(bounds),Height(bounds),SWP_NOZORDER|SWP_NOACTIVATE);
        }
        return 0;
    }
    case WM_EXITSIZEMOVE: SaveHistoryWindow(window,panel->list); return 0;
    case WM_DESTROY: SaveHistoryWindow(window,panel->list); return 0;
    case WM_GETMINMAXINFO: {
        MONITORINFO monitor{sizeof(monitor)};
        if (GetMonitorInfoW(MonitorFromWindow(window,MONITOR_DEFAULTTONEAREST),&monitor))
            reinterpret_cast<MINMAXINFO*>(lp)->ptMinTrackSize={std::min(720,Width(monitor.rcWork)),
                std::min(480,Height(monitor.rcWork))};
        return 0;
    }
    case WM_COMMAND:
        if (LOWORD(wp)==HistorySearch && HIWORD(wp)==EN_CHANGE) { FilterHistory(*panel); redraw(); }
        if (LOWORD(wp)==IDOK) run(EditItem);
        if (LOWORD(wp)==IDCANCEL) SendMessageW(window,WM_KEYDOWN,VK_ESCAPE,0);
        return 0;
    case WM_MOUSEWHEEL:
        panel->scroll-=GET_WHEEL_DELTA_WPARAM(wp);
        redraw(); return 0;
    case WM_KEYDOWN: {
        const bool control=GetKeyState(VK_CONTROL)<0, shift=GetKeyState(VK_SHIFT)<0 ||
            GetKeyState(VK_LSHIFT)<0 || GetKeyState(VK_RSHIFT)<0;
        if (wp==VK_ESCAPE && panel->selecting) { panel->selecting=false; panel->bulk.clear(); }
        else if (wp==VK_ESCAPE) { DestroyWindow(window); return 0; }
        else if (wp==VK_RETURN) run(EditItem);
        else if (wp==VK_F2) run(RenameItem);
        else if (wp=='F' && control) SetFocus(panel->search);
        else if (wp=='C' && control) {
            if (panel->selecting) RunBulkAction(window,*panel,CopyFilesAction);
            else run(CopyItem);
        } else if (wp=='A' && control) { panel->selecting=true; ToggleAll(*panel); }
        else if (wp==VK_DELETE && panel->selecting) RunBulkAction(window,*panel,DeleteFiles);
        else if (wp==VK_SPACE && panel->focused<panel->shown.size()) {
            if (panel->selecting || control) SelectPosition(*panel,panel->focused,false,true,true);
            else panel->preview=!panel->preview;
        } else if (wp>=VK_LEFT && wp<=VK_DOWN && !panel->shown.empty()) {
            const int columns=Columns(*panel,w);
            const int steps[]{-1,-columns,1,columns};
            const int next=panel->focused==SIZE_MAX ? 0 : int(panel->focused)+steps[wp-VK_LEFT];
            const auto selected=size_t(std::clamp(next,0,int(panel->shown.size()-1)));
            SelectPosition(*panel,selected,shift,control,false);
            const auto box=CardBox(*panel,w,selected);
            if (box.top<Top) panel->scroll-=int(Top-box.top);
            if (box.bottom>h-Footer) panel->scroll+=int(box.bottom-h+Footer);
        }
        redraw(); return 0;
    }
    case WM_LBUTTONDBLCLK:
        if (!panel->selecting && hit({GET_X_LPARAM(lp),GET_Y_LPARAM(lp)})==panel->focused &&
            panel->focused<panel->shown.size()) run(EditItem);
        return 0;
    case WM_CONTEXTMENU: {
        POINT screen{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
        if (screen.x==-1 && screen.y==-1) {
            if (panel->focused>=panel->shown.size()) return 0;
            const auto box=CardBox(*panel,w,panel->focused);
            screen={LONG(box.left),LONG(box.top)};
            ClientToScreen(window,&screen);
        } else {
            auto pt=screen;
            ScreenToClient(window,&pt);
            const auto pos=hit(pt);
            if (pos==SIZE_MAX) return 0;
            if (!Selected(*panel,panel->shown[pos])) SelectPosition(*panel,pos,false,false,false);
            else panel->focused=pos;
        }
        redraw();
        const auto menu=CreatePopupMenu();
        if (!menu) return 0;
        const auto& path=panel->paths[panel->shown[panel->focused]];
        for (UINT i=0;i<std::size(ItemLabels);++i)
            AppendMenuW(menu,MF_STRING|(CanRunItem(ItemCommand(i+1),path.c_str()) ? 0 : MF_GRAYED),i+1,ItemLabels[i]);
        const auto chosen=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,screen.x,screen.y,0,window,nullptr);
        DestroyMenu(menu);
        if (chosen) run(ItemCommand(chosen));
        redraw(); return 0;
    }
    case WM_LBUTTONUP: {
        const POINT click{GET_X_LPARAM(lp),GET_Y_LPARAM(lp)};
        const D2D1_POINT_2F point{float(click.x),float(click.y)};
        SetFocus(window);
        for (int i=0;i<int(std::size(Filters));++i) if (ui::Contains(FilterBox(w,i),point)) {
            panel->filter=i; FilterHistory(*panel); redraw(); return 0;
        }
        if (ui::Contains(SelectBox,point)) { panel->selecting=!panel->selecting; panel->bulk.clear(); }
        else if (!panel->selecting && ui::Contains(OpenBox,point)) {
            panel->choice=INT_PTR(panel->paths.size()); DestroyWindow(window); return 0;
        } else if ((!panel->selecting || w>=990) && ui::Contains({w-167,65,w-88,95},point)) {
            if (const auto menu=CreatePopupMenu()) {
                for (UINT i=0;i<std::size(SortLabels);++i)
                    AppendMenuW(menu,MF_STRING|(i==panel->sort ? MF_CHECKED : 0),i+1,SortLabels[i]);
                POINT corner{LONG(w-167),95};
                ClientToScreen(window,&corner);
                const auto chosen=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_NONOTIFY,corner.x,corner.y,0,window,nullptr);
                DestroyMenu(menu);
                if (chosen) { panel->sort=HistorySort(chosen-1); FilterHistory(*panel); }
            }
        } else if ((!panel->selecting || w>=990) && ui::Contains({w-80,65,w-34,95},point)) {
            panel->reverse=!panel->reverse; FilterHistory(*panel);
        } else if (ui::Contains(ListBox(w,h),point)) { panel->list=!panel->list; panel->scroll=0; }
        else if (ui::Contains(PreviewBox(w,h),point)) { panel->preview=!panel->preview; panel->scroll=0; }
        else if (ui::Contains({w-131,h-40,w-34,h-10},point)) Reload(*panel);
        else if (panel->selecting && point.y>=65 && point.y<95) {
            for (int i=0;i<int(std::size(Commands));++i)
                if (ui::Contains(BulkBox(w,i),point)) RunBulkAction(window,*panel,BulkAction(i));
        } else if (const auto pos=hit(click); pos!=SIZE_MAX) {
            const bool extend=(wp&MK_SHIFT)!=0, control=(wp&MK_CONTROL)!=0;
            SelectPosition(*panel,pos,extend,control,control || (panel->selecting && !extend));
        }
        redraw(); return 0;
    }
    case WM_PAINT: {
        PAINTSTRUCT paint{};
        const auto dc=BeginPaint(window,&paint);
        try { if (w>=320 && h>=240) ui::Blit(dc,HistoryPixels(*panel,UINT(w),UINT(h)),client); }
        catch (...) { FillRect(dc,&client,ui::DarkBrush(dc)); }
        EndPaint(window,&paint);
        return 0;
    }
    }
    } catch (...) {}
    return DefWindowProcW(window,message,wp,lp);
}
}

namespace {
Image DecodeBitmap(IWICImagingFactory* factory,IWICBitmapSource* frame);
Image DecodeThumbnail(PCWSTR path,int kind,UINT width,UINT height) {
    ComPtr<IWICImagingFactory> factory;
    Check(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&factory)));
    ComPtr<IWICBitmapSource> source;
    Image video;
    if (kind==3) {
        video=VideoFrame(path,0);
        if (video.pixels.empty() || video.pixels.size()>MAXDWORD) Check(E_FAIL);
        ComPtr<IWICBitmap> bitmap;
        Check(factory->CreateBitmapFromMemory(video.width,video.height,GUID_WICPixelFormat32bppBGRA,
            video.width*4,DWORD(video.pixels.size()),video.pixels.data(),&bitmap));
        source=bitmap.Get();
    } else {
        ComPtr<IWICBitmapDecoder> decoder;
        ComPtr<IWICBitmapFrameDecode> frame;
        Check(factory->CreateDecoderFromFilename(path,nullptr,GENERIC_READ,WICDecodeMetadataCacheOnDemand,&decoder));
        Check(decoder->GetFrame(0,&frame));
        source=frame.Get();
    }
    UINT w{},h{};
    Check(source->GetSize(&w,&h));
    if (!w || !h) Check(E_INVALIDARG);
    const auto ratio=std::min({1.,double(width)/w,double(height)/h});
    const auto tw=std::max(1u,UINT(w*ratio)), th=std::max(1u,UINT(h*ratio));
    ComPtr<IWICBitmapScaler> scale;
    Check(factory->CreateBitmapScaler(&scale));
    Check(scale->Initialize(source.Get(),tw,th,WICBitmapInterpolationModeFant));
    return DecodeBitmap(factory.Get(),scale.Get());
}
Image DecodeBitmap(IWICImagingFactory* factory,IWICBitmapSource* frame) {
    ComPtr<IWICFormatConverter> converter;
    Image result;
    Check(frame->GetSize(&result.width, &result.height));
    if (!result.width || !result.height || result.width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        result.height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || uint64_t(result.width) * result.height > 67108864)
        Check(E_INVALIDARG);
    Check(factory->CreateFormatConverter(&converter));
    Check(converter->Initialize(frame, GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone,
        nullptr, 0, WICBitmapPaletteTypeCustom));
    result.pixels.resize(size_t(result.width) * result.height * 4);
    Check(converter->CopyPixels(nullptr, result.width * 4, static_cast<UINT>(result.pixels.size()), result.pixels.data()));
    return result;
}

}
Image DecodeLocalImage(const wchar_t* path) {
    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    Check(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&factory)));
    Check(factory->CreateDecoderFromFilename(path,nullptr,GENERIC_READ,WICDecodeMetadataCacheOnDemand,&decoder));
    Check(decoder->GetFrame(0,&frame));
    return DecodeBitmap(factory.Get(),frame.Get());
}
std::wstring ReadClipboardText(HWND owner) {
    if (!OpenClipboard(owner)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Clipboard { ~Clipboard() { CloseClipboard(); } } clipboard;
    const auto data=GetClipboardData(CF_UNICODETEXT);
    if (!data) return {};
    const auto chars=GlobalSize(data)/sizeof(wchar_t);
    const auto text=static_cast<PCWSTR>(GlobalLock(data));
    if (!text) return {};
    struct Lock { HANDLE value; ~Lock() { GlobalUnlock(value); } } lock{data};
    const auto end=std::find(text,text+chars,L'\0');
    if (end==text+chars || end-text>65536) return {};
    return {text,end};
}
Image ReadClipboardImage(HWND owner) {
    if (!OpenClipboard(owner)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Clipboard { ~Clipboard() { CloseClipboard(); } } clipboard;
    const auto png=GetClipboardData(RegisterClipboardFormatW(L"PNG"));
    const auto bitmap=static_cast<HBITMAP>(GetClipboardData(CF_BITMAP));
    if (!png && !bitmap) return {};
    ComPtr<IWICImagingFactory> factory;
    Check(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&factory)));
    if (png && GlobalSize(png)<=256*1024*1024) {
        const auto bytes=static_cast<BYTE*>(GlobalLock(png));
        if (bytes) {
            struct Lock { HANDLE value; ~Lock() { GlobalUnlock(value); } } lock{png};
            ComPtr<IWICStream> stream;
            ComPtr<IWICBitmapDecoder> decoder;
            ComPtr<IWICBitmapFrameDecode> frame;
            if (SUCCEEDED(factory->CreateStream(&stream)) &&
                SUCCEEDED(stream->InitializeFromMemory(bytes,DWORD(GlobalSize(png)))) &&
                SUCCEEDED(factory->CreateDecoderFromStream(stream.Get(),nullptr,WICDecodeMetadataCacheOnDemand,&decoder)) &&
                SUCCEEDED(decoder->GetFrame(0,&frame))) return DecodeBitmap(factory.Get(),frame.Get());
        }
    }
    if (!bitmap) return {};
    ComPtr<IWICBitmap> source;
    Check(factory->CreateBitmapFromHBITMAP(bitmap,nullptr,WICBitmapIgnoreAlpha,&source));
    return DecodeBitmap(factory.Get(),source.Get());
}

std::wstring PickLocalFile(HWND owner, const wchar_t* filter) {
    std::wstring path(32768, L'\0');
    OPENFILENAMEW dialog{sizeof(dialog)};
    dialog.hwndOwner = owner;
    dialog.lpstrFilter = filter;
    dialog.lpstrFile = path.data();
    dialog.nMaxFile = static_cast<DWORD>(path.size());
    dialog.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR;
    if (!GetOpenFileNameW(&dialog)) return {};
    path.resize(wcslen(path.c_str()));
    return path;
}

std::wstring ParseEditUri(std::wstring_view uri) {
    constexpr std::wstring_view prefix = L"winshot://edit?file=";
    if (uri.size() < prefix.size() || _wcsnicmp(uri.data(), prefix.data(), prefix.size()) != 0) return {};
    uri.remove_prefix(prefix.size());
    std::string utf8;
    for (size_t i = 0; i < uri.size(); ++i) {
        const auto c = uri[i];
        if (c == L'%') {
            if (i + 2 >= uri.size()) Check(E_INVALIDARG);
            const auto high = Hex(uri[i + 1]), low = Hex(uri[i + 2]);
            if (high < 0 || low < 0) Check(E_INVALIDARG);
            utf8.push_back(static_cast<char>(high * 16 + low));
            i += 2;
        } else {
            if (c < 32 || c >= 127 || c == L'&' || c == L'#' || c == L'?') Check(E_INVALIDARG);
            utf8.push_back(static_cast<char>(c));
        }
    }
    if (utf8.empty() || utf8.size() > 32767) Check(E_INVALIDARG);
    const auto length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), int(utf8.size()), nullptr, 0);
    if (length < 4) Check(E_INVALIDARG);
    std::wstring path(length, L'\0');
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), int(utf8.size()), path.data(), length))
        Check(E_INVALIDARG);
    std::replace(path.begin(), path.end(), L'/', L'\\');
    const auto drive = path[0];
    if (!((drive >= L'A' && drive <= L'Z') || (drive >= L'a' && drive <= L'z')) || path[1] != L':' || path[2] != L'\\')
        Check(E_INVALIDARG);
    for (const auto c : std::wstring_view(path).substr(3))
        if (c < 32 || std::wstring_view(L"<>:\"|?*").find(c) != std::wstring_view::npos) Check(E_INVALIDARG);
    return path;
}

void CopyFileList(HWND owner,const std::vector<std::wstring>& paths) {
    if (paths.empty()) return;
    size_t bytes=sizeof(DROPFILES)+sizeof(wchar_t);
    for (const auto& path : paths) bytes+=(path.size()+1)*sizeof(wchar_t);
    const auto memory=GlobalAlloc(GMEM_MOVEABLE|GMEM_ZEROINIT,bytes);
    if (!memory) Check(E_OUTOFMEMORY);
    auto header=static_cast<DROPFILES*>(GlobalLock(memory));
    if (!header) { GlobalFree(memory); Check(E_OUTOFMEMORY); }
    header->pFiles=sizeof(DROPFILES);
    header->fWide=TRUE;
    auto next=reinterpret_cast<wchar_t*>(header+1);
    for (const auto& path : paths) next=std::copy_n(path.c_str(),path.size()+1,next);
    GlobalUnlock(memory);
    if (!OpenClipboard(owner)) { GlobalFree(memory); Check(E_FAIL); }
    const bool copied=EmptyClipboard() && SetClipboardData(CF_HDROP,memory);
    CloseClipboard();
    if (!copied) { GlobalFree(memory); Check(E_FAIL); }
}
static void RememberFile(const NativeSettings& settings,const std::wstring& directory,std::wstring path,ULONGLONG now) {
    if (!settings.historyEnabled || path.find_first_of(L"\r\n")!=std::wstring::npos) return;
    StoreHistory(directory,{},std::move(path),settings.historyAge,now);
}
void RememberSavedCapture(const NativeSettings& settings,const std::wstring& path) {
    if (settings.historyEnabled) RememberFile(settings,HistoryDirectory(),path,HistoryNow());
}
void RememberLocalFile(std::wstring path) {
    try { RememberFile(Settings(),HistoryDirectory(),std::move(path),HistoryNow()); } catch (...) {}
}
void TestHistorySettings(PCWSTR base,unsigned control) {
    const std::wstring dir=std::wstring(base)+L".history";
    if (!CreateDirectoryW(dir.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    const auto ini=dir+L"\\settings.ini", recent=dir+L"\\new.png", expired=dir+L"\\old.mp4",
        other=dir+L"\\other.png", index=dir+L"\\NativeHistory.txt";
    struct Cleanup {
        const std::wstring &dir,&ini,&recent,&expired,&other,&index;
        ~Cleanup() {
            for (const auto* file : {&ini,&recent,&expired,&other,&index}) DeleteFileW(file->c_str());
            RemoveDirectoryW(dir.c_str());
        }
    } cleanup{dir,ini,recent,expired,other,index};
    const BYTE payload=73;
    for (const auto* path : {&recent,&expired,&other}) WriteLocalFile(path->c_str(),&payload,1);
    auto settings=DefaultSettings();
    const auto now=HistoryNow();
    RememberFile(settings,dir,expired,now);
    RememberFile(settings,dir,recent,now);
    if (ReadHistory(dir)!=std::vector{recent,expired}) Check(E_FAIL);
    if (control==44 || control==2) {
        settings.historyEnabled=0;
        WriteSettingsFile(ini,settings);
        const auto reopened=ReadSettingsFile(ini);
        RememberFile(reopened,dir,other,now);
        if (reopened.historyEnabled || ReadHistory(dir)!=std::vector{recent,expired}) Check(E_FAIL);
    }
    if (control==45 || control==2) {
        settings.historyEnabled=1;
        settings.historyAge=1;
        const auto old=now-8*864000000000ULL;
        const FILETIME stamp{DWORD(old),DWORD(old>>32)};
        {
            Handle file(CreateFileW(expired.c_str(),FILE_WRITE_ATTRIBUTES,0,nullptr,OPEN_EXISTING,0,nullptr));
            if (!file || !SetFileTime(file.value,nullptr,nullptr,&stamp)) Check(E_FAIL);
        }
        WriteSettingsFile(ini,settings);
        const auto reopened=ReadSettingsFile(ini);
        RememberFile(reopened,dir,recent,now);
        if (reopened.historyAge!=1 || ReadHistory(dir)!=std::vector{recent} ||
            GetFileAttributesW(other.c_str())==INVALID_FILE_ATTRIBUTES ||
            GetFileAttributesW(expired.c_str())==INVALID_FILE_ATTRIBUTES) Check(E_FAIL);
    }
}
std::vector<std::wstring> RecentCaptureFiles(size_t limit) {
    auto paths=ReadHistory(HistoryDirectory());
    if (paths.size()>limit) paths.resize(limit);
    return paths;
}
bool RecentCapturePresent(PCWSTR path) { return FilePresent(path); }
bool RecentCaptureCanPin(PCWSTR path) { return CanRunItem(PinItem,path); }
HBITMAP RecentCaptureThumbnail(PCWSTR path) {
    try {
        if (!FilePresent(path)) return nullptr;
        ComPtr<IShellItemImageFactory> item;
        Check(SHCreateItemFromParsingName(path,nullptr,IID_PPV_ARGS(&item)));
        HBITMAP result{};
        if (SUCCEEDED(item->GetImage({22,22},SIIGBF_INCACHEONLY|SIIGBF_THUMBNAILONLY,&result))) return result;
        const auto kind=FileKind(path);
        if (kind==3) {
            item->GetImage({22,22},SIIGBF_ICONONLY,&result);
            return result;
        }
        const auto pixels=DecodeThumbnail(path,kind,22,22);
        BITMAPINFO info{};
        info.bmiHeader={sizeof(BITMAPINFOHEADER),LONG(pixels.width),-LONG(pixels.height),1,32,BI_RGB,0,0,0,0,0};
        void* destination{};
        result=CreateDIBSection(nullptr,&info,DIB_RGB_COLORS,&destination,nullptr,0);
        if (result) std::copy(pixels.pixels.begin(),pixels.pixels.end(),static_cast<BYTE*>(destination));
        return result;
    } catch (...) { return nullptr; }
}
void OpenRecentCapture(HWND owner,PCWSTR path,unsigned action) {
    std::shared_ptr<FileShare> share;
    constexpr ItemCommand map[]{RestoreItem,EditItem,CopyItem,PinItem,RevealItem};
    if (action<std::size(map)) RunItem(owner,map[action],path,share);
}

void ShowHistory(HWND owner) {
    HistoryPanel panel{};
    panel.device=ui::SurfaceDevice(panel.graphics);
    const auto instance=GetModuleHandleW(nullptr);
    constexpr auto className=L"WinShotX.Native.History";
    const WNDCLASSW cls{CS_DBLCLKS,HistoryProc,0,0,instance,nullptr,LoadCursorW(nullptr,IDC_ARROW),nullptr,nullptr,className};
    if (!RegisterClassW(&cls) && GetLastError()!=ERROR_CLASS_ALREADY_EXISTS) Check(HRESULT_FROM_WIN32(GetLastError()));
    MONITORINFO monitor{sizeof(monitor)};
    GetMonitorInfoW(MonitorFromWindow(owner,MONITOR_DEFAULTTOPRIMARY),&monitor);
    RECT bounds{monitor.rcWork.left+50,monitor.rcWork.top+50,monitor.rcWork.left+1250,monitor.rcWork.top+810};
    const auto placement=HistoryDirectory()+L"\\NativeHistoryWindow.bin";
    Handle saved(CreateFileW(placement.c_str(),GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_DELETE,nullptr,
        OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr));
    HistoryPlacement previous{};
    DWORD read{};
    if (saved && ReadFile(saved.value,&previous,sizeof(previous),&read,nullptr) &&
        (read==sizeof(previous) || read==sizeof(previous.bounds)) &&
        previous.bounds.right>previous.bounds.left && previous.bounds.bottom>previous.bounds.top) {
        bounds=previous.bounds;
        panel.list=previous.list!=0;
    }
    bounds=PlaceHistoryWindow(bounds);
    const auto window=CreateWindowExW(WS_EX_CONTROLPARENT,className,L"WinShot X History",
        WS_OVERLAPPEDWINDOW|WS_CLIPCHILDREN,bounds.left,bounds.top,Width(bounds),Height(bounds),owner,nullptr,instance,nullptr);
    if (!window) Check(HRESULT_FROM_WIN32(GetLastError()));
    SetAppWindowIcons(window);
    struct Dialog {
        HWND window,owner;
        bool restore{};
        ~Dialog() { if (IsWindow(window)) DestroyWindow(window); if (restore) EnableWindow(owner,TRUE); }
    } dialog{window,owner,IsWindowEnabled(owner)!=FALSE};
    ui::DarkTitle(window);
    RECT client{};
    GetClientRect(window,&client);
    panel.search=CreateWindowExW(0,L"EDIT",L"",WS_CHILD|WS_VISIBLE|WS_TABSTOP|ES_AUTOHSCROLL,
        client.right-40-SearchWidth(client.right),19,SearchWidth(client.right),19,window,reinterpret_cast<HMENU>(UINT_PTR(HistorySearch)),instance,nullptr);
    if (!panel.search) Check(HRESULT_FROM_WIN32(GetLastError()));
    SendMessageW(panel.search,WM_SETFONT,reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)),TRUE);
    Reload(panel);
    panel.loader=std::make_unique<ThumbnailLoader>(window);
    QueueThumbnails(panel,float(client.right),float(client.bottom));
    SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(&panel));
    if (dialog.restore) EnableWindow(owner,FALSE);
    ShowWindow(window,SW_SHOW);
    SetFocus(window);
    MSG message{};
    while (IsWindow(window)) {
        const auto result=GetMessageW(&message,nullptr,0,0);
        if (result<=0) { if (!result) PostQuitMessage(int(message.wParam)); break; }
        if (message.hwnd==panel.search && message.message==WM_KEYDOWN) {
            if (message.wParam==VK_TAB) { SetFocus(window); continue; }
            if (message.wParam=='A' && GetKeyState(VK_CONTROL)<0) {
                SendMessageW(panel.search,EM_SETSEL,0,-1);
                continue;
            }
        }
        const auto historyKey=message.hwnd==window && message.message==WM_KEYDOWN && message.wParam!=VK_TAB;
        if (historyKey || !IsDialogMessageW(window,&message)) { TranslateMessage(&message); DispatchMessageW(&message); }
    }
    if (dialog.restore) { EnableWindow(owner,TRUE); dialog.restore=false; }
    panel.loader.reset();
    if (panel.choice<0) return;
    auto path=size_t(panel.choice)==panel.paths.size() ?
        PickLocalFile(owner,L"Images, projects and video\0*.winshot;*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.tif;*.tiff;*.webp;*.mp4;*.mov;*.m4v\0\0") :
        panel.paths.at(panel.choice);
    if (!path.empty()) {
        EditCapture(path.c_str());
        RememberLocalFile(std::move(path));
    }
}
Image HistoryVisual(ID3D11Device* device) {
    HistoryPanel panel{};
    panel.device=device;
    panel.graphics.Open(device);
    panel.graphics.Text();
    auto& g=panel.graphics;
    constexpr uint32_t colors[]{0x1959A8,0x222831,0x10768A,0x584381,0xA6503C,0x297453};
    for (int i=0;i<12;++i) {
        panel.paths.push_back(i==6 ? L"Recording.mp4" : (i==3 || i==8 ? L"scrolling " : L"Capture ")+
            std::to_wstring(i+1)+L".png");
        const auto pixels=RenderPixels(g,device,260,164,[&] {
            g.draw->Clear(D2D1::ColorF(i==6 ? 0x1B1B1D : colors[i%std::size(colors)]));
            g.brush->SetColor(ui::Ink);
            if (i==6) ui::Glyph(g,ui::Icon::Play,{0,0,260,164},68,ui::Muted);
            else {
                g.draw->DrawRectangle({38,30,224,133},g.brush.Get(),7);
                g.draw->DrawLine({51,118},{205,45},g.brush.Get(),7);
            }
        });
        panel.thumbs.emplace(size_t(i),ImageBitmap(g,pixels));
    }
    FilterHistory(panel);
    panel.selecting=true;
    panel.bulk={0,1,2};
    return HistoryPixels(panel,1200,760,true);
}
void TestHistoryBulkSelection() {
    HistoryPanel panel{};
    panel.paths={L"one.png",L"two.mp4",L"three.png"};
    FilterHistory(panel);
    Toggle(panel,1);
    panel.filter=1;
    panel.reverse=true;
    FilterHistory(panel);
    ToggleAll(panel);
    if (!AllSelected(panel) || panel.bulk.size()!=3) Check(E_FAIL);
    ToggleAll(panel);
    if (AllSelected(panel) || panel.bulk!=std::unordered_set<size_t>{1}) Check(E_FAIL);
}

void TestImageFiles(const wchar_t* base) {
    const auto path = std::wstring(base) + L".wic-fixture.png";
    struct Cleanup { const wchar_t* path; ~Cleanup() { DeleteFileW(path); } } cleanup{path.c_str()};
    Image pixels{2, 1, {0, 0, 255, 255, 27, 40, 80, 255}};
    const auto png = EncodePng(pixels);
    {
        Handle file(CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr));
        DWORD written{};
        if (!file || !WriteFile(file.value, png.data(), static_cast<DWORD>(png.size()), &written, nullptr) ||
            written != png.size()) Check(E_FAIL);
    }
    const auto decoded = DecodeLocalImage(path.c_str());
    if (decoded.width != 2 || decoded.height != 1 || decoded.pixels != pixels.pixels) Check(E_FAIL);
}

void TestEditRoute() {
    if (ParseAction(L"WINSHOT://history/") != Action::History ||
        ParseEditUri(L"winshot://edit?file=C%3A%5Cmy%20images%5Ccaf%C3%A9.png") != L"C:\\my images\\caf\u00e9.png" ||
        !ParseEditUri(L"winshot://region").empty()) Check(E_FAIL);
    for (const auto invalid : {L"C:/a%00.png", L"//server/a.png", L"C:/bad%ZZ", L"C:/a.png&x=1"}) {
        try { ParseEditUri(std::wstring(L"winshot://edit?file=") + invalid); }
        catch (HRESULT hr) { if (hr == E_INVALIDARG) continue; throw; }
        Check(E_FAIL);
    }
}

void TestHistorySort(PCWSTR base) {
    const auto folder=std::wstring(base)+L".sort";
    if (!CreateDirectoryW(folder.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    HistoryPanel panel;
    panel.paths={folder+L"\\Charlie.png",folder+L"\\Beta.png",folder+L"\\ALPHA.png"};
    struct Cleanup {
        const std::wstring& folder;
        const std::vector<std::wstring>& paths;
        HWND edit{};
        ~Cleanup() {
            if (edit) DestroyWindow(edit);
            for (const auto& path : paths) DeleteFileW(path.c_str());
            RemoveDirectoryW(folder.c_str());
        }
    } cleanup{folder,panel.paths};
    const BYTE bytes[]{3,7};
    for (size_t i=0;i<panel.paths.size();++i) WriteLocalFile(panel.paths[i].c_str(),bytes,i==1 ? 2 : 1);
    FilterHistory(panel);
    if (panel.shown!=std::vector<size_t>{0,1,2}) Check(E_FAIL);
    panel.sort=Size;
    FilterHistory(panel);
    if (panel.shown!=std::vector<size_t>{1,0,2}) Check(E_FAIL);
    panel.sort=Name;
    FilterHistory(panel);
    if (panel.shown!=std::vector<size_t>{2,1,0}) Check(E_FAIL);
    cleanup.edit=panel.search=CreateWindowExW(0,L"EDIT",L"ALPHA.png",WS_POPUP,0,0,0,0,nullptr,nullptr,nullptr,nullptr);
    if (!panel.search) Check(E_FAIL);
    FilterHistory(panel);
    if (panel.shown!=std::vector<size_t>{2}) Check(E_FAIL);
}
void TestHistoryModel() {
    std::vector<std::wstring> paths;
    for (size_t i = 0; i < 300; ++i) AddRecent(paths, L"Capture " + std::to_wstring(i));
    AddRecent(paths, L"CAPTURE 2");
    if (paths.size() != 300 || paths.front() != L"CAPTURE 2" || paths.back() != L"Capture 0" ||
        std::count(paths.begin(), paths.end(), L"Capture 2")) Check(E_FAIL);
}
void TestHistoryRound16(PCWSTR base) {
    HistoryPanel panel;
    for (int i=0;i<240;++i) panel.paths.push_back(L"Capture "+std::to_wstring(i)+L".png");
    FilterHistory(panel);
    if (panel.shown.size()!=240 || Columns(panel,1200)<=Columns(panel,720)) Check(E_FAIL);
    SelectPosition(panel,1,false,false,false);
    SelectPosition(panel,4,true,false,false);
    SelectPosition(panel,7,false,true,true);
    if (panel.bulk!=std::unordered_set<size_t>{1,2,3,4,7}) Check(E_FAIL);
    panel.list=true;
    if (Columns(panel,1200)!=1 || CardBox(panel,720,1).top<=CardBox(panel,720,0).bottom) Check(E_FAIL);
    const auto bounds=FitHistoryWindow({-2000,-500,-800,400},{0,40,640,440});
    if (bounds.left!=0 || bounds.top!=40 || bounds.right!=640 || bounds.bottom!=440) Check(E_FAIL);

    const auto directory=std::wstring(base)+L".history-actions";
    const auto source=directory+L"\\source.png", existing=directory+L"\\new.png",
        renamed=directory+L"\\new (2).png", index=directory+L"\\NativeHistory.txt";
    if (!CreateDirectoryW(directory.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Cleanup {
        const std::wstring& directory;
        const std::wstring& source;
        const std::wstring& existing;
        const std::wstring& renamed;
        const std::wstring& index;
        ~Cleanup() { for (const auto* file : {&source,&existing,&renamed,&index}) DeleteFileW(file->c_str());
            RemoveDirectoryW(directory.c_str()); }
    } cleanup{directory,source,existing,renamed,index};
    const Image original{2,1,{11,25,32,255,18,46,20,255}};
    const auto png=EncodePng(original);
    for (const auto* file : {&source,&existing}) WriteLocalFile(file->c_str(),png.data(),png.size());
    std::vector<std::wstring> entries{source,existing};
    for (int i=0;i<240;++i) entries.push_back(directory+L"\\"+panel.paths[i]);
    WriteHistory(directory,entries);
    if (ReadHistory(directory)!=entries || RenameCapture(directory,source,L"new")!=renamed || FilePresent(source.c_str()))
        Check(E_FAIL);
    entries.front()=renamed;
    if (ReadHistory(directory)!=entries || DecodeLocalImage(existing.c_str()).pixels!=original.pixels) Check(E_FAIL);
    RotateCapture(renamed.c_str());
    const auto rotated=DecodeLocalImage(renamed.c_str());
    if (rotated.width!=1 || rotated.height!=2 || rotated.pixels!=original.pixels || CanRotateCapture(L"sample.gif"))
        Check(E_FAIL);
}
void TestHistoryPersistence(ID3D11Device* device, PCWSTR base, PCWSTR video) {
    if (GetFileAttributesW(video)==INVALID_FILE_ATTRIBUTES || FileKind(video)!=3) Check(E_FAIL);
    const auto directory=std::wstring(base)+L".history-reopen";
    const auto still=directory+L"\\capture.png";
    const auto index=directory+L"\\NativeHistory.txt";
    if (!CreateDirectoryW(directory.c_str(),nullptr)) Check(HRESULT_FROM_WIN32(GetLastError()));
    struct Cleanup {
        const std::wstring& directory;
        const std::wstring& still;
        const std::wstring& index;
        ~Cleanup() { DeleteFileW(still.c_str()); DeleteFileW(index.c_str()); RemoveDirectoryW(directory.c_str()); }
    } cleanup{directory,still,index};
    const auto png=EncodePng({2,1,{11,25,32,255,18,46,20,255}});
    WriteLocalFile(still.c_str(),png.data(),png.size());
    const auto settings=DefaultSettings();
    RememberFile(settings,directory,still,HistoryNow());
    RememberFile(settings,directory,video,HistoryNow());
    HistoryPanel reopened;
    reopened.graphics.Open(device);
    Reload(reopened,directory,settings.historyAge);
    FilterHistory(reopened);
    if (reopened.paths!=std::vector{std::wstring(video),still} || reopened.shown!=std::vector<size_t>{0,1} ||
        !reopened.thumbs.empty() || DecodeThumbnail(still.c_str(),1,260,164).pixels.empty()) Check(E_FAIL);
    reopened.filter=3;
    FilterHistory(reopened);
    if (reopened.shown!=std::vector<size_t>{0}) Check(E_FAIL);
    reopened.filter=1;
    FilterHistory(reopened);
    if (reopened.shown!=std::vector<size_t>{1}) Check(E_FAIL);
}
}
