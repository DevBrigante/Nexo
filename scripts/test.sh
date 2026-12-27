#!/bin/bash
# Runs the tests, and fails when they did not all run. Something in a test can end the whole process as if all were well:
# `swift test` then gives zero without telling that the others never ran, nor that one had already failed.
#
# Takes the options of `swift test`.
set -euo pipefail

cd "$(dirname "$0")/.."

output=$(mktemp)
trap 'rm -f "$output"' EXIT

swift test --disable-sandbox "$@" 2>&1 | tee "$output"

# Each test target may have a run of its own, and one that ended says nothing of the others.
count() { LC_ALL=C grep -cE "$1" "$output" || true; }
started=$(count 'Test run started\.')
passed=$(count 'Test run with [0-9]+ tests? .*passed after')

if [ "$started" -eq 0 ] || [ "$started" -ne "$passed" ]; then
    echo "test.sh: $started test runs started and $passed reached the end with success" >&2
    exit 1
fi
