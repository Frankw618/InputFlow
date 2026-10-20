#!/bin/bash
set -euo pipefail

# The pinned upstream script selects the signing identity by its display name.
# Local keychains can contain multiple valid certificates with that same name.
# Use Xcode's unambiguous identity hash and make an upstream signing failure fatal.
export EXPANDED_CODE_SIGN_IDENTITY_NAME="${EXPANDED_CODE_SIGN_IDENTITY:?Missing signing identity}"
resources="$BUILT_PRODUCTS_DIR/LaunchAtLogin_LaunchAtLogin.bundle/Contents/Resources"
/bin/bash -e "$resources/copy-helper-swiftpm.sh"

/usr/bin/codesign --verify --strict --verbose=2 \
    "$BUILT_PRODUCTS_DIR/$CONTENTS_FOLDER_PATH/Library/LoginItems/LaunchAtLoginHelper.app"
