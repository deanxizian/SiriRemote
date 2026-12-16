#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source "../../script/build_settings.sh"

PINNED_OPUS_PREFIX="$(../../dist/build-opus.sh)"
OPUS_PREFIX="${SIRIREMOTE_OPUS_PREFIX:-$PINNED_OPUS_PREFIX}"
OPUS_STATIC="$OPUS_PREFIX/lib/libopus.a"
SDK_PATH="$(xcrun --show-sdk-path --sdk macosx)"
MACOS_MIN="${SIRIREMOTE_MACOS_MIN:-13.0}"
ARCH="$(uname -m)"
TARGET="$ARCH-apple-macosx$MACOS_MIN"
MODULE_CACHE="/private/tmp/srm-router-module-cache"
mkdir -p "$MODULE_CACHE"
export CLANG_MODULE_CACHE_PATH="$MODULE_CACHE"

[ -f "$OPUS_STATIC" ] || {
    echo "static libopus not found: $OPUS_STATIC" >&2
    echo "install it first: brew install opus" >&2
    exit 1
}

clang -c -O2 -Wall -Wextra -Werror \
    -isysroot "$SDK_PATH" \
    -mmacosx-version-min="$MACOS_MIN" \
    SiriRemoteMicRingWriter.c \
    -o SiriRemoteMicRingWriter.o

swiftc \
    -warnings-as-errors \
    -sdk "$SDK_PATH" \
    -target "$TARGET" \
    -import-objc-header router_shim.h \
    -I"$OPUS_PREFIX/include" \
    "$OPUS_STATIC" \
    ../OpusVoiceDecoder.swift RemoteVoiceSource.swift VoiceStreamGuard.swift \
    VoiceFrameParser.swift VoiceSequenceTracker.swift PklgTailReader.swift \
    SiriRemoteMicRouter.swift SiriRemoteMicRingWriter.o \
    -o SiriRemoteAudioRouter

if [ "${SIRIREMOTE_COMPILE_ONLY:-0}" != "1" ]; then
    sign_component SiriRemoteAudioRouter
fi

swiftc \
    -warnings-as-errors \
    -sdk "$SDK_PATH" \
    -target "$TARGET" \
    RemoteVoiceSource.swift VoiceStreamGuard.swift \
    VoiceFrameParser.swift VoiceSequenceTracker.swift PklgTailReader.swift test_parser.swift \
    -o test_parser

./test_parser "$PWD/SiriRemoteAudioRouter"
echo "router build: PASS"
