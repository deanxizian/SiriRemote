#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/siriremote-input-test.XXXXXX)"
trap '/bin/rm -rf "$work"' EXIT
fixtures=script/input_replay
clang -Wall -Werror -Iapp -c "$fixtures/Replay.c" -o "$work/replay.o"
clang -Wall -Werror -Iapp -c "$fixtures/Devices.c" -o "$work/devices.o"
swiftc -warnings-as-errors -Xcc -I"$PWD/app" \
    -import-objc-header "$fixtures/Replay.h" "$fixtures/TouchReplay.swift" \
    "$fixtures/main.swift" app/RemoteDetector.swift app/RemoteInputHandler.swift \
    app/MediaKeyInterceptor.swift app/TouchHandler.swift SiriRemoteCore/Sources/SiriRemoteCore/*.swift \
    "$work/replay.o" "$work/devices.o" -o "$work/input-replay"
"$work/input-replay"
