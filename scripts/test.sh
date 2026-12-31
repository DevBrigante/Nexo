#!/bin/bash
# Runs the tests, and fails when they did not all run. Something in a test can end the whole process as if all were well:
# `swift test` then gives zero without telling that the others never ran, nor that one had already failed.
#
# What failed is said again at the end, where the log of CI is read: in the middle, the tests that passed bury it.
#
# Takes the options of `swift test` and needs its per-test output.
set -euo pipefail

cd "$(dirname "$0")/.."

work=$(mktemp -d)
output=$work/output
stacks=$work/stacks
events=$work/events
watcher=
trap '[ -z "$watcher" ] || kill "$watcher" 2>/dev/null || true; rm -f "$output" "$stacks" "$events"; rmdir "$work" 2>/dev/null || true' EXIT
touch "$output" "$events"

# A test that never gives the main thread back also stops the time limits. `swift test` holds the last lines, so a run
# cancelled from outside does not even tell which test it was. Tells where it stopped, and ends it so the lines come out.
# The lines come in blocks: a run that goes well was seen without any for eight minutes. So the tests also write each event to
# a file, as soon as it happens, and only a run with neither is stuck.
hang_limit=${NEXO_TEST_HANG_LIMIT:-480}
# below <pid>: every process that comes from it, one a line: pid, parent, how long it is there, state and name. Never the
# arguments: the log of CI is public.
below() {
    ps -axo pid=,ppid=,etime=,stat=,ucomm= | awk -v root="$1" '
        { line[$1] = $0; children[$2] = children[$2] " " $1 }
        function tell(pid,  list, n, i) {
            n = split(children[pid], list, " ")
            for (i = 1; i <= n; i++) { print line[list[i]]; tell(list[i]) }
        }
        END { tell(root) }'
}
# where_it_was <pid> <processes it had started>: what each one is, and then where. A test may only be waiting for one.
where_it_was() {
    local child
    echo "test.sh: it had started:"
    printf '%s\n' "$2"
    for child in "$1" $(printf '%s\n' "$2" | awk 'NR <= 8 { print $1 }'); do
        sample "$child" 1 -mayDie -file "$stacks" > /dev/null 2>&1 || continue
        echo "test.sh: process $child was in:"
        # Without the paths of this Mac.
        head -n 160 "$stacks" | grep -vE '^Path:|/Users/' || true
    done
}
written() { cat "$output" "$events" | wc -c; }
watch_for_hang() {
    local last=-1 still=0 size tests pid looking second started
    while sleep 10 > /dev/null 2>&1; do
        # Only the ones of this run: `$$` is still the script.
        tests=$(pgrep -f "$PWD/.build/.*NexoPackageTests" || true)
        tests=$(below $$ | awk -v found="$(echo $tests)" '
            BEGIN { n = split(found, list, " "); for (i = 1; i <= n; i++) wanted[list[i]] = 1 }
            $1 in wanted { print $1 }' || true)
        size=$(written)
        if [ -z "$tests" ] || [ "$size" != "$last" ]; then
            last=$size
            still=0
            continue
        fi
        still=$((still + 10))
        [ "$still" -ge "$hang_limit" ] || continue
        for pid in $tests; do
            echo "test.sh: no test began or ended for $still s, in process $pid" >&2
            echo "test.sh: the last events:" >&2
            tail -n 4 "$events" | LC_ALL=C grep -oE '"(kind|testID)" ?: ?"([^"\\]|\\.)*"' >&2 || true
            started=$(below "$pid" || true)
            # Looking may hang too, and the end of the tests does not wait for that.
            where_it_was "$pid" "$started" >&2 &
            looking=$!
            for ((second = 0; second < ${NEXO_TEST_LOOK_LIMIT:-60}; second++)); do
                kill -0 "$looking" 2>/dev/null || break
                sleep 1
            done
            # shellcheck disable=SC2046
            kill -KILL "$looking" $(below "$looking" | awk '{ print $1 }') 2>/dev/null || true
            wait "$looking" 2>/dev/null || true
            # Looking takes a while, and the tests may have gone on.
            if [ "$(written)" != "$last" ]; then
                echo "test.sh: the tests went on, so process $pid stays" >&2
                break
            fi
            # Asks again, because the number may belong to another process by now. What it had started goes too: it may hold
            # the output open, and then `swift test` would never seem over.
            [ -n "$(below $$ | awk -v pid="$pid" '$1 == pid')" ] || continue
            echo "test.sh: process $pid is ended" >&2
            # shellcheck disable=SC2046
            kill -KILL "$pid" $(below "$pid" | awk '{ print $1 }') 2>/dev/null || true
        done
        last=-1
        still=0
    done
}
watch_for_hang &
watcher=$!

status=0
# The last one is the one that counts, so the file is ours.
swift test --disable-sandbox "$@" --event-stream-output-path "$events" 2>&1 | tee "$output" || status=$?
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
