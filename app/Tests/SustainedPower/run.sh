#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -swift-version 5 -o "$out/test" "$here/main.swift" \
    "$here/../../Sources/Core/SustainedFramePolicy.swift" "$here/../../Sources/Core/SustainedLoadPolicy.swift"
"$out/test"
