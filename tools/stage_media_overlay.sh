#!/bin/bash
# Install the ARM64EC media modules after unpacking the pinned base engine.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
stage="$1"
overlay="$here/patches/media-arm64ec"

(cd "$overlay" && shasum -a 256 -c SHA256SUMS)
if (cd "$stage" && shasum -a 256 -c "$overlay/SHA256SUMS" >/dev/null 2>&1); then
    exit 0
fi

(cd "$stage" && shasum -a 256 -c "$overlay/BASE-SHA256SUMS")
cp "$overlay/mfreadwrite.dll" "$overlay/winegstreamer.dll" "$stage/"
(cd "$stage" && shasum -a 256 -c "$overlay/SHA256SUMS")
