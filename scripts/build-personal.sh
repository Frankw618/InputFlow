#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${1:-Release}"
action="${2:-build}"
case "$configuration:$action" in
    Debug:build|Debug:test|Release:build) ;;
    *) echo "Usage: $0 [Debug|Release] [build|test]" >&2; exit 2 ;;
esac

# Reuse one existing local identity; never create a certificate or contact a
# provisioning service. The override can select another existing identity.
identities="$(security find-identity -v -p codesigning)"
identity="${INPUTFLOW_SIGNING_IDENTITY:-}"
# Run extraction in a subshell so cleanup owns exactly the directory it made.
installed_identity() (
    set -euo pipefail
    # EXIT may run after local variables are destroyed on macOS Bash 3.
    # This assignment is confined to this subshell, including its EXIT trap.
    directory="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/inputflow-certificates.XXXXXX")" || exit 1
    readonly directory
    [[ -n "$directory" && -d "$directory" && ! -L "$directory" ]] || exit 1
    trap '/bin/rm -f -- "$directory"/cert[0-9]*; /bin/rmdir "$directory"' EXIT
    /usr/bin/codesign -d --extract-certificates="$directory/cert" /Applications/InputFlow.app
    /usr/bin/openssl x509 -inform DER -in "$directory/cert0" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':'
)

if [[ -z "$identity" && -d /Applications/InputFlow.app ]]; then
    identity="$(installed_identity)"
elif [[ -z "$identity" ]]; then
    identity="$(awk '/"Apple Development:/ { print $2; exit }' <<< "$identities")"
fi
identity="$(printf '%s' "$identity" | tr '[:lower:]' '[:upper:]')"
if [[ ! "$identity" =~ ^[A-F0-9]{40}$ ]] ||
   ! awk -v identity="$identity" '$2 == identity { found=1 } END { exit !found }' <<< "$identities"; then
    echo "Select an existing signing certificate by hash with INPUTFLOW_SIGNING_IDENTITY." >&2
    exit 1
fi

exec xcodebuild \
    -project "$root/Input Source Pro.xcodeproj" \
    -scheme "Input Source Pro" \
    -configuration "$configuration" \
    -destination "platform=macOS,arch=arm64" \
    -derivedDataPath "${INPUTFLOW_DERIVED_DATA_PATH:-$root/build}" \
    -clonedSourcePackagesDirPath "$root/build/packages" \
    -onlyUsePackageVersionsFromResolvedFile \
    -skipPackageUpdates \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$identity" \
    "$action"
