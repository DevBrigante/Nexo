#!/bin/bash
# Prints the Info.plist of a channel. Everything that is different between them is here: which app it is for macOS, its name
# (the same as in `AppChannel`), and for production the fixed Sparkle 2 security settings plus optional feed/key configuration.
# Any of them may also have the public address that takes a feedback. Without one the app cannot send it, and says so.
# The version of the app is in scripts/Info.plist, and nowhere else.
set -euo pipefail
export LC_ALL=C

cd "$(dirname "$0")"

fail() {
    echo "info-plist: $1" >&2
    exit 1
}

[ $# -eq 2 ] || fail "usage: info-plist.sh <production|staging|debug> <build number>"
channel=$1 build=$2
case "$channel" in
    production) identifier=local.nexo.desktop name="Nexo" icon="Nexo" ;;
    staging) identifier=local.nexo.staging name="Nexo Homologação" icon="NexoStaging" ;;
    debug) identifier=local.nexo.debug name="Nexo Debug" icon="NexoDebug" ;;
    *) fail "unknown channel: $channel" ;;
esac
[[ $build =~ ^[1-9][0-9]*$ ]] || fail "not a build number: $build"

extra=""
if [ "$channel" = production ]; then
    public_key=${NEXO_UPDATE_PUBLIC_KEY:-}
    feed_url=${NEXO_UPDATE_FEED_URL:-}
    if [ -n "$public_key" ] || [ -n "$feed_url" ]; then
        [ -n "$public_key" ] && [ -n "$feed_url" ] ||
            fail "NEXO_UPDATE_PUBLIC_KEY and NEXO_UPDATE_FEED_URL must be set together"
        # Standard base64 encoding of a 32-byte Ed25519 public key (44 characters ending in '=').
        [[ $public_key =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]] ||
            fail "invalid NEXO_UPDATE_PUBLIC_KEY"
        # Require an HTTPS URL without XML-special characters, whitespace, or embedded credentials.
        [[ ${#feed_url} -le 2048 ]] && [[ $feed_url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]\<\&\"\'\>]*)?$ ]] ||
            fail "invalid NEXO_UPDATE_FEED_URL"
    fi

    extra="    <key>SURequireSignedFeed</key>
    <true/>
    <key>SUVerifyUpdateBeforeExtraction</key>
    <true/>
    <key>SURequireFeedBundleIdentifier</key>
    <true/>
    <key>SUSignedFeedFailureExpirationInterval</key>
    <integer>0</integer>
    <key>SUAllowsKeyRotationBeforeExtraction</key>
    <false/>
    <key>SUAllowsPackageUpdates</key>
    <false/>
    <key>SUAllowsAutomaticUpdates</key>
    <false/>
    <key>SUEnableAutomaticChecks</key>
    <false/>
    <key>SUEnableSystemProfiling</key>
    <false/>"

    if [ -n "$public_key" ]; then
        extra="$extra
    <key>SUPublicEDKey</key>
    <string>$public_key</string>
    <key>SUFeedURL</key>
    <string>$feed_url</string>"
    fi
fi

feedback_url=${NEXO_FEEDBACK_URL:-}
if [ -n "$feedback_url" ]; then
    # As the one of the updates.
    [[ ${#feedback_url} -le 2048 ]] && [[ $feedback_url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]\<\&\"\'\>#]*)?$ ]] ||
        fail "invalid NEXO_FEEDBACK_URL"
    extra="${extra:+$extra
}    <key>NexoFeedbackURL</key>
    <string>$feedback_url</string>"
fi

rendered=$(sed \
    -e "s/@IDENTIFIER@/$identifier/" \
    -e "s/@NAME@/$name/" \
    -e "s/@BUILD@/$build/" \
    -e "s/@CHANNEL@/$channel/" \
    -e "s/@ICON@/$icon/" \
    Info.plist)

if [ -n "$extra" ]; then
    block="$extra" awk '
        /<\/dict>/ && !done { print ENVIRON["block"]; done = 1 }
        { print }
    ' <<<"$rendered"
else
    printf '%s\n' "$rendered"
fi
