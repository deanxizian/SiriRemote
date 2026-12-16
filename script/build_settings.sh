#!/bin/bash
# Sourced by build tools only. Installed scripts verify the product independently.
SOURCE_INFO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/app/Info.plist"
SOURCE_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$SOURCE_INFO")"
SOURCE_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw "$SOURCE_INFO")"
STABLE_SIGN_IDENTITY="Developer ID Application: ZIAN XI (96M7FW2XLU)"
STABLE_INSTALLER_IDENTITY="Developer ID Installer: ZIAN XI (96M7FW2XLU)"
SIGN_IDENTITY="${SIRIREMOTE_SIGN_IDENTITY:-$STABLE_SIGN_IDENTITY}"
INSTALLER_SIGN_IDENTITY="${SIRIREMOTE_INSTALLER_SIGN_IDENTITY:-$STABLE_INSTALLER_IDENTITY}"

case "${SIRIREMOTE_CODESIGN_TIMESTAMP:-none}" in
    none) CODE_SIGN_TIMESTAMP_ARGS=(--timestamp=none) ;;
    secure) CODE_SIGN_TIMESTAMP_ARGS=(--timestamp) ;;
    *) echo "SIRIREMOTE_CODESIGN_TIMESTAMP must be 'none' or 'secure'" >&2; exit 2 ;;
esac

require_identity() {
    local identities
    identities="$(/usr/bin/security find-identity -v -p "$1")" || return 1
    /usr/bin/grep -Fq "\"$2\"" <<< "$identities" || {
        echo "Required signing identity unavailable: $2" >&2
        return 1
    }
}

sign_component() {
    local target="$1"
    shift
    require_identity codesigning "$SIGN_IDENTITY"
    /usr/bin/codesign --force --options runtime "${CODE_SIGN_TIMESTAMP_ARGS[@]}" \
        --sign "$SIGN_IDENTITY" "$@" "$target"
    /usr/bin/codesign --verify --strict "$target"
}
