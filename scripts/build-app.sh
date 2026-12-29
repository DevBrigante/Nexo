#!/bin/bash
# Assembles dist/Nexo.app. Never writes over an existing binary (macOS would kill the running service).
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    echo "build-app: $1" >&2
    exit 1
}

# The release has its own folder: sharing one with the debug build recompiles SwiftTerm at every switch.
release=".build/app"
swift build --disable-sandbox --scratch-path "$release" -c release
BIN=$(swift build --disable-sandbox --scratch-path "$release" -c release --show-bin-path)

license="Vendor/SwiftTerm/LICENSE"
[ -f "$license" ] || fail "SwiftTerm license not found at $license"

mkdir -p dist
staging=$(mktemp -d dist/.staging.XXXXXX)
trap 'rm -rf "$staging"' EXIT

app="$staging/Nexo.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$BIN/Nexo" "$BIN/nexo-service" "$app/Contents/MacOS/"
cp scripts/Info.plist "$app/Contents/Info.plist"
cp -R Sources/NexoUI/Resources/Fonts "$app/Contents/Resources/Fonts"
for bundle in "$BIN"/*.bundle; do
    [ -d "$bundle" ] || continue
    # Ours only has the fonts, which are already in Resources.
    [ "$(basename "$bundle")" = Nexo_NexoUI.bundle ] && continue
    cp -R "$bundle" "$app/Contents/Resources/"
done
cp "$license" "$app/Contents/Resources/Fonts/SwiftTerm-LICENSE.txt"

# Removes the linker signature before signing.
codesign --remove-signature "$app/Contents/MacOS/nexo-service"
codesign --remove-signature "$app/Contents/MacOS/Nexo"
# With the hardened runtime and no entitlement, macOS keeps the libraries of others out of both.
codesign -s - --options runtime "$app/Contents/MacOS/nexo-service"
codesign -s - --options runtime "$app"
codesign --verify --strict "$app"

"$app/Contents/MacOS/Nexo" --check-resources || fail "missing resources in the assembled app"
checked=0
bash scripts/check-protection.sh "$app" || checked=$?
case "$checked" in
    0) ;;
    75) fail "the socket of the assembled app could not be checked here; the previous one was kept" ;;
    *) fail "the assembled app is not protected; the previous one was kept" ;;
esac
bash scripts/check-signals.sh "$app" ||
    fail "the service of the assembled app does not end when asked to; the previous one was kept"

target="dist/Nexo.app"
if [ -e "$target" ]; then
    old=$(mktemp -d dist/.old.XXXXXX)
    mv "$target" "$old/Nexo.app"
    if ! mv "$app" "$target"; then
        mv "$old/Nexo.app" "$target"
        rmdir "$old"
        fail "could not install the new app; the previous one was kept"
    fi
    rm -rf "$old"
else
    mv "$app" "$target"
fi
echo "built: $target"
