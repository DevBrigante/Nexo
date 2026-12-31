#!/bin/bash
# Repeats one test, which once waited 60 s for a process that never ended, and tells where that process was.
# A normal run takes 0.1 s, so a `fake-peer` seen in two looks 8 s apart is stuck. It never kills anything: the test does.
set -uo pipefail

name='expected program is accepted on both sides'
rounds=${1:-300}
seconds=${2:-1200}
out=$(mktemp -d)

watch_peers() {
    local before= now pid
    while sleep 8; do
        now=$(pgrep -x fake-peer || true)
        for pid in $now; do
            grep -qx "$pid" <<<"$before" || continue
            [ -e "$out/$pid" ] && continue
            {
                echo "=== stuck: $pid"
                ps -o pid,ppid,stat,wchan,etime,time,command -p "$pid"
                lsof -a -p "$pid" -d 0-9
                sample "$pid" 2 -mayDie -file "$out/$pid.sample" > /dev/null 2>&1
                sed -n '1,90p' "$out/$pid.sample"
                echo "=== the program of the tests"
                pgrep -f NexoPackageTests | while read -r tests; do
                    ps -o pid,stat,etime,command -p "$tests"
                    lsof -a -p "$tests" -U
                done
            } > "$out/$pid" 2>&1
        done
        before=$now
    done
}
watch_peers &
watcher=$!

passed=0 failed=0 empty=0 load=
SECONDS=0
for ((round = 1; round <= rounds && SECONDS < seconds; round++)); do
    # The second half has every processor busy, as when other things run on the machine.
    if [ -z "$load" ] && { [ "$round" -gt $((rounds / 2)) ] || [ "$SECONDS" -gt $((seconds / 2)) ]; }; then
        echo "round $round: busy processors from here on"
        for _ in $(seq "$(sysctl -n hw.ncpu)"); do yes > /dev/null & load="$load $!"; done
    fi
    swift test --disable-sandbox --skip-build --no-parallel --filter "$name" > "$out/round" 2>&1
    if ! grep -q 'accepted on both sides.* started' "$out/round"; then
        empty=$((empty + 1))
        [ "$empty" -lt 3 ] || { echo "the test is not running:"; tail -20 "$out/round"; break; }
    elif grep -q 'Test run with 1 test.* passed after' "$out/round"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "round $round failed:"
        grep -E '✘|END ' "$out/round"
    fi
done
kill "$watcher" $load 2> /dev/null
wait 2> /dev/null
find "$out" -type f -name '[0-9]*' ! -name '*.sample' -exec cat {} +
echo "RESULT: $passed passed, $failed failed, $empty did not run, in $SECONDS s"
[ "$passed" -gt 0 ] && [ "$failed" -eq 0 ] && [ "$empty" -eq 0 ]
