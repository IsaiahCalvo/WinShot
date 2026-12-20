#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/WinShot X.app"
build_flags=(-c release -Xcc -flto=thin)
swift build "${build_flags[@]}" --product WinShotX >&2
bin="$(swift build "${build_flags[@]}" --show-bin-path)/WinShotX"
mkdir -p "$app/Contents/MacOS"
install -m 755 "$bin" "$app/Contents/MacOS/WinShotX"
strip -x "$app/Contents/MacOS/WinShotX"
install -m 644 Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist" >&2
codesign --force --sign "${WINSHOT_SIGN_IDENTITY:--}" "$app" >&2
codesign --verify --strict --verbose=2 "$app" >&2
if [[ "${1:-}" == "--run" ]]; then
    open "$app"
fi
printf '%s\n' "$app"
