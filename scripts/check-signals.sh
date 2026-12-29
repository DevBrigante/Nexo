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
# Every process not collected yet, each between two spaces.
running=
stop() {
    local pid
    for pid in $running; do
        kill -9 "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    running=
}
trap 'stop; rm -rf "$work"' EXIT

# With nothing open the service also leaves by itself, with 0, 5 seconds after it starts. Only before that is it an answer.
# SECONDS has whole seconds, so less than 5 is really less, and 5 may still be a little less.
idle=5
in_time() { [ $((SECONDS - started)) -lt $idle ]; }

alive() { kill -0 "$1" 2>/dev/null; }

# collect <pid>: one that ended. Its exit code goes to `code`.
collect() {
    code=0
    wait "$1" 2>/dev/null || code=$?
    running=${running/ $1 /}
}

# launch: a service with a folder of its own. They go to `pid` and `folder`.
launched=0
launch() {
    launched=$((launched + 1))
    folder="$work/$launched"
    NEXO_HOME="$folder" "$service" </dev/null >/dev/null 2>&1 &
    pid=$!
    running="$running $pid "
}

# left <pid> <failure>: it ended, and nobody had asked. Only after the idle time, and with 0, is that no failure. The failure
# is what to say of another code.
left() {
    local early=no
    if in_time; then early=yes; fi
    collect "$1"
    [ "$code" = 0 ] || fail "nexo-service: $2"
    [ $early = no ] || fail "nexo-service: leaves by itself too soon"
}

# starts <pid> <folder>: once it answers, everything it does to start is behind it. The socket is there before it answers.
starts() {
    reason="does not start"
    while in_time; do
        if "$work/stranger" "$2/service/nexo.sock" >/dev/null 2>&1; then return 0; fi
        if ! alive "$1"; then
            left "$1" "does not start"
            reason="too slow to answer before leaving by itself"
            return 1
        fi
        sleep 0.05
    done
    return 1
}

# watch <pid>: until it ends or the window closes, 2 seconds after the signals. One process, `window`, keeps that time for every
# service: turns counted here would add up to much more on a slow Mac, where each one takes its time to start.
watch() {
    while alive "$1" && alive "$window"; do sleep 0.2; done
}

# ends_on <signal> <pid>
ends_on() {
    watch "$2"
    if alive "$2"; then fail "nexo-service: does not end on SIG$1"; fi
    reason="too slow to tell SIG$1 from leaving by itself"
    local early=no
    if in_time; then early=yes; fi
    collect "$2"
    [ "$code" = 0 ] || fail "nexo-service: ends with $code on SIG$1"
    [ $early = yes ]
}

# Three services at once: one for each signal, and one nobody signals, which has to outlive the window of the other two. Without
# it, a service that leaves early by itself would pass for one that answers. Not 0 when this Mac was too slow to tell.
prove() {
    local control control_folder term term_folder usr1 usr1_folder
    started=$SECONDS
    launch; control=$pid control_folder=$folder
    launch; term=$pid term_folder=$folder
    launch; usr1=$pid usr1_folder=$folder
    starts "$control" "$control_folder" && starts "$term" "$term_folder" && starts "$usr1" "$usr1_folder" || return 1

    # One that already left is told by the control or by the time, not by this.
    kill -s TERM "$term" 2>/dev/null || true
    kill -s USR1 "$usr1" 2>/dev/null || true
    sleep 2 &
    window=$!
    running="$running $window "
    ends_on TERM "$term" && ends_on USR1 "$usr1" || return 1
    watch "$control"
    # A little more, or one that leaves by itself at the very end would escape.
    sleep 0.2
    alive "$control" && return 0
    left "$control" "does not stay open"
    reason="too slow to tell the signals from leaving by itself"
    return 1
}

xcrun clang -o "$work/stranger" "$probes/stranger.c"
tries=1
until prove; do
    stop
    [ $tries -lt 3 ] || fail "nexo-service: $reason"
    tries=$((tries + 1))
done
echo "signals: ok"
