#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -m)" != arm64 ]]; then
    echo "Run this build on Apple silicon." >&2
    exit 1
fi
if [[ -n "${NOTARY_PROFILE:-}" && -z "${DEVELOPER_ID_APP:-}" ]]; then
    echo "NOTARY_PROFILE requires DEVELOPER_ID_APP." >&2
    exit 1
fi

adhoc=false
out_dir="$PWD/dist"
if [[ "${1:-}" == "--ad-hoc-eval" ]]; then
    adhoc=true
    out_dir="$PWD/dist/ad-hoc-eval"
    mkdir -p "$out_dir"
fi
if $adhoc; then
    app="$(scripts/build-app.sh --ad-hoc-eval)"
else
    app="$(scripts/build-app.sh)"
fi
[[ -d "$app" ]] || { echo "The app build did not produce a bundle." >&2; exit 1; }
stage="$(mktemp -d "$PWD/dist/.dmg-build.XXXXXX")"
mount="$stage/mounted"
mounted=false
cleanup() {
    if $mounted; then hdiutil detach "$mount" >&2 || return; fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$stage/volume"
ditto "$app" "$stage/volume/WinShot X.app"
ln -s /Applications "$stage/volume/Applications"
cp "$app/Contents/Resources/AppIcon.icns" "$stage/volume/.VolumeIcon.icns"

name=WinShot-X-macOS-arm64.dmg
dmg="$stage/$name"
writable="$stage/writable.dmg"
hdiutil create -srcfolder "$stage/volume" -volname "WinShot X" -fs HFS+ -format UDRW "$writable" >&2
mkdir "$mount"
hdiutil attach -nobrowse -mountpoint "$mount" "$writable" >&2
mounted=true
SetFile -a C "$mount"
[[ "$(GetFileInfo -a "$mount")" == *C* ]]
hdiutil detach "$mount" >&2
mounted=false
hdiutil convert "$writable" -format UDZO -imagekey zlib-level=9 -o "$dmg" >&2

if $adhoc; then
    codesign --sign - --timestamp=none "$dmg"
elif [[ -n "${DEVELOPER_ID_APP:-}" ]]; then
    codesign --sign "$DEVELOPER_ID_APP" --timestamp "$dmg"
else
    codesign --sign "$(scripts/signing-identity.sh)" --timestamp=none "$dmg"
fi
codesign --verify --verbose=2 "$dmg"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    profile=(--keychain-profile "$NOTARY_PROFILE")
    if [[ -n "${NOTARY_KEYCHAIN:-}" ]]; then profile+=(--keychain "$NOTARY_KEYCHAIN"); fi
    result="$stage/notarization.json"
    xcrun notarytool submit "$dmg" "${profile[@]}" \
        --wait --output-format json > "$result" || { cat "$result" >&2; exit 1; }
    if [[ "$(plutil -extract status raw -o - "$result")" != Accepted ]]; then
        cat "$result" >&2
        submission="$(plutil -extract id raw -o - "$result")"
        xcrun notarytool log "$submission" "${profile[@]}" >&2
        exit 1
    fi
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
fi

hdiutil verify "$dmg" >&2
(cd "$stage" && shasum -a 256 "$name") > "$stage/$name.sha256"
mv "$dmg" "$stage/$name.sha256" "$out_dir/"
cat "$out_dir/$name.sha256"
