#!/bin/bash
# Assembles the app of each channel in dist: production, staging or debug, the last one when none is asked for. All of them have
# the same programs, built once, and differ only in the Info.plist, the name and the signature.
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
    bash scripts/info-plist.sh "$channel" "$build" >"$staging/$channel.plist"
done

# The release has its own folder: sharing one with the debug build recompiles SwiftTerm at every switch.
release=".build/app"
swift build --disable-sandbox --scratch-path "$release" -c release
BIN=$(swift build --disable-sandbox --scratch-path "$release" -c release --show-bin-path)

# assemble <channel>
assemble() {
    local channel=$1 name app target old bundle checked=0
    name=$(plutil -extract CFBundleName raw -o - "$staging/$channel.plist")
    app="$staging/$name.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$BIN/Nexo" "$BIN/nexo-service" "$app/Contents/MacOS/"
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
    codesign --remove-signature "$app/Contents/MacOS/Nexo"
    # With the hardened runtime and no entitlement, macOS keeps the libraries of others out of both.
    codesign -s - --options runtime "$app/Contents/MacOS/nexo-service"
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

    target="dist/$name.app"
    if [ -e "$target" ]; then
        old=$(mktemp -d dist/.old.XXXXXX)
        mv "$target" "$old/$name.app"
        if ! mv "$app" "$target"; then
            mv "$old/$name.app" "$target"
            rmdir "$old"
            fail "could not install the new app; the previous one was kept"
        fi
        rm -rf "$old"
    else
        mv "$app" "$target"
    fi
    echo "built: $target ($channel, build $build)"
}

for channel in "$@"; do assemble "$channel"; done
