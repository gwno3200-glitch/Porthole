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
    # Stage the requested entitlements on Mach-O binaries for the sideloader
    # to read. SideStore must still sign with a matching provisioning profile.
    while IFS= read -r -d '' component; do
        case "$component" in
            */F4MemoryHost.appex)
                codesign --force --sign - --entitlements "$here/app/MemoryHost/MemoryHost.entitlements" --generate-entitlement-der "$component" ;;
            *) codesign --force --sign - "$component" ;;
        esac
    done < <(find "$bundle" -depth \( -name '*.framework' -o -name '*.appex' -o -name '*.dylib' \) -print0)
    codesign --force --sign - --entitlements "$here/app/F4.entitlements" --generate-entitlement-der "$bundle"
    codesign --verify --deep --strict "$bundle"
    codesign -d --entitlements :- "$bundle" > "$w/app-entitlements.plist"
    test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.kernel.increased-memory-limit' "$w/app-entitlements.plist")" = true
fi
case "$out" in /*) dest="$out" ;; *) dest="$PWD/$out" ;; esac
rm -f "$dest"
if [ "$mode" = --sidestore ]; then
    ( cd "$w" && zip -q -r -X -y "$dest" Payload )
else
    ( cd "$w" && zip -q -r -X "$dest" Payload )
fi
ls -l "$out"; shasum -a 256 "$out"
