#!/bin/bash
# Prints the build number: how many commits of main are in this one. It grows with every commit of main, and any clone gives the
# same. A branch, or the merge commit that CI makes of a pull request, has the number of the main it includes, and so never one
# that main has yet to reach. Without the whole history there is no number.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    echo "build-number: $1" >&2
    exit 1
}

# In a folder inside another repository, Git would count the commits of that one.
above=$(git rev-parse --show-cdup 2>/dev/null) && [ -z "$above" ] || fail "this folder is not the root of a Git clone"
[ "$(git rev-parse --is-shallow-repository)" = false ] || fail "this clone is shallow, and the commits cannot be counted"

main=
for name in refs/remotes/origin/main refs/heads/main; do
    if git rev-parse --verify --quiet "$name^{commit}" >/dev/null; then
        main=$name
        break
    fi
done
[ -n "$main" ] || fail "there is no main branch here"

all=$(git rev-list --count HEAD --)
outside=$(git rev-list --count HEAD "^$main" --)
build=$((all - outside))
[ "$build" -gt 0 ] || fail "this commit has nothing of main"
echo "$build"
