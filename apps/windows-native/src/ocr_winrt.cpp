#include <unknwn.h>
#include "settings.hpp"
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Media.Ocr.h>
#include <winrt/Windows.Globalization.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Storage.Streams.h>
#include <algorithm>
#include <cmath>
#include <cwctype>
#include <shellapi.h>
#include "rust_core.hpp"
#include "chrome.hpp"
#include "layered_ui.hpp"
#include <mutex>
#include <windowsx.h>
#include <future>

namespace ws {
namespace {
using namespace winrt::Windows::Media::Ocr;
using namespace winrt::Windows::Graphics::Imaging;
OcrEngine CreateEngine(std::wstring_view language) {
    static std::mutex gate;
    static OcrEngine cached{nullptr};
    static std::wstring tag;
    std::lock_guard lock(gate);
    if (cached && tag==language) return cached;
    auto engine=language.empty() ? OcrEngine::TryCreateFromUserProfileLanguages() :
        OcrEngine::TryCreateFromLanguage(winrt::Windows::Globalization::Language(language));
    if (!engine && !language.empty()) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
    if (!engine) {
        const auto languages = OcrEngine::AvailableRecognizerLanguages();
        if (!languages.Size()) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
        engine = OcrEngine::TryCreateFromLanguage(languages.GetAt(0));
    }
    if (!engine) Check(E_FAIL);
    tag=language;
    cached=engine;
    return engine;
}
}
void WarmOcr() {
    // The selector never waits for language-pack initialization. Recognition
    // joins the same cache under the lock if the selection finishes first.
    try {
        static std::future<void> task;
        if (task.valid() && task.wait_for(std::chrono::seconds(0))!=std::future_status::ready) return;
        task=std::async(std::launch::async,[tag=Settings().ocrLanguage] {
            if (FAILED(RoInitialize(RO_INIT_MULTITHREADED))) return;
            try { CreateEngine(tag); } catch (...) { /* Report errors on the actual read. */ }
            RoUninitialize();
        });
    } catch (...) { /* Thread creation is optional. */ }
}
std::vector<OcrWord> ReadOcrWords(const Image& crop,std::wstring_view language) {
    const auto engine=CreateEngine(language);
    if (!crop.width || !crop.height) return {};
    const double fit = std::min(1.0, OcrEngine::MaxImageDimension() / double(std::max(crop.width, crop.height)));
    const UINT w = std::max(1u, UINT(std::lround(crop.width * fit)));
    const UINT h = std::max(1u, UINT(std::lround(crop.height * fit)));
    std::vector<BYTE> fitted;
    if (fit < 1) {
        fitted.resize(size_t(w) * h * 4);
        for (UINT y = 0; y < h; ++y) for (UINT x = 0; x < w; ++x)
            std::copy_n(crop.pixels.data() + (size_t(y) * crop.height / h * crop.width + size_t(x) * crop.width / w) * 4,
                4, fitted.data() + (size_t(y) * w + x) * 4);
    }
    winrt::Windows::Storage::Streams::DataWriter writer;
    writer.WriteBytes(fitted.empty() ? crop.pixels : fitted);
    const auto bitmap = SoftwareBitmap::CreateCopyFromBuffer(writer.DetachBuffer(), BitmapPixelFormat::Bgra8,
        int(w), int(h), BitmapAlphaMode::Ignore);
    const auto result = engine.RecognizeAsync(bitmap).get();
    const double sx = crop.width / double(w), sy = crop.height / double(h);
    std::vector<OcrWord> words;
    for (const auto& line : result.Lines()) {
        bool newLine=!words.empty();
        for (const auto& word : line.Words()) {
            const auto bounds=word.BoundingRect();
            RECT box{LONG(std::floor(bounds.X*sx)),LONG(std::floor(bounds.Y*sy)),
                LONG(std::ceil((bounds.X+bounds.Width)*sx)),LONG(std::ceil((bounds.Y+bounds.Height)*sy))};
            if (IsRectEmpty(&box)) continue;
            words.push_back({box,word.Text().c_str(),newLine});
            newLine=false;
        }
    }
    return words;
}
std::vector<RECT> ConcealWordBoxes(const Image& crop) {
    std::vector<RECT> boxes;
    const RECT limit{0,0,LONG(crop.width),LONG(crop.height)};
    for (auto& word : ReadOcrWords(crop)) {
        const auto pad=std::clamp(LONG(std::ceil(.12*Height(word.bounds))),1L,4L);
        InflateRect(&word.bounds,pad,pad);
        if (RECT box{}; IntersectRect(&box,&word.bounds,&limit)) boxes.push_back(box);
    }
    return boxes;
}
bool CheckOcr() { return OcrEngine::AvailableRecognizerLanguages().Size() > 0; }
std::vector<std::wstring> OcrLanguages() {
    std::vector<std::wstring> tags;
    for (const auto& language : OcrEngine::AvailableRecognizerLanguages())
        tags.emplace_back(language.LanguageTag().c_str());
    return tags;
}
std::wstring OcrClipboardText(const std::vector<std::wstring>& lines,
    const std::vector<std::wstring>& codes,bool join) {
    std::wstring text;
    for (size_t i=0;i<lines.size();++i) {
        if (i) text+=join ? L' ' : L'\n';
        text+=lines[i];
    }
    while (!text.empty() && iswspace(text.back())) text.pop_back();
    text.erase(text.begin(),std::find_if_not(text.begin(),text.end(),[](wchar_t c) { return iswspace(c); }));
    if (!text.empty() && !codes.empty()) text+=L"\n\n";
    for (size_t i=0;i<codes.size();++i) {
        if (i) text+=L'\n';
        text+=codes[i];
    }
    return text;
}
std::vector<std::wstring_view> OcrLinks(std::wstring_view text,bool enabled) {
    std::vector<std::wstring_view> links;
    if (!enabled) return links;
    for (size_t i=0;i<text.size();++i) {
        if (text[i]!=L'h' && text[i]!=L'H') continue;
        if (i && (iswalnum(text[i-1]) || std::wstring_view(L"_/@").find(text[i-1])!=text.npos)) continue;
        auto span=text.substr(i);
        const auto prefix=span.size()>=8 && !_wcsnicmp(span.data(),L"https://",8) ? 8u :
            span.size()>=7 && !_wcsnicmp(span.data(),L"http://",7) ? 7u : 0u;
        if (!prefix) continue;
        const auto end=std::find_if(span.begin(),span.end(),[](wchar_t c) {
            return iswspace(c) || std::wstring_view(L"<>\"\u201c\u201d").find(c)!=std::wstring_view::npos;
        });
        span=span.substr(0,end-span.begin());
        while (span.size()>prefix) {
            const auto c=span.back();
            const auto open=c==L')' ? L'(' : c==L']' ? L'[' : c==L'}' ? L'{' : 0;
            if (std::wstring_view(L".,;:!?'\u2019").find(c)==span.npos &&
                (!open || std::count(span.begin(),span.end(),c)<=std::count(span.begin(),span.end(),open))) break;
            span.remove_suffix(1);
        }
        auto host=span.substr(prefix);
        host=host.substr(0,host.find_first_of(L"/?#"));
        if (host.find_first_of(L"@\\%()")!=host.npos ||
            std::none_of(host.begin(),host.end(),[](wchar_t c) { return iswalnum(c); })) continue;
        links.push_back(span);
        i+=span.size()-1;
    }
    return links;
}
static HMENU OcrLinkMenu(const std::vector<std::wstring_view>& links) {
    if (links.empty()) return nullptr;
    const auto menu=CreatePopupMenu();
    if (!menu) return nullptr;
    for (size_t i=0;i<links.size();++i) {
        std::wstring label(links[i]);
        for (size_t at=0;(at=label.find(L'&',at))!=label.npos;at+=2) label.insert(at,1,L'&');
        AppendMenuW(menu,MF_STRING,i+1,label.c_str());
    }
    return menu;
}
#include "ocr_card.inc"

bool CopyOcrCapture(HWND owner,const Image& image) {
    const auto text=RecognizeCapture(image);
    const auto& prefs=Settings();
    bool copied=false;
    if (!text.empty() && prefs.ocrAutoCopy) {
        try { CopyText(owner,text); copied=true; }
        catch (...) { if (!prefs.ocrShowCard) throw; }
    }
    if (prefs.ocrShowCard) ShowOcrCard(owner,text,copied);
    else NotifyCapture(owner,prefs.notifyOcr,text.empty() ? L"No text found" :
        copied ? L"Text copied" : L"Text captured");
    return !text.empty();
}
void TestOcrLinkMenu(std::wstring_view text,bool enabled,PCWSTR url) {
    const auto links=OcrLinks(text,enabled);
    const auto menu=OcrLinkMenu(links);
    struct Cleanup { HMENU menu; ~Cleanup() { if (menu) DestroyMenu(menu); } } cleanup{menu};
    if (!enabled) {
        if (menu || !links.empty()) Check(E_FAIL);
        return;
    }
    wchar_t label[256]{};
    if (!menu || GetMenuItemCount(menu)!=1 || GetMenuItemID(menu,0)!=1 ||
        !GetMenuStringW(menu,1,label,int(std::size(label)),MF_BYCOMMAND) ||
        wcscmp(label,url) || links.front()!=url) Check(E_FAIL);
}
void TestOcrFormatting(bool links) {
    const std::vector<std::wstring> lines{L"alpha",L"beta"},codes{L"https://example.com",L"asset-14"};
    if (links) {
        const std::wstring text=L"See (https://example.com/wiki/Example_(topic)). Then HTTP://example.org/a?q=1, or ftp://example.net.";
        const auto ranges=OcrLinks(text,true);
        if (ranges!=std::vector<std::wstring_view>{L"https://example.com/wiki/Example_(topic)",L"HTTP://example.org/a?q=1"} ||
            std::wstring_view(ranges[0].data()+ranges[0].size(),ranges[1].data()-ranges[0].data()-ranges[0].size())!=L"). Then " ||
            !OcrLinks(text,false).empty() || !OcrLinks(L"https://, javascript:alert(1)",true).empty()) Check(E_FAIL);
    } else if (OcrClipboardText(lines,codes,false)!=L"alpha\nbeta\n\nhttps://example.com\nasset-14" ||
        OcrClipboardText(lines,codes,true)!=L"alpha beta\n\nhttps://example.com\nasset-14" ||
        OcrClipboardText({},codes,false)!=L"https://example.com\nasset-14" ||
        OcrClipboardText(lines,{},false)!=L"alpha\nbeta" || !OcrClipboardText({},{},false).empty()) Check(E_FAIL);
}
std::wstring RecognizeCapture(const Image& image) {
    const auto& options=Settings();
#ifdef WINSHOT_USE_RUST_CORE
    const auto qr=[&](unsigned deep) -> std::wstring {
        if (!options.ocrDetectQr) return {};
        CoreBuffer payload;
        winshot_rect bounds{};
        if (winshot_qr_decode(CoreImage(image),deep,&payload.value,&bounds)!=WINSHOT_OK) return {};
        const auto raw=reinterpret_cast<const char*>(payload.value.data);
        const auto length=int(payload.value.len);
        const auto chars=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,raw,length,nullptr,0);
        if (chars) {
            std::wstring code(chars,L'\0');
            if (MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,raw,length,code.data(),chars))
                return code;
        }
        return {};
    };
    const auto code=qr(0);
    std::wstring text;
    try { text=Recognize(image,options.ocrLanguage,options.ocrJoin!=0); }
    catch (HRESULT error) {
        if (error!=HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) throw;
        if (!code.empty()) return code;
        if (auto fallback=qr(1); !fallback.empty()) return fallback;
        throw;
    }
    if (!code.empty()) return OcrClipboardText({std::move(text)},{code},false);
    if (text.empty()) return qr(1);
    return text;
#else
    return Recognize(image,options.ocrLanguage,options.ocrJoin!=0);
#endif
}
std::wstring Recognize(const Image& image, std::wstring_view language, bool join) {
    const auto engine=CreateEngine(language);
    const auto maximum = OcrEngine::MaxImageDimension();
    if (!image.width || !image.height || image.width > maximum || image.height > maximum) Check(E_INVALIDARG);
    auto rotate = [&](unsigned turn) {
        const bool sideways = turn % 2 != 0;
        const UINT w = sideways ? image.height : image.width, h = sideways ? image.width : image.height;
        std::vector<std::uint8_t> rotated;
        if (turn) {
            rotated.resize(image.pixels.size());
            for (UINT y = 0; y < h; ++y) for (UINT x = 0; x < w; ++x) {
                const UINT sx = turn == 1 ? y : turn == 2 ? w - 1 - x : h - 1 - y;
                const UINT sy = turn == 1 ? w - 1 - x : turn == 2 ? h - 1 - y : x;
                std::copy_n(image.pixels.data() + (sy * image.width + sx) * 4, 4,
                    rotated.data() + (y * w + x) * 4);
            }
        }
        winrt::Windows::Storage::Streams::DataWriter writer;
        writer.WriteBytes(turn ? rotated : image.pixels);
        auto bitmap = SoftwareBitmap::CreateCopyFromBuffer(writer.DetachBuffer(), BitmapPixelFormat::Bgra8,
            static_cast<int>(w), static_cast<int>(h), BitmapAlphaMode::Ignore);
        auto result = engine.RecognizeAsync(bitmap).get();
        size_t score{};
        std::vector<std::wstring> lines;
        for (auto&& line : result.Lines()) {
            lines.emplace_back(line.Text().c_str());
            for (auto&& word : line.Words()) {
                const auto length = word.Text().size();
                if (length > 1) score += length;
            }
        }
        return std::pair{score, OcrClipboardText(lines,{},join)};
    };
    auto best = rotate(0);
    for (unsigned turn = 1; turn < 4; ++turn) {
        auto candidate = rotate(turn);
        if (candidate.first > best.first) best = std::move(candidate);
    }
    return best.second;
}
}
