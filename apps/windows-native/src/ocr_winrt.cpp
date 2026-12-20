#include <unknwn.h>
#include "settings.hpp"
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Media.Ocr.h>
#include <winrt/Windows.Globalization.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Storage.Streams.h>
#include <algorithm>

namespace ws {
namespace {
using namespace winrt::Windows::Media::Ocr;
using namespace winrt::Windows::Graphics::Imaging;
}
bool CheckOcr() { return OcrEngine::AvailableRecognizerLanguages().Size() > 0; }
std::vector<std::wstring> OcrLanguages() {
    std::vector<std::wstring> tags;
    for (const auto& language : OcrEngine::AvailableRecognizerLanguages())
        tags.emplace_back(language.LanguageTag().c_str());
    return tags;
}
std::wstring RecognizeCapture(const Image& image) {
    const auto& options=Settings();
    return Recognize(image,options.ocrLanguage,options.ocrJoin!=0);
}
std::wstring Recognize(const Image& image, std::wstring_view language, bool join) {
    auto engine = language.empty() ? OcrEngine::TryCreateFromUserProfileLanguages() :
        OcrEngine::TryCreateFromLanguage(winrt::Windows::Globalization::Language(language));
    if (!engine && !language.empty()) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
    if (!engine) {
        auto languages = OcrEngine::AvailableRecognizerLanguages();
        if (!languages.Size()) Check(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
        engine = OcrEngine::TryCreateFromLanguage(languages.GetAt(0));
    }
    if (!engine) Check(E_FAIL);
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
        std::wstring text;
        for (auto&& line : result.Lines()) {
            if (!text.empty()) text += join ? L' ' : L'\n';
            text += line.Text().c_str();
            for (auto&& word : line.Words()) {
                const auto length = word.Text().size();
                if (length > 1) score += length;
            }
        }
        return std::pair{score, std::move(text)};
    };
    auto best = rotate(0);
    for (unsigned turn = 1; turn < 4; ++turn) {
        auto candidate = rotate(turn);
        if (candidate.first > best.first) best = std::move(candidate);
    }
    return best.second;
}
}
