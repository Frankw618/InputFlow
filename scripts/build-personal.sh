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
if [[ -z "$identity" && -d /Applications/InputFlow.app ]]; then
    certificates="$(mktemp -d "${TMPDIR:-/tmp}/inputflow-certificates.XXXXXX")"
    trap 'rm -rf "$certificates"' EXIT
    /usr/bin/codesign -d --extract-certificates="$certificates/cert" /Applications/InputFlow.app
    identity="$(/usr/bin/openssl x509 -inform DER -in "$certificates/cert0" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
    if ! awk -v identity="$identity" '$2 == identity { found=1 } END { exit !found }' <<< "$identities"; then
        echo "The installed app's signing identity is unavailable. Select an existing identity with INPUTFLOW_SIGNING_IDENTITY." >&2
        exit 1
    fi
fi
if [[ -z "$identity" ]]; then
    identity="$(awk '/"Apple Development:/ { print $2; exit }' <<< "$identities")"
fi
if [[ -z "$identity" ]]; then
    echo "An existing Apple Development signing identity is required." >&2
    exit 1
fi

# Remove public certificate copies before exec replaces the shell and its trap.
if [[ -n "${certificates:-}" ]]; then rm -rf "$certificates"; trap - EXIT; fi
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
