#!/bin/bash
# Check incremental summaries across append, truncation and log rotation.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swiftc -swift-version 5 -o "$OUT/test" "$HERE/main.swift" "$HERE/../../Runtime/LogSummary.swift"
"$OUT/test"
