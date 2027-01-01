#!/bin/bash
# Assembles the app of each channel in dist: production, staging or debug, the last one when none is asked for. All of them have
# the same programs, built once, and differ only in the Info.plist, the app icon, the name, the signature, and (for production
# only) the dedicated Sparkle 2.11.2 update helper. Either all of them take their places in dist or none does.
# Never writes over an existing binary (macOS would kill the running service).
#
# Optional environment variables:
#   NEXO_DIST_DIR           output directory for assembled apps (default: "dist")
#   NEXO_SIGN_IDENTITY      codesign identity (default: "-" for ad hoc)
#   NEXO_SIGN_KEYCHAIN      keychain path for NEXO_SIGN_IDENTITY (optional)
#   NEXO_UPDATE_PUBLIC_KEY  base64 Ed25519 public key (production only, paired with NEXO_UPDATE_FEED_URL)
#   NEXO_UPDATE_FEED_URL    HTTPS appcast URL (production only, paired with NEXO_UPDATE_PUBLIC_KEY)
#   NEXO_FEEDBACK_URL       public HTTPS address that takes a feedback (without it the app cannot send one)
#   NEXO_SPARKLE_ARCHIVE    pre-downloaded Sparkle-2.11.2.tar.xz (SHA-256 still verified)
#   NEXO_SPARKLE_DIR        pre-extracted Sparkle directory (from fetch-sparkle.sh, or for offline tests)
#   NEXO_COMPILE_ONLY       "yes" compiles what the apps need and stops there, with nothing assembled or signed. The next run
#                           compiles only what changed, so that build-release.sh opens the keychain for a short time
set -euo pipefail
# With it, `cd` prints where it went, and a path found with `cd` and `pwd` has two lines.
unset CDPATH

cd "$(dirname "$0")/.."

fail() {
    echo "build-app: $1" >&2
    exit 1
}

expected_icon() {
    case "$1" in
        production) printf '%s\n' Nexo ;;
        staging) printf '%s\n' NexoStaging ;;
        debug) printf '%s\n' NexoDebug ;;
        *) fail "unknown channel: $1" ;;
    esac
}

[ $# -gt 0 ] || set -- debug

license="Vendor/SwiftTerm/LICENSE"
[ -f "$license" ] || fail "SwiftTerm license not found at $license"
[ -d Sources/NexoUI/Resources/Icons ] || fail "UI icons not found at Sources/NexoUI/Resources/Icons"

# Empty is a certificate that was looked for and not found, and never a wish for an ad hoc signature.
[ -n "${NEXO_SIGN_IDENTITY-unset}" ] || fail "NEXO_SIGN_IDENTITY is empty"
sign_identity=${NEXO_SIGN_IDENTITY:--}
sign_keychain=${NEXO_SIGN_KEYCHAIN:-}
if [ -n "$sign_keychain" ] && [ "$sign_identity" = - ]; then
    fail "NEXO_SIGN_KEYCHAIN needs NEXO_SIGN_IDENTITY"
fi
if [ -n "$sign_keychain" ] && [ ! -f "$sign_keychain" ]; then
    fail "signing keychain not found"
fi

sign_args=(-s "$sign_identity" --timestamp=none --options runtime)
if [ -n "$sign_keychain" ]; then
    sign_args+=(--keychain "$sign_keychain")
fi

sign_item() {
    local target=$1
    shift
    codesign --remove-signature "$target" 2>/dev/null || true
    codesign "${sign_args[@]}" "$@" "$target"
}

dist_dir=${NEXO_DIST_DIR:-dist}
mkdir -p "$dist_dir"
staging=$(mktemp -d "$dist_dir/.staging.XXXXXX")
sparkle_tmp=
cleanup() {
    rm -rf "$staging"
    if [ -n "$sparkle_tmp" ]; then
        rm -rf "$sparkle_tmp"
    fi
}
trap cleanup EXIT

# Before the build, which takes minutes.
build=$(bash scripts/build-number.sh)
needs_production=no
for channel in "$@"; do
    # Only a name that the script knows gets into a path.
    plist=$(bash scripts/info-plist.sh "$channel" "$build")
    [ ! -e "$staging/$channel.plist" ] || fail "channel asked for twice: $channel"
    printf '%s\n' "$plist" >"$staging/$channel.plist"
    icon=$(expected_icon "$channel")
    [ -f "Resources/AppIcon/$icon.icon/icon.json" ] ||
        fail "app icon not found for $channel: Resources/AppIcon/$icon.icon"
    if [ "$channel" = production ]; then
        needs_production=yes
    fi
done

sparkle_root=
if [ "$needs_production" = yes ]; then
    [ -f Sources/NexoUpdater/NexoUpdater.m ] || fail "updater helper source missing: Sources/NexoUpdater/NexoUpdater.m"
    [ -f Sources/NexoUpdater/Ed25519Verify.swift ] || fail "updater verifier source missing: Sources/NexoUpdater/Ed25519Verify.swift"
    [ -f scripts/updater-entitlements.plist ] || fail "updater entitlements missing: scripts/updater-entitlements.plist"
    if [ -n "${NEXO_SPARKLE_DIR:-}" ]; then
        [ -d "$NEXO_SPARKLE_DIR/Sparkle.framework" ] || fail "Sparkle.framework not found in NEXO_SPARKLE_DIR"
        [ -s "$NEXO_SPARKLE_DIR/LICENSE" ] || fail "Sparkle LICENSE not found in NEXO_SPARKLE_DIR"
        sparkle_root=$NEXO_SPARKLE_DIR
    else
        sparkle_tmp=$(mktemp -d "${TMPDIR:-/tmp}/nexo-sparkle.XXXXXX")
        bash scripts/fetch-sparkle.sh "$sparkle_tmp" || fail "failed to fetch verified Sparkle 2.11.2"
        sparkle_root=$sparkle_tmp
    fi
fi

# The release has its own folder: sharing one with the debug build recompiles SwiftTerm at every switch.
release=".build/app"
swift build --disable-sandbox --scratch-path "$release" -c release -Xswiftc -DNEXO_APP \
    -Xswiftc -file-prefix-map -Xswiftc "$PWD=/nexo" \
    -Xswiftc -debug-prefix-map -Xswiftc "$PWD=/nexo" \
    -Xswiftc -file-prefix-map -Xswiftc "$HOME=/build" \
    -Xswiftc -debug-prefix-map -Xswiftc "$HOME=/build" \
    -Xcc "-ffile-prefix-map=$PWD=/nexo" \
    -Xcc "-ffile-prefix-map=$HOME=/build"
if [ "${NEXO_COMPILE_ONLY:-}" = yes ]; then
    echo "compiled: nothing was assembled"
    exit 0
fi
BIN=$(swift build --disable-sandbox --scratch-path "$release" -c release --show-bin-path)

assemble_updater_helper() {
    local app=$1 app_version=$2
    local helper="$app/Contents/Helpers/NexoUpdater.app"
    local fw="$helper/Contents/Frameworks/Sparkle.framework"
    local updater_plist="$fw/Versions/B/Updater.app/Contents/Info.plist"

    mkdir -p "$helper/Contents/MacOS" "$helper/Contents/Frameworks" "$helper/Contents/Resources"
    ditto "$sparkle_root/Sparkle.framework" "$fw"
    rm -rf "$fw/Versions/B/XPCServices" "$fw/XPCServices"
    cp "$sparkle_root/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
    cp "$sparkle_root/LICENSE" "$helper/Contents/Resources/Sparkle-LICENSE.txt"

    if [ -f "$updater_plist" ]; then
        plutil -remove LSUIElement "$updater_plist" 2>/dev/null || true
        plutil -replace LSBackgroundOnly -bool true "$updater_plist"
    fi

    local updater_obj="$staging/NexoUpdater.o"
    xcrun clang -target arm64-apple-macosx26.0 -c -fobjc-arc -fblocks -O2 -Wall -Wextra -Werror \
        "-ffile-prefix-map=$PWD=/nexo" \
        "-ffile-prefix-map=$HOME=/build" \
        -F "$helper/Contents/Frameworks" \
        Sources/NexoUpdater/NexoUpdater.m \
        -o "$updater_obj" || fail "failed to compile NexoUpdater"

    xcrun swiftc -target arm64-apple-macosx26.0 -swift-version 6 -O -parse-as-library \
        -file-prefix-map "$PWD=/nexo" -debug-prefix-map "$PWD=/nexo" \
        -file-prefix-map "$HOME=/build" -debug-prefix-map "$HOME=/build" \
        Sources/NexoUpdater/Ed25519Verify.swift "$updater_obj" \
        -F "$helper/Contents/Frameworks" \
        -framework Foundation -framework Security -framework Sparkle \
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
        -o "$helper/Contents/MacOS/NexoUpdater" || fail "failed to link NexoUpdater"
    strip -S "$helper/Contents/MacOS/NexoUpdater" || fail "could not remove the debug symbols of NexoUpdater"

    cat >"$helper/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>pt-BR</string>
    <key>CFBundleExecutable</key>
    <string>NexoUpdater</string>
    <key>CFBundleIdentifier</key>
    <string>local.nexo.desktop.updater</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>NexoUpdater</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$app_version</string>
    <key>CFBundleVersion</key>
    <string>$build</string>
    <key>LSBackgroundOnly</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
</dict>
</plist>
EOF

    # Sign Sparkle.framework inside-out with hardened runtime and zero entitlements.
    sign_item "$fw/Versions/B/Autoupdate"
    sign_item "$fw/Versions/B/Updater.app"
    sign_item "$fw"
    # NexoUpdater.app is the only binary in the bundle with disable-library-validation.
    sign_item "$helper" --entitlements scripts/updater-entitlements.plist
}

# assemble <channel>: the app stays in the staging folder, signed and checked, and its name goes to `names`.
names=()
assemble() {
    local channel=$1 name app app_version bundle checked=0
    local expected icon icon_file icon_source partial_plist here=$PWD resources generated_name generated_file other_icns
    name=$(plutil -extract CFBundleName raw -o - "$staging/$channel.plist")
    app_version=$(plutil -extract CFBundleShortVersionString raw -o - "$staging/$channel.plist")
    expected=$(expected_icon "$channel")
    icon=$(plutil -extract CFBundleIconName raw -o - "$staging/$channel.plist" 2>/dev/null) ||
        fail "CFBundleIconName missing in Info.plist for $channel"
    icon_file=$(plutil -extract CFBundleIconFile raw -o - "$staging/$channel.plist" 2>/dev/null) ||
        fail "CFBundleIconFile missing in Info.plist for $channel"
    [ "$icon" = "$expected" ] ||
        fail "wrong CFBundleIconName for $channel: got $icon, expected $expected"
    [ "$icon_file" = "$expected" ] ||
        fail "wrong CFBundleIconFile for $channel: got $icon_file, expected $expected"

    app="$staging/$name.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$BIN/Nexo" "$BIN/nexo-service" "$BIN/nexo-mcp" "$BIN/nexo-cli" "$app/Contents/MacOS/"
    # The linker writes the path of every object file in the debug symbols, and no prefix map gets there.
    strip -S "$app/Contents/MacOS/"* || fail "could not remove the debug symbols"
    cp "$staging/$channel.plist" "$app/Contents/Info.plist"
    cp -R Sources/NexoUI/Resources/Fonts "$app/Contents/Resources/Fonts"
    cp -R Sources/NexoUI/Resources/Icons "$app/Contents/Resources/Icons"
    for bundle in "$BIN"/*.bundle; do
        [ -d "$bundle" ] || continue
        # Ours only has the fonts and icons, which are already in Resources.
        [ "$(basename "$bundle")" = Nexo_NexoUI.bundle ] && continue
        # SwiftPM may also build the resources of the test targets, which never go into the app.
        case "$(basename "$bundle")" in Nexo_*Tests.bundle) continue ;; esac
        cp -R "$bundle" "$app/Contents/Resources/"
    done
    cp "$license" "$app/Contents/Resources/Fonts/SwiftTerm-LICENSE.txt"

    icon_source="Resources/AppIcon/$expected.icon"
    [ -f "$icon_source/icon.json" ] || fail "app icon not found for $channel: $icon_source"
    resources=$(cd "$app/Contents/Resources" && pwd)
    partial_plist="$(cd "$staging" && pwd)/$channel-icon.plist"
    echo "build-app: compiling app icon $expected for $channel"
    # Keep actool output visible so any warning or rejection from icon.json shows in the build log.
    # It leaves a program running for the next time, which keeps the folder where it was started, and fails when that one is erased.
    (cd / && unset TMPDIR && exec xcrun actool "$here/$icon_source" \
        --compile "$resources" \
        --output-format human-readable-text \
        --notices --warnings --errors \
        --output-partial-info-plist "$partial_plist" \
        --app-icon "$expected" \
        --include-all-app-icons \
        --enable-on-demand-resources NO \
        --development-region pt-BR \
        --target-device mac \
        --minimum-deployment-target 26.0 \
        --platform macosx < /dev/null) || fail "actool failed for $channel ($icon_source)"

    [ -s "$app/Contents/Resources/Assets.car" ] ||
        fail "actool did not produce Assets.car for $channel"
    [ -s "$app/Contents/Resources/$expected.icns" ] ||
        fail "actool did not produce $expected.icns for $channel"
    if [ -s "$partial_plist" ]; then
        if generated_name=$(plutil -extract CFBundleIconName raw -o - "$partial_plist" 2>/dev/null); then
            [ "$generated_name" = "$expected" ] ||
                fail "actool generated CFBundleIconName=$generated_name for $channel, expected $expected"
        fi
        if generated_file=$(plutil -extract CFBundleIconFile raw -o - "$partial_plist" 2>/dev/null); then
            case "$generated_file" in
                "$expected" | "$expected.icns") ;;
                *) fail "actool generated CFBundleIconFile=$generated_file for $channel, expected $expected" ;;
            esac
        fi
    fi
    for other_icns in "$app/Contents/Resources"/*.icns; do
        [ -e "$other_icns" ] || continue
        [ "$(basename "$other_icns")" = "$expected.icns" ] ||
            fail "unexpected icon $(basename "$other_icns") in $channel bundle (expected $expected.icns)"
    done

    if [ "$channel" = production ]; then
        assemble_updater_helper "$app" "$app_version"
    fi

    # With the hardened runtime and no entitlement, macOS keeps the libraries of others out of all core binaries.
    sign_item "$app/Contents/MacOS/nexo-service"
    sign_item "$app/Contents/MacOS/nexo-mcp"
    sign_item "$app/Contents/MacOS/nexo-cli"
    sign_item "$app"
    codesign --verify --strict --deep "$app"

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

old=$(mktemp -d "$dist_dir/.old.XXXXXX")
undo() {
    local name
    for name in "${names[@]}"; do
        # One that is still in the staging folder never got to dist_dir.
        [ -e "$staging/$name" ] || rm -rf "$dist_dir/$name"
        [ ! -e "$old/$name" ] || mv "$old/$name" "$dist_dir/$name" || true
    done
    rmdir "$old" 2>/dev/null || fail "could not put the previous apps back; they are in $old"
    fail "could not install the new apps; the previous ones were kept"
}
for name in "${names[@]}"; do
    if [ -e "$dist_dir/$name" ]; then mv "$dist_dir/$name" "$old/$name" || undo; fi
    mv "$staging/$name" "$dist_dir/$name" || undo
done
rm -rf "$old"
for name in "${names[@]}"; do echo "built: $dist_dir/$name (build $build)"; done
