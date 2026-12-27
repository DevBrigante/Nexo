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

if ! LC_ALL=C grep -qE 'Test run with [0-9]+ tests? .*passed after' "$output"; then
    echo "test.sh: the tests stopped before the end" >&2
    exit 1
fi
