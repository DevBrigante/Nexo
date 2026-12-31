#!/bin/bash
# Downloads (or reads from NEXO_SPARKLE_ARCHIVE) Sparkle 2.11.2, verifies the pinned SHA-256 before
# extracting into a fresh empty directory outside the repository, verifies LICENSE, and removes XPCServices.
#
# Pinned Sparkle 2.11.2 release artifacts (GHSA-x8vx-9cjg-vr2f fix):
# - Sparkle-2.11.2.tar.xz:                   5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528
# - Sparkle-for-Swift-Package-Manager.zip:   0510ce38ba0f7404ea1898c90eb6126990f995fca74e6d0e6145651e5896fa68
set -euo pipefail
export LC_ALL=C

fail() {
    echo "fetch-sparkle: $1" >&2
    exit 1
}

SPARKLE_VERSION="2.11.2"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_TARBALL_SHA256="5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528"
SPARKLE_LICENSE_SHA256="389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe"

sha256_file() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        fail "no sha256 tool available"
    fi
}

with_tools=no
if [ "${1:-}" = "--with-tools" ]; then
    with_tools=yes
    shift
fi

[ $# -eq 1 ] || fail "usage: fetch-sparkle.sh [--with-tools] <empty-destination-dir>"
dest=$1
[ ! -L "$dest" ] || fail "destination must not be a symlink"
[ -d "$dest" ] || fail "destination directory does not exist"
[ -z "$(ls -A "$dest")" ] || fail "destination directory must be empty"

repo_root=$(cd "$(dirname "$0")/.." && pwd -P)
dest_real=$(cd "$dest" && pwd -P)
case "$dest_real" in
    "$repo_root" | "$repo_root"/*) fail "destination must be outside the repository" ;;
esac

tmp_dl=$(mktemp -d "${TMPDIR:-/tmp}/nexo-sparkle-dl.XXXXXX")
trap 'rm -rf "$tmp_dl"' EXIT

archive="$tmp_dl/Sparkle-${SPARKLE_VERSION}.tar.xz"
if [ -n "${NEXO_SPARKLE_ARCHIVE:-}" ]; then
    [ -f "$NEXO_SPARKLE_ARCHIVE" ] && [ ! -L "$NEXO_SPARKLE_ARCHIVE" ] ||
        fail "NEXO_SPARKLE_ARCHIVE is not a regular file"
    cp "$NEXO_SPARKLE_ARCHIVE" "$archive"
else
    curl -q -fsSL --proto "=https" --proto-redir "=https" \
        --max-time 60 --max-filesize 32000000 \
        -o "$archive" "$SPARKLE_URL" || fail "failed to download Sparkle ${SPARKLE_VERSION}"
fi

actual_sha=$(sha256_file "$archive")
[ "$actual_sha" = "$SPARKLE_TARBALL_SHA256" ] ||
    fail "Sparkle ${SPARKLE_VERSION} tarball SHA-256 mismatch (got $actual_sha)"

extract_items=("./Sparkle.framework" "./LICENSE")
if [ "$with_tools" = yes ]; then
    extract_items+=("./bin/sign_update" "./bin/generate_keys" "./bin/generate_appcast")
fi

tar -xf "$archive" -C "$dest_real" "${extract_items[@]}" || fail "failed to extract Sparkle ${SPARKLE_VERSION}"

[ -d "$dest_real/Sparkle.framework" ] || fail "Sparkle.framework missing after extraction"
[ -f "$dest_real/LICENSE" ] || fail "LICENSE missing after extraction"
license_sha=$(sha256_file "$dest_real/LICENSE")
[ "$license_sha" = "$SPARKLE_LICENSE_SHA256" ] ||
    fail "Sparkle LICENSE SHA-256 mismatch (got $license_sha)"

# Nexo does not use sandboxing; remove unused XPC services (and the top-level symlink) from the embedded framework.
rm -rf "$dest_real/Sparkle.framework/Versions/B/XPCServices" "$dest_real/Sparkle.framework/XPCServices"
