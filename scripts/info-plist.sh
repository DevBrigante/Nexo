#!/bin/bash
# Prints the Info.plist of a channel. Everything that is different between them is here: which app it is for macOS, and its name,
# the same as in `AppChannel`. The version of the app is in scripts/Info.plist, and nowhere else.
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

sed -e "s/@IDENTIFIER@/$identifier/" -e "s/@NAME@/$name/" -e "s/@BUILD@/$build/" -e "s/@CHANNEL@/$channel/" -e "s/@ICON@/$icon/" Info.plist
