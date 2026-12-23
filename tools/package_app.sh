#!/bin/bash
# Zip the built (unsigned) .app into an IPA, dropping external-drive junk (._* AppleDouble files, .DS_Store) and any stale signature,
# and removing Microsoft's Visual C++ DLLs (the app downloads them instead) and the builder's user name from the source paths the compilers recorded (tools/scrub_paths.py; the .app itself is not touched).
# usage: tools/package_app.sh <path/to/App.app> <out.ipa> [--sidestore]
set -eu
app="$1"; out="$2"
mode="${3:-}"
case "$mode" in ''|--sidestore) ;; *) echo "Unknown packaging mode: $mode" >&2; exit 2 ;; esac
here="$(cd "$(dirname "$0")/.." && pwd)"
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
mkdir "$w/Payload"; cp -R "$app" "$w/Payload/"
find "$w" \( -name '._*' -o -name '.DS_Store' \) -delete
rm -rf "$w"/Payload/*.app/_CodeSignature
# Microsoft's Visual C++ DLLs are not ours to put in an IPA: the app downloads them from Microsoft (VCRuntimeInstaller). A private test build can keep
# them with F4_BUNDLE_VCRUNTIME=1.
[ "${F4_BUNDLE_VCRUNTIME:-0}" = 1 ] || find "$w"/Payload/*.app/x86_64-vcruntime -name '*.dll' -delete 2>/dev/null || true
"$(dirname "$0")/scrub_paths.py" "$w/Payload" ${SCRUB_ALLOW:+--allow "$SCRUB_ALLOW"} ${SCRUB_STRICT:+--strict}
if [ "$mode" = --sidestore ]; then
    bundle="$w/Payload/$(basename "$app")"
    entitlement=com.apple.developer.kernel.increased-memory-limit
    # Match the memory IPA's requested capability. SideStore supplies the
    # signing identity and the other entitlements from its provisioning profiles.
    python3 - "$here/app/F4.entitlements" "$w/sidestore-entitlements.plist" "$entitlement" <<'PY'
import plistlib
import sys

source, destination, entitlement = sys.argv[1:]
with open(source, "rb") as f:
    if plistlib.load(f).get(entitlement) is not True:
        raise SystemExit(f"Expected {entitlement} in app/F4.entitlements")
with open(destination, "wb") as f:
    plistlib.dump({entitlement: True}, f)
PY
    while IFS= read -r -d '' component; do
        codesign --force --sign - "$component"
    done < <(find "$bundle" -depth \( -name '*.framework' -o -name '*.appex' -o -name '*.dylib' \) -print0)
    codesign --force --sign - --entitlements "$w/sidestore-entitlements.plist" --generate-entitlement-der "$bundle"
    codesign --verify --deep --strict "$bundle"
    codesign -d --entitlements :- "$bundle" > "$w/app-entitlements.plist"
    test "$(/usr/libexec/PlistBuddy -c "Print :$entitlement" "$w/app-entitlements.plist")" = true
fi
case "$out" in /*) dest="$out" ;; *) dest="$PWD/$out" ;; esac
rm -f "$dest"
if [ "$mode" = --sidestore ]; then
    ( cd "$w" && zip -q -r -X -y "$dest" Payload )
else
    ( cd "$w" && zip -q -r -X "$dest" Payload )
fi
ls -l "$out"; shasum -a 256 "$out"
