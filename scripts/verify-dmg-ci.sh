#!/bin/bash
# CI verification for DMG packaging, dedicated Sparkle 2.11.2 updater helper, and Ed25519 signature checks
# using strictly disposable keys created on the fly in an isolated temporary keychain.
# Never publishes anything, never uses repository secrets, and never modifies dist/.
set -euo pipefail
export LC_ALL=C

cd "$(dirname "$0")/.."

fail() {
    echo "verify-dmg-ci: $1" >&2
    exit 1
}

work=$(mktemp -d "${TMPDIR:-/tmp}/nexo-dmg-ci.XXXXXX")
chmod 0700 "$work"
keychain="$work/disposable.keychain-db"

searched=()
is_list_changed=no
cleanup() {
    if [ "$is_list_changed" = yes ]; then
        /usr/bin/security list-keychains -d user -s "${searched[@]}" || true
    fi
    if [ -f "$keychain" ]; then
        /usr/bin/security delete-keychain "$keychain" >/dev/null 2>&1 || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

# 1. Fetch verified Sparkle 2.11.2 (including sign_update) into an empty temp directory outside the repo.
mkdir -p "$work/sparkle"
bash scripts/fetch-sparkle.sh --with-tools "$work/sparkle"
[ -x "$work/sparkle/bin/sign_update" ] || fail "Sparkle sign_update tool missing"

# 2. Create a 1-day disposable self-signed code-signing certificate in a temporary isolated keychain.
cat >"$work/cert.cnf" <<'EOF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext

[dn]
CN = Nexo CI Disposable

[ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

/usr/bin/openssl req -newkey rsa:2048 -nodes -x509 -days 1 \
    -config "$work/cert.cnf" \
    -keyout "$work/cert-key.tmp" \
    -out "$work/cert.tmp" 2>/dev/null

kc_pass=$(/usr/bin/openssl rand -hex 24)
p12_pass=$(/usr/bin/openssl rand -hex 24)

/usr/bin/openssl pkcs12 -export \
    -inkey "$work/cert-key.tmp" \
    -in "$work/cert.tmp" \
    -passout "pass:$p12_pass" \
    -out "$work/cert.p12.tmp" 2>/dev/null

/usr/bin/security create-keychain -p "$kc_pass" "$keychain"
/usr/bin/security set-keychain-settings -lut 1800 "$keychain"
/usr/bin/security unlock-keychain -p "$kc_pass" "$keychain"
/usr/bin/security import "$work/cert.p12.tmp" -f pkcs12 -k "$keychain" -P "$p12_pass" -T /usr/bin/codesign >/dev/null
/usr/bin/security set-key-partition-list -S apple-tool:,apple: -s -k "$kc_pass" "$keychain" >/dev/null

# On the runner codesign finds no identity outside the search list, even with --keychain. Only there: the list of a person's Mac
# is not touched. It is put back at the end, and is not changed at all when it cannot be read.
if [ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]; then
    list=$(/usr/bin/security list-keychains -d user) || fail "could not read the keychain search list"
    while IFS= read -r line; do
        case "$line" in *\"*\"*) ;; *) continue ;; esac
        line=${line#*\"}
        searched+=("${line%\"*}")
    done <<<"$list"
    [ "${#searched[@]}" -gt 0 ] || fail "the keychain search list is empty"
    is_list_changed=yes
    /usr/bin/security list-keychains -d user -s "$keychain" "${searched[@]}"
fi

# Erase temporary certificate export files right after importing into the isolated keychain.
rm -f "$work/cert-key.tmp" "$work/cert.tmp" "$work/cert.p12.tmp"

cert_sha1=$(/usr/bin/security find-identity -p codesigning "$keychain" | awk '/Nexo CI Disposable/ { print $2; exit }')
[ -n "$cert_sha1" ] || fail "failed to locate disposable certificate identity in temporary keychain"

# 3. Generate a disposable Ed25519 key pair using CryptoKit (public + private seed in base64).
cat >"$work/ed25519.swift" <<'EOF'
import CryptoKit
import Foundation

let args = CommandLine.arguments
if args.count == 2 && args[1] == "generate" {
    let key = Curve25519.Signing.PrivateKey()
    let combined = key.rawRepresentation + key.publicKey.rawRepresentation
    print(key.publicKey.rawRepresentation.base64EncodedString())
    print(key.rawRepresentation.base64EncodedString())
    print(combined.base64EncodedString())
    exit(0)
}
if args.count == 5 && args[1] == "verify" {
    guard let pubData = Data(base64Encoded: args[2]),
          let sigData = Data(base64Encoded: args[3]),
          let fileData = try? Data(contentsOf: URL(fileURLWithPath: args[4])),
          let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
        exit(2)
    }
    exit(pubKey.isValidSignature(sigData, for: fileData) ? 0 : 1)
}
exit(64)
EOF
/usr/bin/xcrun swiftc -swift-version 6 "$work/ed25519.swift" -o "$work/ed25519"
key_lines=$("$work/ed25519" generate)
ed_pub=$(printf '%s\n' "$key_lines" | sed -n '1p')
ed_seed=$(printf '%s\n' "$key_lines" | sed -n '2p')
ed_64=$(printf '%s\n' "$key_lines" | sed -n '3p')
[ -n "$ed_pub" ] && [ -n "$ed_seed" ] && [ -n "$ed_64" ] || fail "failed to generate disposable Ed25519 keys"

# 4. Assemble production Nexo.app into a temp dist directory with the disposable cert and public key.
NEXO_DIST_DIR="$work/dist" \
NEXO_SIGN_IDENTITY="$cert_sha1" \
NEXO_SIGN_KEYCHAIN="$keychain" \
NEXO_UPDATE_PUBLIC_KEY="$ed_pub" \
NEXO_UPDATE_FEED_URL="https://updates.example.invalid/nexo/appcast.xml" \
NEXO_SPARKLE_DIR="$work/sparkle" \
    bash scripts/build-app.sh production

app="$work/dist/Nexo.app"
[ -d "$app" ] || fail "disposable production app was not assembled"

# Confirm non-ad-hoc self-signed signature with hardened runtime and no Team ID.
details=$(codesign -dv --verbose=4 "$app" 2>&1)
printf '%s\n' "$details" | grep -q 'Authority=Nexo CI Disposable' || fail "app missing disposable certificate authority"
printf '%s\n' "$details" | grep -q 'Signature=adhoc' && fail "app unexpectedly ad-hoc signed"
printf '%s\n' "$details" | grep -q 'TeamIdentifier=not set' || fail "unexpected TeamIdentifier"

# 5. Package DMG and scan it (build-dmg.sh runs check-protection.sh and scan-dmg.py).
dmg="$work/Nexo-ci.dmg"
bash scripts/build-dmg.sh "$app" "$dmg"
[ -s "$dmg" ] && [ -s "${dmg}.sha256" ] || fail "DMG or checksum file missing"

# 6. Sign the DMG with Sparkle 2.11.2 sign_update via stdin and verify the Ed25519 signature (good + 1-byte tamper).
if ! sig_output=$(printf '%s\n' "$ed_seed" | "$work/sparkle/bin/sign_update" --ed-key-file - "$dmg" 2>/dev/null); then
    sig_output=$(printf '%s\n' "$ed_64" | "$work/sparkle/bin/sign_update" --ed-key-file - "$dmg")
fi
ed_sig=$(printf '%s\n' "$sig_output" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')
[ -n "$ed_sig" ] || fail "Sparkle sign_update did not emit edSignature"
"$work/ed25519" verify "$ed_pub" "$ed_sig" "$dmg" || fail "Ed25519 verification failed for valid DMG"

cp "$dmg" "$work/Nexo-tampered.dmg"
/usr/bin/python3 - "$work/Nexo-tampered.dmg" <<'PY'
import sys
p = sys.argv[1]
with open(p, "r+b") as fp:
    b = fp.read(1)
    fp.seek(0)
    fp.write(bytes([b[0] ^ 1]))
PY
if "$work/ed25519" verify "$ed_pub" "$ed_sig" "$work/Nexo-tampered.dmg"; then
    fail "Ed25519 verification unexpectedly accepted a tampered DMG"
fi

# 7. Run scanner self-test plus a real macOS DMG negative check (.DS_Store of 2 bytes).
/usr/bin/python3 scripts/scan-dmg.py --self-test

dirty_stage="$work/dirty-stage"
mkdir -p "$dirty_stage"
/usr/bin/ditto "$app" "$dirty_stage/Nexo.app"
/usr/bin/xattr -crs "$dirty_stage"
ln -s /Applications "$dirty_stage/Aplicativos"
printf 'XX' >"$dirty_stage/.DS_Store"
/usr/bin/hdiutil create -volname "Nexo Dirty" -srcfolder "$dirty_stage" -ov -format UDZO "$work/dirty.dmg" >/dev/null
if /usr/bin/python3 scripts/scan-dmg.py "$work/dirty.dmg" >/dev/null 2>&1; then
    fail "scan-dmg.py accepted a DMG containing .DS_Store"
fi

echo "verify-dmg-ci: ok"
