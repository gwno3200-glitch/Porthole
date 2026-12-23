#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
out="${1:?Usage: build-fixture.sh OUTPUT_DIRECTORY}"
mkdir -p "$out"

ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i testsrc2=size=1920x1080:rate=60 \
    -f lavfi -i sine=frequency=440:sample_rate=48000 \
    -t 6 -pix_fmt yuv420p -c:v libx264 -preset veryfast -b:v 1800k -g 60 \
    -c:a aac -b:a 320k -ac 2 -movflags +faststart "$out/clip.mp4"
python3 - "$out" <<'PY'
from pathlib import Path
import sys

directory = Path(sys.argv[1])
clip = (directory / "clip.mp4").read_bytes()
(directory / "sharedassets1.resource").write_bytes(b"\xa5" * 4096 + clip + b"\x5a" * 32)
PY

"${MINGW_CC:-x86_64-w64-mingw32-clang}" -Wall -Wextra -Werror -O2 \
    "$here/reader.c" -o "$out/reader.exe" -lmfplat -lmfreadwrite -lmfuuid -lole32 -ld3d11
