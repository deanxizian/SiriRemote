#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/siriremote-config.XXXXXX)"
trap '/bin/rm -rf "$work"' EXIT
swiftc -warnings-as-errors -strict-concurrency=complete \
    app/ConfigStore.swift app/ConfigFileWatcher.swift app/Localization.swift \
    SiriRemoteCore/Sources/SiriRemoteCore/*.swift script/test_config_store.swift \
    -o "$work/config-tests"
"$work/config-tests" "$work"
