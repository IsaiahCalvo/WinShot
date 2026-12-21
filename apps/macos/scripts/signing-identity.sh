#!/bin/bash
set -euo pipefail

if [[ "${1:-}" == "--check-app" ]]; then
    requirement="$(codesign -dr - "$2" 2>&1 | sed -n 's/^designated => //p')"
    if [[ "$requirement" != *'identifier "com.kalvoe.winshotx"'* ||
          "$requirement" != *'certificate '* || "$requirement" == *cdhash* ]]; then
        echo "WinShot X requires a certificate-based designated requirement." >&2
        exit 1
    fi
    printf '%s\n' "$requirement"
    exit 0
fi

identity="${DEVELOPER_ID_APP:-${WINSHOT_SIGN_IDENTITY:-}}"
if [[ -n "$identity" ]]; then
    if [[ "$identity" == - ]]; then
        echo "Ad hoc signing cannot be used for an installable WinShot X build." >&2
        exit 1
    fi
    printf '%s\n' "$identity"
    exit 0
fi

# Prefer local development signing. A Developer ID release can select its
# identity explicitly. Reuse a dedicated, trusted local identity if available.
listing="$(security find-identity -v -p codesigning)"
for name in 'Apple Development: ' 'Developer ID Application: ' 'WinShot X Local Code Signing"'; do
    identities="$(awk -v name="\"$name" 'index($0, name) {print $2}' <<< "$listing" | sort -u)"
    if [[ "$identities" == *$'\n'* ]]; then
        echo "Multiple matching signing identities. Set WINSHOT_SIGN_IDENTITY to choose one." >&2
        exit 1
    fi
    if [[ -n "$identities" ]]; then
        printf '%s\n' "$identities"
        exit 0
    fi
done
echo "No valid signing identity. Install an Apple signing identity or set WINSHOT_SIGN_IDENTITY to a persistent, trusted local code-signing identity." >&2
exit 1
