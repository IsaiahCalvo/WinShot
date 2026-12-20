#!/bin/bash
set -euo pipefail

if [[ $# -ne 3 || ! "$1" =~ ^macos-v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Usage: $0 macos-vX.Y.Z path/to/WinShot-X-macOS-arm64.dmg path/to/appcast.xml" >&2
    exit 2
fi

tag="$1"
dmg="$2"
output="$3"
name=WinShot-X-macOS-arm64.dmg
tool="${SPARKLE_SIGN_UPDATE:-sign_update}"
if [[ ! -f "$dmg" || "${dmg##*/}" != "$name" ]]; then
    echo "Pass the final DMG named $name." >&2
    exit 2
fi
if ! command -v "$tool" >/dev/null; then
    echo "Set SPARKLE_SIGN_UPDATE to the sign_update executable from Sparkle 2." >&2
    exit 2
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/winshot-appcast.XXXXXX")"
mount="$scratch/image"
mounted=false
cleanup() {
    if "$mounted"; then hdiutil detach "$mount" -quiet || return; fi
    rm -rf "$scratch"
}
trap cleanup EXIT
cp "$dmg" "$scratch/$name"
dmg="$scratch/$name"
mkdir "$mount"
hdiutil attach -readonly -nobrowse -mountpoint "$mount" -quiet "$dmg"
mounted=true

plist="$mount/WinShot X.app/Contents/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw -o - "$plist")"
build="$(plutil -extract CFBundleVersion raw -o - "$plist")"
minimum="$(plutil -extract LSMinimumSystemVersion raw -o - "$plist")"
if [[ "$version" != "${tag#macos-v}" || ! "$build" =~ ^[0-9]+(\.[0-9]+){0,2}$ ||
      ! "$minimum" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "The DMG bundle version or minimum OS does not match the release format." >&2
    exit 1
fi
hdiutil detach "$mount" -quiet
mounted=false

args=(--account "${SPARKLE_ACCOUNT:-ed25519}")
if [[ -n "${SPARKLE_ED_KEY_FILE:-}" ]]; then
    args+=(--ed-key-file "$SPARKLE_ED_KEY_FILE")
fi
signature="$("$tool" "${args[@]}" -p "$dmg")"
if [[ ! "$signature" =~ ^[A-Za-z0-9+/]{86}==$ ]]; then
    echo "Sparkle did not return an Ed25519 signature." >&2
    exit 1
fi
size="$(stat -f '%z' "$dmg")"
published="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')"
url="https://github.com/IsaiahCalvo/WinShot/releases/download/$tag/$name"
cat > "$scratch/appcast.xml" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>WinShot X</title>
    <item>
      <title>WinShot X $version</title>
      <pubDate>$published</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure url="$url" length="$size" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$scratch/appcast.xml"
install -m 644 "$scratch/appcast.xml" "$output"
