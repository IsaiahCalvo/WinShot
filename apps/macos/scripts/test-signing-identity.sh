#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
unset DEVELOPER_ID_APP WINSHOT_SIGN_IDENTITY
# Stub the local keychain listing. No certificate or signing key is needed.
security() { printf '%s\n' "${listing:-}"; }
export -f security
export listing='1) AAA "Apple Development: Example"'
[[ "$(./signing-identity.sh)" == AAA ]]
listing+=$'\n2) BBB "Apple Development: Second"'
if ./signing-identity.sh >/dev/null 2>&1; then exit 1; fi
[[ "$(WINSHOT_SIGN_IDENTITY=BBB ./signing-identity.sh)" == BBB ]]
if WINSHOT_SIGN_IDENTITY=- ./signing-identity.sh >/dev/null 2>&1; then exit 1; fi
[[ "$(WINSHOT_SIGN_IDENTITY=BBB DEVELOPER_ID_APP=CCC ./signing-identity.sh)" == CCC ]]
listing+=$'\n3) CCC "Developer ID Application: Example"'
if ./signing-identity.sh >/dev/null 2>&1; then exit 1; fi
listing='1) CCC "Developer ID Application: Example"'
[[ "$(./signing-identity.sh)" == CCC ]]
listing+=$'\n2) AAA "Apple Development: Example"'
[[ "$(./signing-identity.sh)" == AAA ]]
listing='1) DDD "WinShot X Local Code Signing"'
[[ "$(./signing-identity.sh)" == DDD ]]
listing='0 valid identities found'
if ./signing-identity.sh >/dev/null 2>&1; then exit 1; fi

codesign() { printf 'designated => %s\n' "$requirement" >&2; }
export -f codesign
export requirement='identifier "com.kalvoe.winshotx" and anchor apple generic and certificate leaf[subject.CN] = "Apple Development: Example"'
[[ "$(./signing-identity.sh --check-app fixture.app)" == "$requirement" ]]
requirement='identifier "com.kalvoe.winshotx" and certificate root = H"1234"'
[[ "$(./signing-identity.sh --check-app fixture.app)" == "$requirement" ]]
for invalid in 'cdhash H"abcd"' 'identifier "com.example.other" and certificate root = H"1234"' 'identifier "com.kalvoe.winshotx"'; do
    requirement="$invalid"
    if ./signing-identity.sh --check-app fixture.app >/dev/null 2>&1; then exit 1; fi
done
echo "Signing identity checks passed."
