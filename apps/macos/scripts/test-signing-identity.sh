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
[[ "$(WINSHOT_SIGN_IDENTITY=- ./signing-identity.sh)" == - ]]
[[ "$(WINSHOT_SIGN_IDENTITY=BBB DEVELOPER_ID_APP=CCC ./signing-identity.sh)" == CCC ]]
listing='1) CCC "Developer ID Application: Example"'
[[ "$(./signing-identity.sh 2>/dev/null)" == - ]]
echo "Signing identity checks passed."
