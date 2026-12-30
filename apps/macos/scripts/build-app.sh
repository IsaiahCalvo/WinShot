#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
dist="$PWD/dist/WinShot X.app"
app="$dist"
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
unregister() {
    # LaunchServices returns -10814 for a bundle it has never seen.
    "$lsregister" -u "$1" >/dev/null 2>&1 || true
}
check_destination() {
    [[ ! -e "$1" && ! -L "$1" ]] && return
    if [[ -L "$1" || "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" != com.kalvoe.winshotx ]]; then
        echo "Refusing to replace an unexpected bundle at $1" >&2
        exit 1
    fi
    if pgrep -f "^$1/Contents/MacOS/WinShotX( |$)" >/dev/null; then
        echo "Quit $1 before replacing it." >&2
        exit 1
    fi
}
adhoc=false
if [[ "${1:-}" == "--ad-hoc-eval" ]]; then
    adhoc=true
    mkdir -p dist/ad-hoc-eval
    app="$PWD/dist/ad-hoc-eval/WinShot X.app"
elif [[ "${1:-}" == "--install" ]]; then
    app="/Applications/WinShot X.app"
    check_destination "$dist"
elif [[ -n "${1:-}" && "$1" != "--run" ]]; then
    echo "Usage: $0 [--install | --run | --ad-hoc-eval]" >&2
    exit 2
fi
check_destination "$app"
# Stage on the destination volume. Never give the rollback directory an .app suffix.
stage="$(mktemp -d "$(dirname "$app")/.winshot-build.XXXXXX")"
bundle="$stage/WinShot X.app"
rollback="$stage/previous"
cleanup() {
    if [[ -d "$rollback" && ! -e "$app" ]]; then
        mv "$rollback" "$app" || { echo "Restore $rollback to $app" >&2; return 1; }
        "$lsregister" -f "$app" >&2 || true
    fi
    if [[ -d "$bundle" ]]; then unregister "$bundle"; fi
    rm -rf "$stage"
}
trap cleanup EXIT
if $adhoc; then
    identity=-
else
    identity="$(scripts/signing-identity.sh)"
fi
sign_flags=(--timestamp=none)
if ! $adhoc && [[ -n "${DEVELOPER_ID_APP:-}" ]]; then
    sign_flags=(--options runtime --timestamp)
fi
repo="$(cd ../.. && pwd)"
cargo build --locked --manifest-path "$repo/Cargo.toml" --target-dir "$repo/target" --release -p winshot-ffi >&2
# Use size optimization for the whole shipped app, including the Rust bridge.
# The AppKit UI and typed Codable models do not use Swift Mirror metadata.
build_flags=(-c release -Xswiftc -Osize -Xswiftc -Xfrontend -Xswiftc -disable-reflection-metadata
             -Xlinker -dead_strip_dylibs)
swift build "${build_flags[@]}" >&2
bin="$(swift build "${build_flags[@]}" --show-bin-path)"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Frameworks" "$bundle/Contents/Resources"
install -m 644 Resources/AppIcon.icns Resources/shutter-*.wav "$bundle/Contents/Resources/"
install -m 755 "$bin/WinShotX" "$bundle/Contents/MacOS/WinShotX"
install -m 755 "$bin/libWinShotFeatures.dylib" "$bundle/Contents/Frameworks/libWinShotFeatures.dylib"
install -m 755 "$bin/libWinShotStartup.dylib" "$bundle/Contents/Frameworks/libWinShotStartup.dylib"
install_name_tool -change @rpath/libWinShotStartup.dylib @executable_path/../Frameworks/libWinShotStartup.dylib "$bundle/Contents/MacOS/WinShotX"
install_name_tool -change @rpath/libWinShotStartup.dylib @loader_path/libWinShotStartup.dylib "$bundle/Contents/Frameworks/libWinShotFeatures.dylib"
# The dynamic loader uses the export trie and fixups. Keep those and drop the
# duplicate Mach-O symbol and string tables from the shipped binaries.
strip -N "$bundle/Contents/MacOS/WinShotX" "$bundle/Contents/Frameworks/"*.dylib
install -m 644 Info.plist "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist" >&2
if [[ -n "${WINSHOT_RELEASE_VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $WINSHOT_RELEASE_VERSION" "$bundle/Contents/Info.plist"
fi
for library in "$bundle/Contents/Frameworks/"*.dylib; do
    codesign --force --sign "$identity" "${sign_flags[@]}" "$library" >&2
done
codesign --force --sign "$identity" "${sign_flags[@]}" --entitlements Entitlements.plist "$bundle" >&2
codesign --verify --deep --strict --verbose=2 "$bundle" >&2
if ! $adhoc; then
    scripts/signing-identity.sh --check-app "$bundle" >&2
fi
# Do not silently replace a certificate-signed app with a different identity.
if ! $adhoc && [[ -z "${DEVELOPER_ID_APP:-${WINSHOT_SIGN_IDENTITY:-}}" ]]; then
    for previous in "$HOME/Applications/WinShot X.app" "/Applications/WinShot X.app" "$dist"; do
        [[ -d "$previous" ]] || continue
        requirement="$(codesign -dr - "$previous" 2>&1 | sed -n 's/^designated => //p')"
        [[ -n "$requirement" && "$requirement" != cdhash* ]] || continue
        if ! codesign --verify -R "=$requirement" "$bundle" 2>/dev/null; then
            echo "Signing identity differs from $previous. Set WINSHOT_SIGN_IDENTITY explicitly to change it." >&2
            exit 1
        fi
    done
fi
if [[ -d "$app" ]]; then
    check_destination "$app"
    unregister "$app"
    mv "$app" "$rollback"
fi
unregister "$bundle"
mv "$bundle" "$app"
if [[ "${1:-}" == "--install" ]]; then
    if [[ -d "$dist" ]]; then
        check_destination "$dist"
        unregister "$dist"
        rm -rf "$dist"
    fi
    "$lsregister" -f "$app" >&2
elif [[ "${1:-}" == "--run" ]]; then
    open "$app"
fi
printf '%s\n' "$app"
