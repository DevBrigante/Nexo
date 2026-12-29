#!/bin/bash
# Checks that the service of an assembled Nexo.app ends when asked to: with SIGTERM, as macOS does when the Mac shuts down, and
# with SIGUSR1, as a window of another build does. The tests only have the debug build, where the optimizer drops nothing.
# Prints no path.
set -euo pipefail
export LC_ALL=C

fail() {
    echo "check-signals: $1" >&2
    exit 1
}

[ $# -eq 1 ] && [ -d "$1" ] || fail "usage: check-signals.sh <Nexo.app>"
service="$(cd "$1" && pwd)/Contents/MacOS/nexo-service"
probes=$(cd "$(dirname "$0")/probes" && pwd)

# The path of a socket has at most 103 bytes, and the temporary folder may take most of them.
temporary=${TMPDIR:-/tmp}
temporary=${temporary%/}
if [ ${#temporary} -gt 60 ]; then temporary=/tmp; fi
work=$(mktemp -d "$temporary/nexo-check.XXXXXX")
running=
finish() {
    if [ -n "$running" ]; then
        kill -9 "$running" 2>/dev/null || true
        wait "$running" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap finish EXIT

# With nothing open the service also leaves by itself, with 0, 5 seconds after it starts. Only before that is it an answer.
idle=5

# ends_on <signal>: with a service and a folder of its own.
ends_on() {
    local name=$1 started=$SECONDS code=0 i
    export NEXO_HOME="$work/$name"
    local socket="$NEXO_HOME/service/nexo.sock"
    "$service" </dev/null >/dev/null 2>&1 &
    running=$!
    for ((i = 0; i < 80; i++)); do
        if [ -S "$socket" ] || ! kill -0 "$running" 2>/dev/null; then break; fi
        sleep 0.05
    done
    # Once it answers, everything it does to start is behind it.
    "$work/stranger" "$socket" >/dev/null 2>&1 || fail "nexo-service: does not start"

    kill -s "$name" "$running" 2>/dev/null || true
    for ((i = 0; i < 40; i++)); do
        if ! kill -0 "$running" 2>/dev/null; then break; fi
        sleep 0.05
    done
    if kill -0 "$running" 2>/dev/null; then fail "nexo-service: does not end on SIG$name"; fi
    wait "$running" 2>/dev/null || code=$?
    running=
    [ "$code" = 0 ] || fail "nexo-service: ends with $code on SIG$name"
    [ $((SECONDS - started)) -lt $idle ] || fail "nexo-service: too slow to tell SIG$name from leaving by itself"
}

xcrun clang -o "$work/stranger" "$probes/stranger.c"
ends_on TERM
ends_on USR1
echo "signals: ok"
