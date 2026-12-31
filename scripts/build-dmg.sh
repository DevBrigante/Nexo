#!/bin/bash
# Packages a verified production Nexo.app into an open (unencrypted) UDZO DMG with an Aplicativos symlink
# and scans the resulting DMG before moving it into place.
#
# Usage:
#   scripts/build-dmg.sh [<path/to/Nexo.app> [<output.dmg>]]
set -euo pipefail
export LC_ALL=C

cd "$(dirname "$0")/.."

fail() {
    echo "build-dmg: $1" >&2
    exit 1
}

[ $# -le 2 ] || fail "usage: build-dmg.sh [<Nexo.app> [<output.dmg>]]"

app=${1:-dist/Nexo.app}
[ -d "$app" ] && [ ! -L "$app" ] || fail "production app bundle not found"

channel=$(plutil -extract NexoChannel raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
[ "$channel" = production ] || fail "DMG packaging is restricted to the production channel (got: ${channel:-none})"
identifier=$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
[ "$identifier" = local.nexo.desktop ] || fail "unexpected bundle identifier: ${identifier:-none}"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
build=$(plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
[ -n "$version" ] && [ -n "$build" ] || fail "missing version metadata in Info.plist"

output=${2:-"dist/Nexo-${version}-build${build}.dmg"}
output_dir=$(dirname "$output")
mkdir -p "$output_dir"

codesign --verify --strict --deep "$app" || fail "app code signature verification failed"
bash scripts/check-protection.sh "$app" || fail "app failed protection checks"

work=$(mktemp -d "${TMPDIR:-/tmp}/nexo-dmg-build.XXXXXX")
chmod 0700 "$work"
trap 'rm -rf "$work"' EXIT

stage="$work/stage"
mkdir -p "$stage"
/usr/bin/ditto "$app" "$stage/Nexo.app"

# Refuse any external symlink inside the staging folder before running recursive xattr cleanup.
/usr/bin/python3 - "$stage" <<'PY' || fail "external symlink found in staging directory"
import os, pathlib, sys
root = pathlib.Path(sys.argv[1]).resolve()
for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    current = pathlib.Path(dirpath)
    for name in list(dirnames) + list(filenames):
        entry = current / name
        if entry.is_symlink():
            target = pathlib.Path(os.readlink(entry))
            resolved = (entry.parent / target).resolve() if not target.is_absolute() else target.resolve()
            try:
                resolved.relative_to(root)
            except ValueError:
                sys.exit(1)
PY

# Clear extended attributes without following symlinks BEFORE creating the /Applications symlink.
/usr/bin/xattr -crs "$stage"
ln -s /Applications "$stage/Aplicativos"

tmp_dmg="$work/Nexo.dmg"
/usr/bin/hdiutil create \
    -volname "Nexo $version" \
    -srcfolder "$stage" \
    -ov -format UDZO \
    "$tmp_dmg" >/dev/null || fail "hdiutil create failed"

/usr/bin/python3 scripts/scan-dmg.py "$tmp_dmg" || fail "DMG failed pre-release scan"

mv "$tmp_dmg" "$output"
dmg_sha=$(shasum -a 256 "$output" | awk '{print $1}')
printf '%s  %s\n' "$dmg_sha" "$(basename "$output")" >"${output}.sha256"
echo "built: $output ($dmg_sha)"
