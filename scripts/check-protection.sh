#!/bin/bash
# Checks an assembled Nexo.app: no library of someone else loads in it, core binaries never link Sparkle and have zero
# entitlements, only the dedicated production updater helper carries com.apple.security.cs.disable-library-validation (and
# nothing else), the service has no options, only its own window talks to it, and the helper of the agents gets nothing
# outside a terminal of Nexo. Prints no path. Ends with 0 only when nothing failed and the socket was proved, and with 75
# when nothing failed but this Mac refuses the socket. With System Integrity Protection off the libraries cannot be proved:
# it says so, and goes on.
set -euo pipefail
export LC_ALL=C

fail() {
    echo "check-protection: $1" >&2
    exit 1
}

[ $# -eq 1 ] && [ -d "$1" ] || fail "usage: check-protection.sh <Nexo.app>"
app=$(cd "$1" && pwd)
probes=$(cd "$(dirname "$0")/probes" && pwd)
window="$app/Contents/MacOS/Nexo"
service="$app/Contents/MacOS/nexo-service"
helper="$app/Contents/MacOS/nexo-mcp"
command="$app/Contents/MacOS/nexo-cli"
updater_app="$app/Contents/Helpers/NexoUpdater.app"
updater="$updater_app/Contents/MacOS/NexoUpdater"
sparkle_license_sha="389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe"

# The path of a socket has at most 103 bytes, and the temporary folder may take most of them.
temporary=${TMPDIR:-/tmp}
temporary=${temporary%/}
short=yes
if [ ${#temporary} -gt 60 ]; then
    if [ -w /tmp ]; then temporary=/tmp; else short=no; fi
fi
work=$(mktemp -d "$temporary/nexo-check.XXXXXX")
running=
finish() {
    if [ -n "$running" ]; then kill -9 "$running" 2>/dev/null || true; fi
    rm -rf "$work"
}
trap finish EXIT
export NEXO_HOME="$work/h"

# run <command>: its exit code goes to `code`, or `timeout` after 10 seconds. Descriptor 3 is there for whoever takes one.
run() {
    code=
    "$@" >"$work/output" 2>/dev/null 3</dev/null &
    running=$!
    for ((i = 0; i < 200; i++)); do
        if ! kill -0 "$running" 2>/dev/null; then
            code=0
            wait "$running" || code=$?
            running=
            return
        fi
        sleep 0.05
    done
    kill -9 "$running" 2>/dev/null || true
    wait "$running" 2>/dev/null || true
    running=
    code=timeout
}

verify_runtime_no_entitlements() {
    local target=$1 name=$2
    codesign --verify --strict "$target" 2>/dev/null || fail "$name: invalid signature"
    codesign -d --verbose=2 "$target" 2>&1 | grep -E '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' >/dev/null ||
        fail "$name: signed without the hardened runtime"
    local entitlements
    entitlements=$(codesign -d --entitlements - --xml "$target" 2>/dev/null) || fail "$name: unreadable entitlements"
    [ -z "$entitlements" ] || fail "$name: has entitlements"
}

# 1. The signature, entitlements, and Sparkle isolation.
for program in "$window" "$service" "$helper" "$command"; do
    name=$(basename "$program")
    verify_runtime_no_entitlements "$program" "$name"
    linked=$(otool -L "$program" 2>/dev/null) || fail "$name: unreadable linked libraries"
    if printf '%s\n' "$linked" | grep -iq 'sparkle'; then
        fail "$name: links Sparkle"
    fi
done

channel=$(plutil -extract NexoChannel raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
if [ "$channel" = production ]; then
    [ -d "$updater_app" ] && [ -x "$updater" ] || fail "NexoUpdater: missing in production bundle"
    codesign --verify --strict "$updater_app" 2>/dev/null || fail "NexoUpdater: invalid signature"
    codesign -d --verbose=2 "$updater_app" 2>&1 | grep -E '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' >/dev/null ||
        fail "NexoUpdater: signed without the hardened runtime"
    updater_entitlements=$(codesign -d --entitlements - --xml "$updater_app" 2>/dev/null) ||
        fail "NexoUpdater: unreadable entitlements"
    [ -n "$updater_entitlements" ] || fail "NexoUpdater: missing required entitlement"
    /usr/bin/python3 -c '
import plistlib, sys
data = sys.stdin.buffer.read()
plist = plistlib.loads(data)
expected = {"com.apple.security.cs.disable-library-validation": True}
if plist != expected:
    sys.exit(1)
' <<<"$updater_entitlements" || fail "NexoUpdater: unexpected entitlements"

    fw="$updater_app/Contents/Frameworks/Sparkle.framework"
    [ -d "$fw" ] || fail "NexoUpdater: missing Sparkle.framework"
    [ ! -e "$fw/Versions/B/XPCServices" ] && [ ! -L "$fw/Versions/B/XPCServices" ] &&
        [ ! -e "$fw/XPCServices" ] && [ ! -L "$fw/XPCServices" ] ||
        fail "Sparkle.framework: contains XPCServices"
    verify_runtime_no_entitlements "$fw/Versions/B/Autoupdate" "Sparkle Autoupdate"
    verify_runtime_no_entitlements "$fw/Versions/B/Updater.app" "Sparkle Updater.app"
    verify_runtime_no_entitlements "$fw" "Sparkle.framework"

    for lic in "$app/Contents/Resources/Sparkle-LICENSE.txt" "$updater_app/Contents/Resources/Sparkle-LICENSE.txt"; do
        [ -f "$lic" ] || fail "Sparkle-LICENSE.txt: missing"
        actual_sha=$(shasum -a 256 "$lic" | awk '{print $1}')
        [ "$actual_sha" = "$sparkle_license_sha" ] || fail "Sparkle-LICENSE.txt: checksum mismatch"
    done

    /usr/bin/python3 - "$app/Contents/Info.plist" <<'PY' || fail "Info.plist: unsafe Sparkle settings"
import plistlib, sys
with open(sys.argv[1], "rb") as fp:
    info = plistlib.load(fp)
required_true = [
    "SURequireSignedFeed",
    "SUVerifyUpdateBeforeExtraction",
    "SURequireFeedBundleIdentifier",
]
required_false = [
    "SUAllowsKeyRotationBeforeExtraction",
    "SUAllowsPackageUpdates",
    "SUAllowsAutomaticUpdates",
    "SUEnableAutomaticChecks",
    "SUEnableSystemProfiling",
]
if any(info.get(k) is not True for k in required_true):
    sys.exit(1)
if info.get("SUSignedFeedFailureExpirationInterval") != 0:
    sys.exit(1)
if any(info.get(k) is not False for k in required_false):
    sys.exit(1)
PY

    run "$updater" --probe
    [ "$code" = 64 ] || fail "NexoUpdater: takes an option"
    run "$updater"
    [ "$code" != 0 ] && [ "$code" != timeout ] || fail "NexoUpdater: accepted direct invocation without window socket"
else
    [ ! -e "$updater_app" ] || fail "NexoUpdater: present outside production channel"
    if find "$app" -name 'Sparkle.framework' -print -quit | grep -q .; then
        fail "Sparkle.framework: present outside production channel"
    fi
    /usr/bin/python3 - "$app/Contents/Info.plist" <<'PY' || fail "Info.plist: Sparkle keys present outside production"
import plistlib, sys
with open(sys.argv[1], "rb") as fp:
    info = plistlib.load(fp)
if any(k.startswith("SU") for k in info):
    sys.exit(1)
PY
fi

# 1b. Enumerate EVERY Mach-O binary inside the bundle: enforce hardened runtime everywhere and refuse
# any entitlement on any Mach-O other than the dedicated production NexoUpdater helper.
/usr/bin/python3 - "$app" >"$work/machos.nul" <<'PY' || fail "failed to enumerate Mach-O binaries"
import os, sys
root = sys.argv[1]
MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
def on_error(_):
    sys.exit(2)
for dirpath, dirnames, filenames in os.walk(root, followlinks=False, onerror=on_error):
    dirnames.sort()
    for name in sorted(filenames):
        full = os.path.join(dirpath, name)
        if os.path.islink(full) or not os.path.isfile(full):
            continue
        try:
            with open(full, "rb") as fp:
                head = fp.read(4)
        except OSError:
            sys.exit(2)
        if head in MAGICS:
            sys.stdout.buffer.write(full.encode("utf-8") + b"\0")
PY
while IFS= read -r -d '' macho; do
    rel=${macho#"$app/"}
    if [ "$channel" = production ] && [ "$macho" = "$updater" ]; then
        codesign --verify --strict "$macho" 2>/dev/null || fail "$rel: invalid signature"
        codesign -d --verbose=2 "$macho" 2>&1 | grep -E '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' >/dev/null ||
            fail "$rel: signed without the hardened runtime"
        ent=$(codesign -d --entitlements - --xml "$macho" 2>/dev/null) || fail "$rel: unreadable entitlements"
        /usr/bin/python3 -c '
import plistlib, sys
data = sys.stdin.buffer.read()
if not data or plistlib.loads(data) != {"com.apple.security.cs.disable-library-validation": True}:
    sys.exit(1)
' <<<"$ent" || fail "$rel: unexpected entitlements"
    else
        verify_runtime_no_entitlements "$macho" "$rel"
    fi
done <"$work/machos.nul"

# 2. A real library. The same service without the protection loads it, or the test would prove nothing.
xcrun clang -dynamiclib -o "$work/injected.dylib" "$probes/injected.c"
cp "$service" "$work/unprotected"
codesign -f -s - "$work/unprotected" 2>/dev/null
# loads <command>: whether the library loads in it. The exit code stays in `code`.
loads() {
    rm -f "$work/mark"
    run env DYLD_INSERT_LIBRARIES="$work/injected.dylib" NEXO_PROBE_MARK="$work/mark" "$@"
    [ -e "$work/mark" ]
}
# With System Integrity Protection (SIP) off, macOS may let the library in whatever the signature says, so this Mac proves
# nothing. Only that exact answer counts as off: any other, or none, is held to the same as on.
sip=unknown
if answer=$(/usr/bin/csrutil status 2>/dev/null); then
    case "$answer" in
        "System Integrity Protection status: enabled.") sip=enabled ;;
        "System Integrity Protection status: disabled.") sip=disabled ;;
        *) sip="unknown, csrutil said: $(printf '%s' "$answer" | tr -s '[:space:]' ' ')" ;;
    esac
fi
# keeps_out <name> <command>
keeps_out() {
    local name=$1
    shift
    if loads "$@" && [ "$sip" != disabled ]; then fail "$name: a library of someone else loads (SIP: $sip)"; fi
}
# An option makes the service leave at once, long after the libraries are in.
loads "$work/unprotected" --probe || fail "the test library does not load even without the protection (SIP: $sip)"
keeps_out nexo-service "$service" --probe
keeps_out nexo-mcp "$helper" --probe
[ "$code" = 64 ] || fail "nexo-mcp: takes an option"
keeps_out nexo-cli "$command" --probe
[ "$code" = 64 ] || fail "nexo-cli: takes an option"
keeps_out Nexo "$window" --check-resources
[ "$code" = 0 ] || fail "Nexo: does not start with DYLD_INSERT_LIBRARIES set (SIP: $sip)"
if [ "$sip" = disabled ]; then
    echo "check-protection: bloqueio de bibliotecas NÃO PROVADO nesta máquina: a Proteção da Integridade do Sistema (SIP) está desligada"
fi

# 3. The options of the tests: with them, a program could have the real service open a shell of its own. 64 is a refusal.
refuses() {
    run "$service" "$@"
    [ "$code" = 64 ] || fail "nexo-service: takes $1"
}
refuses --descriptors 3
refuses --accept-from 3
refuses --trust 00
refuses --store
refuses --plugged-in
refuses --shell /usr/bin/false
refuses --agents /
for option in --store --plugged-in "--trust 00" "--shell /usr/bin/false" "--agents /"; do
    # shellcheck disable=SC2086
    refuses $option --descriptors 3
    # shellcheck disable=SC2086
    refuses --descriptors 3 --accept-from 3 $option
done

# 4. The socket: the window and the service confirm each other, and another program only gets the version. That program is
# built first, because the service leaves by itself 5 seconds after the window does.
xcrun clang -o "$work/stranger" "$probes/stranger.c"
if [ "$short" = no ]; then
    code=75
else
    run "$window" --check-service
fi
case "$code" in
    0) [ "$(cat "$work/output")" = ok ] || fail "Nexo: --check-service printed something else" ;;
    75)
        echo "check-protection: socket não provado aqui"
        exit 75
        ;;
    *) fail "Nexo: does not confirm its own service" ;;
esac
run "$work/stranger" "$NEXO_HOME/service/nexo.sock"
[ "$code" = 0 ] || fail "nexo-service: did not answer another program"
expected='{"body":{"ok":{"terminals":[],"version":N}},"n":1}
{"body":{"error":"versionMismatch"},"n":1}
{"body":{"error":"versionMismatch"},"n":1}
closed
{"body":{"ok":{"terminals":[],"version":N}},"n":1}'
[ "$(sed -E 's/"version":[0-9]+/"version":N/' "$work/output")" = "$expected" ] ||
    fail "nexo-service: another program gets more than the version"

# 5. The other socket: this script runs in no terminal of that service, so the helper is told only that. By now the service may
# have left by itself, and then the window starts another.
# asks: one request, and the input stays open until the answer comes, because the helper leaves with whoever started it.
asks() {
    {
        echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"previous_context","arguments":{}}}'
        for ((j = 0; j < 80; j++)); do
            if [ -s "$work/output" ]; then break; fi
            sleep 0.1
        done
    } | "$helper"
}
answer() { printf '{"id":1,"jsonrpc":"2.0","result":{"content":[{"text":"%s","type":"text"}],"isError":true}}' "$1"; }
closed=$(answer "O Nexo não está aberto, ou não aceita pedidos de agentes.")
unrecognized=$(answer "O Nexo não reconheceu este agente em nenhum dos seus terminais. Nada foi enviado.")
for tries in 1 2 3; do
    run asks
    [ "$code" = 0 ] || fail "nexo-mcp: did not answer"
    if [ "$(cat "$work/output")" != "$closed" ] || [ "$tries" = 3 ]; then break; fi
    run "$window" --check-service
    [ "$code" = 0 ] || fail "Nexo: does not confirm its own service"
done
[ "$(cat "$work/output")" = "$unrecognized" ] || fail "nexo-service: a program outside its terminals is not refused"
if [ "$sip" != disabled ]; then echo "protection: ok"; fi
