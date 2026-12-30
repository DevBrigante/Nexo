#!/bin/bash
# Assembles the app of each channel in dist: production, staging or debug, the last one when none is asked for. All of them have
# the same programs, built once, and differ only in the Info.plist, the name and the signature. Either all of them take their
# places in dist or none does.
# Never writes over an existing binary (macOS would kill the running service).
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    echo "build-app: $1" >&2
    exit 1
}

[ $# -gt 0 ] || set -- debug

license="Vendor/SwiftTerm/LICENSE"
[ -f "$license" ] || fail "SwiftTerm license not found at $license"

mkdir -p dist
staging=$(mktemp -d dist/.staging.XXXXXX)
trap 'rm -rf "$staging"' EXIT

# Before the build, which takes minutes.
build=$(bash scripts/build-number.sh)
for channel in "$@"; do
    # Only a name that the script knows gets into a path.
    plist=$(bash scripts/info-plist.sh "$channel" "$build")
    [ ! -e "$staging/$channel.plist" ] || fail "channel asked for twice: $channel"
    printf '%s\n' "$plist" >"$staging/$channel.plist"
done

# The release has its own folder: sharing one with the debug build recompiles SwiftTerm at every switch.
release=".build/app"
swift build --disable-sandbox --scratch-path "$release" -c release
BIN=$(swift build --disable-sandbox --scratch-path "$release" -c release --show-bin-path)

# assemble <channel>: the app stays in the staging folder, signed and checked, and its name goes to `names`.
names=()
assemble() {
    local channel=$1 name app bundle checked=0
    name=$(plutil -extract CFBundleName raw -o - "$staging/$channel.plist")
    app="$staging/$name.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$BIN/Nexo" "$BIN/nexo-service" "$BIN/nexo-mcp" "$BIN/nexo-cli" "$app/Contents/MacOS/"
    cp "$staging/$channel.plist" "$app/Contents/Info.plist"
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
    codesign --remove-signature "$app/Contents/MacOS/nexo-mcp"
    codesign --remove-signature "$app/Contents/MacOS/nexo-cli"
    codesign --remove-signature "$app/Contents/MacOS/Nexo"
    # With the hardened runtime and no entitlement, macOS keeps the libraries of others out of all of them.
    codesign -s - --options runtime "$app/Contents/MacOS/nexo-service"
    codesign -s - --options runtime "$app/Contents/MacOS/nexo-mcp"
    codesign -s - --options runtime "$app/Contents/MacOS/nexo-cli"
    codesign -s - --options runtime "$app"
    codesign --verify --strict "$app"

    "$app/Contents/MacOS/Nexo" --check-resources || fail "missing resources in the assembled app"
    # Which data it opens depends on this.
    "$app/Contents/MacOS/Nexo" --check-channel "$channel" || fail "the assembled app is not the one of $channel"
    bash scripts/check-protection.sh "$app" || checked=$?
    case "$checked" in
        0) ;;
        75) fail "the socket of the assembled app could not be checked here; the previous one was kept" ;;
        *) fail "the assembled app is not protected; the previous one was kept" ;;
    esac
    bash scripts/check-signals.sh "$app" ||
        fail "the service of the assembled app does not end when asked to; the previous one was kept"
    names+=("$name.app")
}

for channel in "$@"; do assemble "$channel"; done

old=$(mktemp -d dist/.old.XXXXXX)
undo() {
    local name
    for name in "${names[@]}"; do
        # One that is still in the staging folder never got to dist.
        [ -e "$staging/$name" ] || rm -rf "dist/$name"
        [ ! -e "$old/$name" ] || mv "$old/$name" "dist/$name" || true
    done
    rmdir "$old" 2>/dev/null || fail "could not put the previous apps back; they are in $old"
    fail "could not install the new apps; the previous ones were kept"
}
for name in "${names[@]}"; do
    if [ -e "dist/$name" ]; then mv "dist/$name" "$old/$name" || undo; fi
    mv "$staging/$name" "dist/$name" || undo
done
rm -rf "$old"
for name in "${names[@]}"; do echo "built: dist/$name (build $build)"; done
