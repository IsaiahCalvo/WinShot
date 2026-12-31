#pragma once
#include <windows.h>
#include <string>
#include <string_view>
#include <vector>

namespace settings {
using std::wstring;
using std::wstring_view;

struct Binding {
    const wchar_t* name;
    const wchar_t* action;
    wstring gesture;
};

// Same order as StartupBindings.RegisterAll: the first claim wins.
struct Config {
    bool tray = true, freeze = true;
    std::vector<Binding> fields {
        {L"HotkeyCaptureRegion", L"capture-area", L"Ctrl+Shift+1"},
        {L"HotkeyCaptureWindow", L"capture-window", L"Ctrl+Shift+8"},
        {L"HotkeyCaptureFullscreen", L"capture-fullscreen", L"Ctrl+Shift+2"},
        {L"HotkeyRecord", L"record", L"Ctrl+Shift+3"},
        {L"HotkeyOcr", L"ocr", L"Ctrl+Shift+4"},
        {L"HotkeyScrolling", L"scrolling", L"Ctrl+Shift+5"},
        {L"HotkeyCapturePrevious", L"capture-previous", L"Ctrl+Shift+6"},
        {L"HotkeyAllInOne", L"all-in-one", L"Ctrl+Shift+7"},
        {L"HotkeyHistory", L"history", L"Ctrl+Shift+0"},
        {L"HotkeySelfTimer", L"self-timer", L""},
        {L"HotkeyLoadClipboard", L"clipboard", L""},
        {L"HotkeyMeasure", L"measure", L"Ctrl+Shift+9"},
        {L"HotkeyPickColor", L"pick-color", L"Alt+C"},
        {L"HotkeyPinToggleVisibility", L"pins-toggle", L""},
        {L"HotkeyPinCloseAll", L"pins-close", L""},
        {L"HotkeyPinLast", L"pin-last", L""},
    };
    std::vector<Binding> shortcuts {
        {L"capture-window-background", L"capture-window-background", L""},
        {L"capture-display", L"capture-display", L""},
        {L"record-display", L"record-display", L""},
        {L"scroll-horizontal", L"scroll-horizontal", L""},
        {L"scroll-up", L"scroll-up", L""},
        {L"open-image", L"open-image", L""},
        {L"pin-to-screen", L"pin-file", L""},
        {L"restore-last", L"restore", L""},
        {L"unlock-pins", L"pins-unlock", L""},
        {L"toggle-desktop-icons", L"desktop-icons", L""},
        {L"settings", L"settings", L""},
        {L"about", L"about", L""},
    };
};

inline wstring decode(std::string_view bytes) {
    int size = static_cast<int>(bytes.size());
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes.data(), size, nullptr, 0);
    wstring result(n, 0);
    if (n) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes.data(), size, result.data(), n);
    return result;
}

// Validate the entire document, retaining only root settings and ShortcutBindings.
// Never replace a working registration set with a partially written document.
class Json {
    struct Invalid {};
    wstring_view s;
    Config& out;
    enum class Scope { Root, Shortcuts, Ignore };

    wchar_t peek() const { return s.empty() ? 0 : s.front(); }
    wchar_t pop() {
        if (s.empty()) throw Invalid{};
        wchar_t ch = s.front();
        s.remove_prefix(1);
        return ch;
    }
    bool take(wstring_view token) {
        if (s.substr(0, token.size()) != token) return false;
        s.remove_prefix(token.size());
        return true;
    }
    void ws() {
        while (peek() == ' ' || peek() == '\t' || peek() == '\r' || peek() == '\n') pop();
    }
    wchar_t hex() {
        unsigned value = 0;
        for (int i = 0; i < 4; ++i) {
            wchar_t c = pop();
            value *= 16;
            if (c >= '0' && c <= '9') value += c - '0';
            else if (c >= 'a' && c <= 'f') value += c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') value += c - 'A' + 10;
            else throw Invalid{};
        }
        return static_cast<wchar_t>(value);
    }
    wstring str() {
        if (pop() != '"') throw Invalid{};
        wstring text;
        while (!take(L"\"")) {
            wchar_t c = pop();
            if (c < 32) throw Invalid{};
            if (c == '\\') {
                c = pop();
                if (c == 'u') {
                    c = hex();
                    if (IS_HIGH_SURROGATE(c)) {
                        text += c;
                        if (!take(L"\\u")) throw Invalid{};
                        c = hex();
                        if (!IS_LOW_SURROGATE(c)) throw Invalid{};
                    } else if (IS_LOW_SURROGATE(c)) throw Invalid{};
                } else {
                    auto pos = wstring_view(L"\"\\/bfnrt").find(c);
                    if (pos == wstring_view::npos) throw Invalid{};
                    c = L"\"\\/\b\f\n\r\t"[pos];
                }
            }
            text += c;
        }
        return text;
    }
    void digits() {
        if (peek() < '0' || peek() > '9') throw Invalid{};
        do { pop(); } while (peek() >= '0' && peek() <= '9');
    }
    void skip(int depth) {
        if (depth > 64) throw Invalid{};
        if (peek() == '{') { object(Scope::Ignore, depth); return; }
        if (peek() == '"') { str(); return; }
        if (take(L"[")) {
            ws();
            if (take(L"]")) return;
            do { ws(); skip(depth + 1); ws(); } while (take(L","));
            if (!take(L"]")) throw Invalid{};
            return;
        }
        if (take(L"true") || take(L"false") || take(L"null")) return;
        take(L"-");
        if (!take(L"0")) digits();
        if (take(L".")) digits();
        if (take(L"e") || take(L"E")) {
            if (!take(L"+")) take(L"-");
            digits();
        }
    }
    void property(Scope scope, int depth, const wstring& key) {
        if (scope == Scope::Root && key == L"ShortcutBindings") {
            for (auto& item : out.shortcuts) item.gesture.clear();
            if (!take(L"null")) object(Scope::Shortcuts, depth);
            return;
        }
        if (scope == Scope::Root && key == L"FreezeScreen") {
            out.freeze = take(L"true");
            if (!out.freeze && !take(L"false")) throw Invalid{};
            return;
        }
        if (scope == Scope::Root && key == L"ShowTrayIcon") {
            out.tray = take(L"true");
            if (!out.tray && !take(L"false")) throw Invalid{};
            return;
        }
        if (scope != Scope::Ignore) {
            for (auto& item : scope == Scope::Root ? out.fields : out.shortcuts)
                if (key == item.name) {
                    item.gesture = take(L"null") ? L"" : str();
                    return;
                }
        }
        skip(depth);
    }
    void object(Scope scope, int depth) {
        if (!take(L"{")) throw Invalid{};
        ws();
        if (take(L"}")) return;
        do {
            ws();
            auto key = str();
            ws();
            if (!take(L":")) throw Invalid{};
            ws();
            property(scope, depth + 1, key);
            ws();
        } while (take(L","));
        if (!take(L"}")) throw Invalid{};
    }
public:
    Json(wstring_view text, Config& config) : s(text), out(config) {}
    bool parse() {
        try {
            take(L"\uFEFF");
            ws();
            object(Scope::Root, 1);
            ws();
            return s.empty();
        } catch (Invalid&) { return false; }
    }
};

inline bool read(const wstring& path, Config& config) {
    HANDLE file = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER size{};
    DWORD got = 0;
    bool valid = GetFileSizeEx(file, &size) && size.QuadPart > 0 && size.QuadPart <= 4 * 1024 * 1024;
    std::string bytes(valid ? size.LowPart : 0, 0);
    valid = valid && ReadFile(file, bytes.data(), size.LowPart, &got, nullptr) && got == size.LowPart;
    CloseHandle(file);
    return valid && Json(decode(bytes), config).parse();
}
}
