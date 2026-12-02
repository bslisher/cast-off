#!/bin/bash
# Compiles and runs Cast Off's deterministic Swift unit tests.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

swiftc -swift-version 5 \
    -target "$(uname -m)-apple-macos13.0" \
    -framework AppKit \
    -framework DiskArbitration \
    -framework IOKit \
    -framework Security \
    Sources/Models.swift \
    Sources/Subprocess.swift \
    Sources/Parsers.swift \
    Sources/ProcessInspector.swift \
    Sources/DiskArbitrationBackend.swift \
    Sources/EjectEngine.swift \
    Tests/UnitTests.swift \
    -o "$TMP/CastOffUnitTests"

"$TMP/CastOffUnitTests"
