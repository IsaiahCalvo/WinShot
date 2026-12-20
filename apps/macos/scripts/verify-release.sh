#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${WINSHOT_INSTALLED_APP:-$HOME/Applications/WinShot X.app}"
dmg="$PWD/dist/WinShot-X-macOS-arm64.dmg"
work="$(mktemp -d "$PWD/dist/qa.XXXXXX")"
mount="$work/volume"
mounted=false
cleanup() {
    if $mounted; then hdiutil detach "$mount" >/dev/null || return; fi
    rm -rf "$work"
}
trap cleanup EXIT

codesign --verify --deep --strict "$app"
codesign --verify "$dmg"
(cd dist && shasum -a 256 -c WinShot-X-macOS-arm64.dmg.sha256)
cmp "$app/Contents/Resources/AppIcon.icns" Resources/AppIcon.icns
mkdir "$mount"
hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$dmg" >/dev/null
mounted=true
[[ "$(GetFileInfo -a "$mount")" == *C* ]]
cmp "$mount/.VolumeIcon.icns" "$app/Contents/Resources/AppIcon.icns"
diff -qr "$mount/WinShot X.app/Contents" "$app/Contents"
hdiutil detach "$mount" >/dev/null
mounted=false
echo 'PASS release signatures, checksum, installed app and DMG volume icon'

# The harness uses the release app's benchmark profile to isolate settings/history.
# Exit the regular app first so Finder and Launch Services have one target.
swift scripts/live-qa.swift "$app" "$work" "$PWD/../../evals/fixtures/qr-vectors/qr-000.png" "$@"
