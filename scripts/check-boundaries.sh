#!/bin/bash
# Checks the boundaries between modules. Never prints the content of the lines, only where and why.
set -euo pipefail
export LC_ALL=C

cd "$(dirname "$0")/.."

violations=0

# check <file> <reason> <expression>
check() {
    local numbers number
    # Almost every file is clean, and one process is enough to tell. The tests run many copies of this script at once, and
    # with the whole pipeline for each rule and file they took the processor from all the others.
    grep -qE -e "$3" "$1" || return 0
    numbers=$({ grep -nE -e "$3" "$1" || true; } | { grep -vE '^[0-9]+:[[:space:]]*//' || true; } | cut -d: -f1)
    for number in $numbers; do
        printf '%s:%s: %s\n' "$1" "$number" "$2"
        violations=1
    done
}

import='(^|;)[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*((public|internal|package|private|fileprivate)[[:space:]]+)?import[[:space:]]+((class|struct|enum|protocol|func|var|let|typealias)[[:space:]]+)?'
end='([.;[:space:]]|$)'
before='(^|[^A-Za-z0-9_])'
after='($|[^A-Za-z0-9_])'

tcp="${import}Network${end}|${before}(NWListener|NWConnection|AF_INET6?|PF_INET6?|sockaddr_in6?|getaddrinfo|CFSocket[A-Za-z]*|SocketPort|IPPROTO_TCP)${after}|${before}URLSession"
color="${before}(NSColor|CGColor)[[:space:]]*[(.]|${before}UIColor|\"#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})\""
swiftUIColor='(^|[^A-Za-z0-9_.]|SwiftUI\.)Color[[:space:]]*[(.]'
font="${before}NSFont[[:space:]]*[(.]|CTFontCreate|[sS]ystemFont|Font\\.system|\\.font\\(\\."
# Inside the window, a color or font also comes without its type: `.systemBlue`, `.labelColor`, `.menuFont(ofSize:)`.
# Attribute keys such as `.foregroundColor` and the color cases of SwiftTerm are not colors.
implicit='(^|[^]A-Za-z0-9_.)}?!\])\.'
colorName='black|white|gray|darkGray|lightGray|red|green|blue|cyan|yellow|magenta|orange|purple|brown|pink|indigo|mint|teal|clear'
colorName="${colorName}|system(Blue|Brown|Cyan|Gray|Green|Indigo|Mint|Orange|Pink|Purple|Red|Teal|Yellow|Fill)|[a-z]+SystemFill|quinaryLabel"
colorName="${colorName}|(accent|control|grid|highlight|label|link|separator|shadow|text)Color"
colorName="${colorName}|[a-z][A-Za-z]*(Accent|Background|Control|Highlight|Indicator|Label|Text)Colors?"
implicitColor="${implicit}(${colorName})${after}|[cC]olor[?]?[[:space:]]*[=:][[:space:]]*[.]init[[:space:]]*[(]"
implicitFont="${implicit}[a-z][A-Za-z]*Font[[:space:]]*[(]|[fF]ont[?]?[[:space:]]*[=:][[:space:]]*[.]init[[:space:]]*[(]"
# Zero, halves and doubles are positions, not sizes: `x: 0`, `/ 2` and `* 2` are fine anywhere.
measure="${before}[0-9]+\\.[0-9]+${after}|${before}(x|y|dx|dy|width|height|[xy]Radius|size|lineWidth)[[:space:]]*[:=][[:space:]]*[1-9]"
measure="${measure}|CGFloat[[:space:]]*=[[:space:]]*-?[1-9]|${before}(width|height|size|[a-z]+[XY])[[:space:]]*([-+][[:space:]]*[1-9]|[*/][[:space:]]*[13-9])"

while IFS= read -r file; do
    case "$file" in
        Sources/NexoService/* | Sources/nexo-service/* | Sources/CNexoPosix/* | Sources/NexoProtocol/* | Sources/NexoProcess/* | Sources/NexoStorage/* | Sources/NexoCanvas/* | Sources/NexoTerminal/*)
            check "$file" "graphical interface outside the window" "${import}(AppKit|SwiftUI|Cocoa)${end}"
            ;;
    esac
    case "$file" in
        */TerminalEmulator.swift) ;;
        Sources/NexoService/* | Sources/nexo-service/* | Sources/NexoProtocol/* | Sources/NexoProcess/* | Sources/NexoStorage/*)
            check "$file" "SwiftTerm outside TerminalEmulator.swift" "${import}SwiftTerm${end}"
            ;;
    esac
    check "$file" "TCP or network" "$tcp"
    check "$file" "force option" '--force'
    case "$file" in
        Sources/NexoUI/Appearance/*) ;;
        Sources/NexoUI/*) check "$file" "measure outside Appearance" "$measure" ;;
    esac
    case "$file" in
        Sources/NexoUI/Appearance/*) ;;
        Sources/NexoUI/* | Sources/Nexo/*)
            check "$file" "color outside Appearance" "$implicitColor"
            check "$file" "font outside Appearance" "$implicitFont"
            ;;
    esac
    case "$file" in
        Sources/NexoUI/Appearance/*) ;;
        *)
            check "$file" "color outside Appearance" "$color"
            check "$file" "font outside Appearance" "$font"
            # `Color` is also a SwiftTerm type; it is an interface color only where SwiftUI is present.
            if grep -qE -e "${import}SwiftUI${end}" "$file"; then
                check "$file" "SwiftUI color outside Appearance" "$swiftUIColor"
            fi
            ;;
    esac
done < <(find Sources \( -type f -o -type l \) \( -name '*.swift' -o -name '*.c' -o -name '*.h' -o -name '*.m' \))

while IFS= read -r file; do
    check "$file" "force option" '--force'
done < <(find scripts Package.swift \( -type f -o -type l \) ! -name check-boundaries.sh)

if [ "$violations" -ne 0 ]; then
    exit 1
fi
echo "boundaries: ok"
