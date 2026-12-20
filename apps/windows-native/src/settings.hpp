#pragma once
#include "native.hpp"

namespace ws {
struct Shortcut {
    UINT modifiers{}, key{};
    bool operator==(const Shortcut&) const = default;
};
struct NativeSettings {
    std::array<Shortcut,8> shortcuts{};
    std::wstring folder;
    std::wstring name{L"WinShot X {kind} {date} {time}"};
};
NativeSettings DefaultSettings();
NativeSettings& Settings();
std::wstring SettingsFolder();
std::wstring ShortcutText(Shortcut shortcut);
std::wstring CaptureFilename(std::wstring_view pattern, std::wstring_view kind, std::wstring_view extension,
    SYSTEMTIME time);
bool EditSettings(HWND owner, NativeSettings& candidate);
void StoreSettings(const NativeSettings& settings);
void TestSettings();
}
