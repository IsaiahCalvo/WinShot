#!/bin/bash
set -euo pipefail

# Cleanly removes WinShot X and its owned registrations.
# Preserves user settings and history unless --purge-data is passed.

APP_PATH="${WINSHOT_UNINSTALL_APP:-/Applications/WinShot X.app}"
HOME_DIR="${HOME}"
PURGE_DATA=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) APP_PATH="$2"; shift 2 ;;
        --home) HOME_DIR="$2"; shift 2 ;;
        --purge-data) PURGE_DATA=true; shift ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
PLIST="$HOME_DIR/Library/LaunchAgents/com.kalvoe.winshotx.login.plist"
CACHES="$HOME_DIR/Library/Caches/com.kalvoe.winshotx"
SAVED_STATE="$HOME_DIR/Library/Saved Application State/com.kalvoe.winshotx.savedState"
DATA_DIR="$HOME_DIR/Library/Application Support/WinShotX"

if [[ -f "$PLIST" ]]; then
    launchctl unload "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"
fi

if [[ -d "$APP_PATH" ]]; then
    "$LSREGISTER" -u "$APP_PATH" 2>/dev/null || true
    rm -rf "$APP_PATH"
fi

rm -rf "$CACHES" "$SAVED_STATE"

if $PURGE_DATA; then
    rm -rf "$DATA_DIR" "$HOME_DIR/Library/Preferences/com.kalvoe.winshotx.plist"
fi
