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
    bool startAtLogin{}, checkUpdates{true}, playSounds{}, showIcon{true}, hideDesktopIcons{};
    unsigned shutterSound{};
    // Card, clipboard, export, editor. Recording always saves a file.
    std::array<bool,4> screenshot{true,true,false,false};
    std::array<bool,4> recording{true,false,true,false};
    std::wstring name{L"WinShot X {kind} {date} {time}"};
};
NativeSettings DefaultSettings();
NativeSettings TraySettings();
NativeSettings& Settings();
std::wstring SettingsFolder();
std::wstring ShortcutText(Shortcut shortcut);
std::wstring CaptureFilename(std::wstring_view pattern, std::wstring_view kind, std::wstring_view extension,
    SYSTEMTIME time);
std::wstring PickFolder(HWND owner, PCWSTR title);
bool EditSettings(HWND owner, NativeSettings& candidate);
void StoreSettings(const NativeSettings& settings);
void TestSettings();
}
