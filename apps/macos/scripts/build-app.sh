#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/WinShot X.app"
repo="$(cd ../.. && pwd)"
cargo build --locked --manifest-path "$repo/Cargo.toml" --target-dir "$repo/target" --release -p winshot-ffi >&2
build_flags=(-c release)
swift build "${build_flags[@]}" >&2
bin="$(swift build "${build_flags[@]}" --show-bin-path)"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
install -m 755 "$bin/WinShotX" "$app/Contents/MacOS/WinShotX"
install -m 755 "$bin/libWinShotFeatures.dylib" "$app/Contents/Frameworks/libWinShotFeatures.dylib"
install -m 755 "$bin/libWinShotStartup.dylib" "$app/Contents/Frameworks/libWinShotStartup.dylib"
install_name_tool -change @rpath/libWinShotStartup.dylib @executable_path/../Frameworks/libWinShotStartup.dylib "$app/Contents/MacOS/WinShotX"
install_name_tool -change @rpath/libWinShotStartup.dylib @loader_path/libWinShotStartup.dylib "$app/Contents/Frameworks/libWinShotFeatures.dylib"
strip -x "$app/Contents/MacOS/WinShotX" "$app/Contents/Frameworks/"*.dylib
install -m 644 Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist" >&2
for library in "$app/Contents/Frameworks/"*.dylib; do
    codesign --force --sign "${WINSHOT_SIGN_IDENTITY:--}" "$library" >&2
done
codesign --force --sign "${WINSHOT_SIGN_IDENTITY:--}" "$app" >&2
codesign --verify --deep --strict --verbose=2 "$app" >&2
if [[ "${1:-}" == "--run" ]]; then
    open "$app"
fi
printf '%s\n' "$app"
