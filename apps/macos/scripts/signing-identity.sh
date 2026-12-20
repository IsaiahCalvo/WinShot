#!/bin/bash
set -euo pipefail

# Ad hoc signatures tie Screen Recording consent to one exact binary.
# Prefer a stable local identity and never guess between development teams.
if [[ -n "${DEVELOPER_ID_APP:-${WINSHOT_SIGN_IDENTITY:-}}" ]]; then
    printf '%s\n' "${DEVELOPER_ID_APP:-$WINSHOT_SIGN_IDENTITY}"
    exit 0
fi

identities="$(security find-identity -v -p codesigning | awk '/"Apple Development: / {print $2}' | sort -u)"
if [[ "$identities" == *$'\n'* ]]; then
    echo "Multiple Apple Development identities. Set WINSHOT_SIGN_IDENTITY to choose one." >&2
    exit 1
fi
if [[ -z "$identities" ]]; then
    echo "No Apple Development identity. Ad hoc builds may need Screen Recording access again after each update." >&2
fi
printf '%s\n' "${identities:--}"
