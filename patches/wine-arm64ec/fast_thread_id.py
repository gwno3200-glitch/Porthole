#!/usr/bin/env python3
"""Use the x64 TEB read for GetCurrentThreadId in the pinned Wine pack."""

import hashlib
from pathlib import Path
import sys


BASE = "e240dccdea46b4e2f8d73a2105da971c57ab17cc7cc3aa01f53856582307210d"
PATCHED = "50c52a8532df03f6d6a9198226fa14e992369423442a97e86a8092195ef2f9c5"
X64_OFFSET = 0x509A0  # GetCurrentThreadId, .hexpthk RVA = file offset
ORIGINAL = bytes.fromhex("48 8b c4 48 89 58 20 55 5d e9 56 ea fd ff")
# mov eax, gs:[48h]; ret; nop (TEB.ClientId.UniqueThread, low DWORD).
X64 = bytes.fromhex("65 8b 04 25 48 00 00 00 c3 0f 1f 44 00 00")


def stage(path: Path) -> None:
    image = path.read_bytes()
    digest = hashlib.sha256(image).hexdigest()
    if digest == PATCHED:
        return
    end = X64_OFFSET + len(ORIGINAL)
    if digest != BASE or image[X64_OFFSET:end] != ORIGINAL:
        raise SystemExit(f"{path}: unexpected ARM64EC kernel32.dll ({digest})")
    # The ARM64EC entry (0x2f404), export and CHPE redirection stay intact.
    result = image[:X64_OFFSET] + X64 + image[end:]
    if hashlib.sha256(result).hexdigest() != PATCHED:
        raise SystemExit(f"{path}: GetCurrentThreadId overlay digest mismatch")
    pending = path.with_suffix(".dll.staged")
    pending.write_bytes(result)
    pending.chmod(path.stat().st_mode & 0o777)
    pending.replace(path)
    print(f"{path}: installed x64 GetCurrentThreadId")


if __name__ == "__main__":
    stage(Path(sys.argv[1]))
