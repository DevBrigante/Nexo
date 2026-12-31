#!/bin/bash
# Rehearses the update of the real production Nexo on a disposable macOS runner of CI: it builds a version and the next one,
# signs them with keys that live only for this run, serves them over https on localhost, and updates through the real window.
#
# It installs in /Applications, erases the data of Nexo and trusts a certificate, so it refuses to run anywhere else.
#
# usage: rehearse-update.sh check          can this runner be driven? (cheap, before any build)
#        rehearse-update.sh build          builds and signs everything
#        rehearse-update.sh run [<case>]   the cases, all of them or the named ones
set -euo pipefail
export LC_ALL=C
umask 077

fail() {
    echo "rehearse-update: $1" >&2
    exit 1
}

[ "${GITHUB_ACTIONS:-}" = true ] && [ "$(uname -s)" = Darwin ] && [ -n "${RUNNER_TEMP:-}" ] ||
    fail "only on a disposable macOS runner of CI"

cd "$(dirname "$0")/../.."
work="$RUNNER_TEMP/rehearsal"
site="$work/site"
port=8443
address="https://localhost:$port"
authority="Nexo Rehearsal Disposable"

check() {
    mkdir -p "$work"
    xcrun swiftc -swift-version 5 -O scripts/lab/window-driver.swift -o "$work/window-driver"
    "$work/window-driver" trusted || fail "this runner does not let the window be driven"
}

make_signing_certificate() {
    cat >"$work/signing.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $authority
[ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
    /usr/bin/openssl req -newkey rsa:2048 -nodes -x509 -days 1 -config "$work/signing.cnf" \
        -keyout "$work/signing-key.tmp" -out "$work/signing.tmp" 2>/dev/null
    local kc_pass p12_pass
    kc_pass=$(/usr/bin/openssl rand -hex 24)
    p12_pass=$(/usr/bin/openssl rand -hex 24)
    /usr/bin/openssl pkcs12 -export -inkey "$work/signing-key.tmp" -in "$work/signing.tmp" \
        -passout "pass:$p12_pass" -out "$work/signing-both.tmp" 2>/dev/null
    keychain="$work/disposable.keychain-db"
    /usr/bin/security create-keychain -p "$kc_pass" "$keychain"
    /usr/bin/security set-keychain-settings -lut 3600 "$keychain"
    /usr/bin/security unlock-keychain -p "$kc_pass" "$keychain"
    /usr/bin/security import "$work/signing-both.tmp" -f pkcs12 -k "$keychain" -P "$p12_pass" -T /usr/bin/codesign >/dev/null
    /usr/bin/security set-key-partition-list -S apple-tool:,apple: -s -k "$kc_pass" "$keychain" >/dev/null
    # On the runner codesign finds no identity outside the search list, even with --keychain.
    local listed=() line
    while IFS= read -r line; do
        line=${line#*\"}
        listed+=("${line%\"*}")
    done < <(/usr/bin/security list-keychains -d user)
    /usr/bin/security list-keychains -d user -s "$keychain" ${listed[@]+"${listed[@]}"}
    rm -f "$work"/signing*.tmp
    identity=$(/usr/bin/security find-identity -p codesigning "$keychain" | awk -v name="$authority" 'index($0, name) { print $2; exit }')
    [ -n "$identity" ] || fail "the disposable certificate is not in its keychain"
}

# Prints the public half and then the private one.
make_update_keys() {
    cat >"$work/keys.swift" <<'SWIFT'
import CryptoKit
import Foundation

let pair = Curve25519.Signing.PrivateKey()
print(pair.publicKey.rawRepresentation.base64EncodedString())
print(pair.rawRepresentation.base64EncodedString())
SWIFT
    xcrun swiftc -swift-version 6 "$work/keys.swift" -o "$work/keys"
    good=$("$work/keys")
    other=$("$work/keys")
}

# sign <pair> <file>: prints the signature of a disk image, or writes it inside a feed.
sign() {
    printf '%s\n' "$1" | sed -n 2p | "$work/sparkle/bin/sign_update" --ed-key-file - -p "$2" ||
        fail "could not sign $(basename "$2")"
}

app_value() {
    plutil -extract "$2" raw -o - "$work/$1/Nexo.app/Contents/Info.plist"
}

# assemble <old|new>
assemble() {
    NEXO_DIST_DIR="$work/$1" NEXO_SIGN_IDENTITY="$identity" NEXO_SIGN_KEYCHAIN="$keychain" \
        NEXO_UPDATE_PUBLIC_KEY="$(printf '%s\n' "$good" | sed -n 1p)" NEXO_UPDATE_FEED_URL="$address/appcast.xml" \
        NEXO_SPARKLE_DIR="$work/sparkle" bash scripts/build-app.sh production
    bash scripts/build-dmg.sh "$work/$1/Nexo.app" "$work/$1.dmg"
    echo "$1: $(app_value "$1" CFBundleShortVersionString) ($(app_value "$1" CFBundleVersion))"
}

# feed <name> <version> <build> <image> <signature>
feed() {
    /usr/bin/python3 scripts/lab/make-feed.py "$2" "$3" "$address/$4" "$(stat -f %z "$site/$4")" "$5" >"$site/$1.xml"
}

make_site() {
    mkdir -p "$site"
    cp "$work/old.dmg" "$work/new.dmg" "$site/"
    # One bit in the middle: same length, and still the signature of the good one.
    /usr/bin/python3 - "$site/new.dmg" "$site/tampered.dmg" <<'PY'
import pathlib
import sys

data = bytearray(pathlib.Path(sys.argv[1]).read_bytes())
data[len(data) // 2] ^= 1
pathlib.Path(sys.argv[2]).write_bytes(data)
PY
    local old_version old_build new_version new_build old_signature new_signature
    old_version=$(app_value old CFBundleShortVersionString)
    old_build=$(app_value old CFBundleVersion)
    new_version=$(app_value new CFBundleShortVersionString)
    new_build=$(app_value new CFBundleVersion)
    [ "$new_build" -gt "$old_build" ] || fail "the new build is not higher"
    old_signature=$(sign "$good" "$site/old.dmg")
    new_signature=$(sign "$good" "$site/new.dmg")
    [ -n "$old_signature" ] && [ -n "$new_signature" ] || fail "no signature for the disk images"

    feed good "$new_version" "$new_build" new.dmg "$new_signature"
    feed bad-image "$new_version" "$new_build" tampered.dmg "$new_signature"
    feed same "$old_version" "$old_build" old.dmg "$old_signature"
    feed older 0.1.9 "$((old_build - 1))" old.dmg "$old_signature"
    cp "$site/good.xml" "$site/unsigned.xml"
    cp "$site/good.xml" "$site/other-key.xml"
    local name
    for name in good bad-image same older; do sign "$good" "$site/$name.xml"; done
    sign "$other" "$site/other-key.xml"
    for name in good bad-image same older other-key; do
        grep -q '^edSignature: ' "$site/$name.xml" || fail "$name.xml was not signed"
    done
    # Changed after it was signed, with the same length.
    sed "s|<sparkle:version>$new_build<|<sparkle:version>$((new_build + 1))<|" "$site/good.xml" >"$site/edited.xml"
    cmp -s "$site/good.xml" "$site/edited.xml" && fail "edited.xml is the same as good.xml"
    return 0
}

# An authority trusted only by this runner, and the certificate of localhost that it signs.
make_site_certificate() {
    cat >"$work/tls.cnf" <<'CNF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = localhost
[authority]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
[site]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost
CNF
    /usr/bin/openssl req -newkey rsa:2048 -nodes -x509 -sha256 -days 2 -config "$work/tls.cnf" -extensions authority \
        -subj "/CN=Nexo Rehearsal Authority" -keyout "$work/authority-key.tmp" -out "$work/authority.tmp" 2>/dev/null
    /usr/bin/openssl req -newkey rsa:2048 -nodes -sha256 -config "$work/tls.cnf" \
        -keyout "$work/site-key.tmp" -out "$work/site-request.tmp" 2>/dev/null
    /usr/bin/openssl x509 -req -sha256 -days 2 -in "$work/site-request.tmp" -CA "$work/authority.tmp" \
        -CAkey "$work/authority-key.tmp" -set_serial 2 -extfile "$work/tls.cnf" -extensions site \
        -out "$work/site-certificate.tmp" 2>/dev/null
    rm -f "$work/authority-key.tmp" "$work/site-request.tmp"
    sudo /usr/bin/security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$work/authority.tmp"
}

build() {
    [ -z "$(git status --porcelain --untracked-files=no)" ] || fail "the clone has changes"
    mkdir -p "$work/sparkle"
    bash scripts/fetch-sparkle.sh --with-tools "$work/sparkle"
    make_signing_certificate
    make_update_keys
    make_site_certificate
    assemble old

    # The next version, only in the clone of this runner: a commit that raises the version, as if it were already in main.
    local version next
    version=$(plutil -extract CFBundleShortVersionString raw -o - scripts/Info.plist)
    next="${version%.*}.$((${version##*.} + 1))"
    plutil -replace CFBundleShortVersionString -string "$next" scripts/Info.plist
    git -c user.name=rehearsal -c user.email= -c core.hooksPath=/dev/null commit -q -m "rehearsal: $next" -- scripts/Info.plist
    git update-ref refs/remotes/origin/main HEAD
    assemble new

    /usr/bin/security delete-keychain "$keychain"
    make_site
}

run() {
    echo '{"feed": "good.xml", "limit": 0, "images": []}' >"$site/state.json"
    /usr/bin/python3 scripts/lab/update-server.py "$site" "$port" "$work/site-certificate.tmp" "$work/site-key.tmp" &
    server=$!
    trap 'kill "$server" 2>/dev/null || true' EXIT
    # With the trust of the system and nothing else, as the app does.
    /usr/bin/curl -q -fsS --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null "$address/appcast.xml" ||
        fail "the site is not trusted or does not answer"
    PYTHONUNBUFFERED=1 LC_ALL=en_US.UTF-8 /usr/bin/python3 scripts/lab/update-cases.py "$work" "$@"
}

command=${1:-}
[ $# -eq 0 ] || shift
case "$command" in
    check | build | run) "$command" "$@" ;;
    *) fail "usage: rehearse-update.sh check | build | run [<case> ...]" ;;
esac
