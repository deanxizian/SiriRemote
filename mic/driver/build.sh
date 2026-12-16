#!/bin/bash
# Build the "Siri Remote Mic" CoreAudio HAL plug-in (an AudioServerPlugIn bundle).
# No Xcode project needed — a HAL plug-in is just a bundle with a compiled dylib.
set -euo pipefail
umask 022
cd "$(dirname "$0")"
source "../../script/build_settings.sh"

SDK="$(xcrun --show-sdk-path --sdk macosx)"
DRIVER="SiriRemoteAudio.driver"
EXE="SiriRemoteAudio"
CAPTURE_APP="SiriRemoteMicCaptureTest.app"
MACOS_MIN="${SIRIREMOTE_MACOS_MIN:-13.0}"
DRIVER_VERSION="${SIRIREMOTE_VERSION:-$SOURCE_VERSION}"
BUILD_NUMBER="${SIRIREMOTE_BUILD_NUMBER:-$SOURCE_BUILD}"
if ! [[ "$DRIVER_VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "invalid SIRIREMOTE_VERSION: $DRIVER_VERSION" >&2
    exit 2
fi
if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "invalid SIRIREMOTE_BUILD_NUMBER: $BUILD_NUMBER" >&2
    exit 2
fi

rm -rf "$DRIVER"
rm -rf "$CAPTURE_APP"
mkdir -p "$DRIVER/Contents/MacOS"
mkdir -p "$CAPTURE_APP/Contents/MacOS"
cp Info.plist "$DRIVER/Contents/Info.plist"
cp CaptureTest-Info.plist "$CAPTURE_APP/Contents/Info.plist"
chmod 644 "$DRIVER/Contents/Info.plist" "$CAPTURE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $DRIVER_VERSION" \
    "$DRIVER/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" \
    "$DRIVER/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $MACOS_MIN" \
    "$DRIVER/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MACOS_MIN" \
        "$DRIVER/Contents/Info.plist"

clang -bundle -O2 \
    -Wall -Wextra -Werror \
    -isysroot "$SDK" \
    -mmacosx-version-min="$MACOS_MIN" \
    SiriRemoteMic.c \
    -framework CoreFoundation -framework CoreAudio -framework Accelerate \
    -o "$DRIVER/Contents/MacOS/$EXE"

clang -O2 -Wall -Wextra -Werror srm_capture_test.c \
    -framework CoreFoundation -framework CoreAudio \
    -o "$CAPTURE_APP/Contents/MacOS/SiriRemoteMicCaptureTest"
clang -O2 -Wall -Wextra -Werror srm_usage_monitor.c \
    -framework CoreFoundation -framework CoreAudio \
    -o srm_usage_monitor
clang -O2 -Wall -Wextra -Werror srm_notify_listener.c -o srm_notify_listener
clang -O2 -Wall -Wextra -Werror srm_driver_contract_test.c \
    -framework CoreFoundation -framework CoreAudio \
    -o srm_driver_contract_test
clang -O2 -Wall -Wextra -Werror -isysroot "$SDK" srm_io_sim.c \
    -framework CoreFoundation -framework CoreAudio \
    -o srm_io_sim

if [ "${SIRIREMOTE_COMPILE_ONLY:-0}" != "1" ]; then
    sign_component "$DRIVER"
    # The standalone microphone test is never shipped. Fail closed for it too.
    capture_identity="${SRM_CAPTURE_SIGN_IDENTITY:-$SIGN_IDENTITY}"
    require_identity codesigning "$capture_identity"
    /usr/bin/codesign --force --sign "$capture_identity" "$CAPTURE_APP"
fi
echo "✓ built $DRIVER"
"./srm_driver_contract_test" "$DRIVER/Contents/MacOS/$EXE"
# coreaudiod-style IO simulation: proves stereo ReadInput continuity, idempotency under a second
# client, resync recovery, clean silence with no A2854 producer, and no unrelated-source leakage.
"./srm_io_sim" "$DRIVER/Contents/MacOS/$EXE"
# Instrument both sides: these regressions never contact coreaudiod or production IPC.
LIFECYCLE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/siriremote-hal-test.XXXXXX")"
trap '/bin/rm -rf "$LIFECYCLE_DIR"' EXIT
clang -bundle -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    SiriRemoteMic.c \
    -framework CoreFoundation -framework CoreAudio -framework Accelerate \
    -o "$LIFECYCLE_DIR/SiriRemoteAudio"
clang -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    srm_lifecycle_test.c -framework CoreFoundation -framework CoreAudio \
    -o "$LIFECYCLE_DIR/srm_lifecycle_test"
"$LIFECYCLE_DIR/srm_lifecycle_test" "$LIFECYCLE_DIR/SiriRemoteAudio"
echo "system installation is owned by the verified packages in ../../dist"
