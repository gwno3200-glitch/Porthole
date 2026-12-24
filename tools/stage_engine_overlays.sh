#!/bin/bash
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
stage="$1"
"$here/tools/stage_media_overlay.sh" "$stage"
python3 "$here/patches/wine-arm64ec/fast_thread_id.py" "$stage/kernel32.dll"
