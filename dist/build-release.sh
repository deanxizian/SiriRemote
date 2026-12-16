#!/bin/bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."

ROOT="$PWD"
# Only the maintainer's identities and trusted timestamps are valid for release.
unset SIRIREMOTE_SIGN_IDENTITY SIRIREMOTE_INSTALLER_SIGN_IDENTITY SIRIREMOTE_COMPILE_ONLY
export SIRIREMOTE_CODESIGN_TIMESTAMP=secure
source script/build_settings.sh
VERSION="${1:-$SOURCE_VERSION}"
BUILD_NUMBER="${SIRIREMOTE_BUILD_NUMBER:-$SOURCE_BUILD}"
APP_STAGE="$ROOT/dist/build/staging/SiriRemote.app"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || {
    echo "usage: dist/build-release.sh [numeric-version]" >&2
    exit 2
}

require_identity codesigning "$STABLE_SIGN_IDENTITY"
require_identity basic "$STABLE_INSTALLER_IDENTITY"

(cd SiriRemoteCore && swift test)
bash script/test_button_events.sh
bash script/test_input_replay.sh
bash script/test_config_store.sh
bash script/test_uninstall_paths.sh
bash script/test_voice_coordinator.sh
bash script/test_capture_bootstrap.sh
bash script/test_capture_service.sh
(cd app && ./build.sh)
(cd mic/captured && ./build.sh)
(
    cd app
    SIRIREMOTE_VERSION="$VERSION" \
    SIRIREMOTE_BUILD_NUMBER="$BUILD_NUMBER" \
    SIRIREMOTE_APP_BUNDLE_PATH="$APP_STAGE" \
        ./create_app_bundle.sh
)
(cd mic && ./build-test.sh)
(cd mic/router && ./build.sh)
(
    cd mic/driver
    SIRIREMOTE_VERSION="$VERSION" SIRIREMOTE_BUILD_NUMBER="$BUILD_NUMBER" ./build.sh
)

SIRIREMOTE_APP_PATH="$APP_STAGE" dist/package.sh "$VERSION"
dist/audit-package.sh "$VERSION"
echo "✓ SiriRemote local release build complete"
