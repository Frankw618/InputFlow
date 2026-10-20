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
identity="${ISP_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/ { print $2; exit }')}"
if [[ -z "$identity" ]]; then
    echo "An existing Apple Development signing identity is required." >&2
    exit 1
fi

exec xcodebuild \
    -project "$root/Input Source Pro.xcodeproj" \
    -scheme "Input Source Pro" \
    -configuration "$configuration" \
    -destination "platform=macOS,arch=arm64" \
    -derivedDataPath "$root/build" \
    -clonedSourcePackagesDirPath "$root/build/packages" \
    -onlyUsePackageVersionsFromResolvedFile \
    -skipPackageUpdates \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$identity" \
    "$action"
