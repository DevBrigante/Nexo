#!/bin/bash
# Runs the tests, and fails when they did not all run. Something in a test can end the whole process as if all were well:
# `swift test` then gives zero without telling that the others never ran, nor that one had already failed.
#
# What failed is said again at the end, where the log of CI is read: in the middle, the tests that passed bury it.
#
# Takes the options of `swift test` and needs its per-test output.
set -euo pipefail

cd "$(dirname "$0")/.."

output=$(mktemp)
stacks=$(mktemp)
watcher=
trap '[ -z "$watcher" ] || kill "$watcher" 2>/dev/null || true; rm -f "$output" "$stacks"' EXIT

# A test that never gives the main thread back also stops the time limits. `swift test` holds the last lines, so a run
# cancelled from outside does not even tell which test it was. Tells where it stopped, and ends it so the lines come out.
# The lines come in blocks: a run that goes well was seen without any for almost four minutes.
hang_limit=${NEXO_TEST_HANG_LIMIT:-480}
# below <pid>: every process that comes from it, one a line: pid, parent, how long it is there, state and command.
below() {
    ps -axo pid=,ppid=,etime=,stat=,command= | awk -v root="$1" '
        { line[$1] = $0; children[$2] = children[$2] " " $1 }
        function tell(pid,  list, n, i) {
            n = split(children[pid], list, " ")
            for (i = 1; i <= n; i++) { print substr(line[list[i]], 1, 300); tell(list[i]) }
        }
        END { tell(root) }'
}
watch_for_hang() {
    local last=-1 still=0 size tests pid
    while sleep 10 > /dev/null 2>&1; do
        tests=$(pgrep -f "$PWD/.build/.*NexoPackageTests" || true)
        size=$(wc -c < "$output")
        if [ -z "$tests" ] || [ "$size" -ne "$last" ]; then
            last=$size
            still=0
            continue
        fi
        still=$((still + 10))
        [ "$still" -ge "$hang_limit" ] || continue
        for pid in $tests; do
            sample "$pid" 2 -mayDie -file "$stacks" > /dev/null 2>&1 || true
            echo "test.sh: no output for $still s, so process $pid is ended. It was in:" >&2
            head -n 160 "$stacks" >&2
            # A test may only be waiting for one of these.
            echo "test.sh: what it had started:" >&2
            below "$pid" >&2 || true
            below "$pid" | awk '{ print $1 }' | head -n 8 | while read -r child; do
                sample "$child" 1 -mayDie -file "$stacks" > /dev/null 2>&1 || continue
                echo "test.sh: process $child was in:" >&2
                grep -A 40 '^Call graph' "$stacks" >&2 || true
            done || true
            kill -KILL "$pid" 2>/dev/null || true
        done
        last=-1
        still=0
    done
}
watch_for_hang &
watcher=$!

status=0
swift test --disable-sandbox "$@" 2>&1 | tee "$output" || status=$?
kill "$watcher" 2>/dev/null || true
# Without it, bash tells that the watcher was ended as if it were a failure.
wait "$watcher" 2>/dev/null || true
watcher=

# Swift Testing can color its symbols, including the space after an SF Symbol.
plain_output() { LC_ALL=C sed -E $'s/\033\\[[0-9;]*m//g' "$output"; }

# Each test target may have a run of its own, and one that ended says nothing of the others.
count() { plain_output | LC_ALL=C grep -cE "$1" || true; }
started=$(count 'Test run started\.')
passed=$(count 'Test run with [1-9][0-9]* tests? .*passed after')

if [ "$started" -eq 0 ] || [ "$started" -ne "$passed" ]; then
    echo "test.sh: $started test runs started and $passed passed with a positive test count" >&2
    [ "$status" -ne 0 ] || status=1
fi

# The run summary includes skipped tests. Look for completed tests separately.
event_prefix='^[^[:space:]]+[[:space:]]+((●)+[[:space:]]+)?'
completed=$(count "$event_prefix"'Test .*(\)|")( with [1-9][0-9]* test cases?)? passed after [0-9].*\.$')
if [ "$completed" -eq 0 ]; then
    echo "test.sh: no passing tests reported by Swift Testing" >&2
    [ "$status" -ne 0 ] || status=1
fi

skips=$(plain_output | LC_ALL=C grep -E "$event_prefix"'(Test|Suite) .* skipped(\.$|: ")' || true)
if [ -n "$skips" ]; then
    printf 'test.sh: Swift Testing reported these skips:\n%s\n' "$skips"
fi

if [ "$status" -ne 0 ]; then
    # Each failure, with the lines that explain it.
    LC_ALL=C awk '
        / recorded an issue / { explains = 1; print; next }
        explains && /^ *↳/ { print; next }
        { explains = 0 }
    ' "$output" >&2
fi
exit "$status"
