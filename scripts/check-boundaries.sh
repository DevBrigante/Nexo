#!/bin/bash
# Checks the boundaries between modules. Never prints the content of the lines, only where and why.
set -euo pipefail
export LC_ALL=C

cd "$(dirname "$0")/.."

violations=0

comment='^[[:space:]]*//'

# search <grep arguments>
# An unreadable file or a grep that cannot run becomes a line of the result, so it is never taken for "nothing found".
search() {
    grep "$@" < /dev/null || [ $? -eq 1 ] || echo "grep failed"
}

# check <reason> <expression> <file>...
# One search for all the files: a search per file takes the processor from the tests that have a deadline.
check() {
    local reason=$1 expression=$2 file number line
    shift 2
    [ "$#" -gt 0 ] || return 0
    while IFS=: read -r file number line; do
        if [[ $line =~ $comment ]]; then continue; fi
        # There is no number when grep reports a binary file or fails.
        printf '%s%s: %s\n' "$file" "${number:+:$number}" "$reason"
        violations=1
    done < <(search -HnE -e "$expression" -- "$@")
}

import='(^|;)[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*((public|internal|package|private|fileprivate)[[:space:]]+)?import[[:space:]]+((class|struct|enum|protocol|func|var|let|typealias)[[:space:]]+)?'
end='([.;[:space:]]|$)'
before='(^|[^A-Za-z0-9_])'
after='($|[^A-Za-z0-9_])'

tcp="${import}Network${end}|${before}(NWListener|NWConnection|AF_INET6?|PF_INET6?|sockaddr_in6?|getaddrinfo|CFSocket[A-Za-z]*|SocketPort|IPPROTO_TCP)${after}"
https="${before}URLSession"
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

process="${before}(Process|NSTask)([[:space:]]*[(]|[.](init|run|launchedProcess))"

# The files each rule looks at. Without any for a rule, there is nothing to break it.
all=() outsideFeedback=() outsideWindow=() outsideEmulator=() outsideGit=() window=() interface=() outsideAppearance=() swiftUI=() package=()

while IFS= read -r file; do
    all+=("$file")
    case "$file" in
        Sources/NexoService/* | Sources/nexo-service/* | Sources/NexoMCP/* | Sources/nexo-mcp/* | Sources/NexoCodex/* | Sources/nexo-cli/* | Sources/CNexoPosix/* | Sources/NexoProtocol/* | Sources/NexoProcess/* | Sources/NexoStorage/* | Sources/NexoHandoff/* | Sources/NexoChat/* | Sources/NexoChatStorage/* | Sources/NexoUpdate/* | Sources/NexoFeedback/* | Sources/NexoCanvas/* | Sources/NexoTerminal/*)
            outsideWindow+=("$file")
            ;;
    esac
    case "$file" in
        */TerminalEmulator.swift) ;;
        Sources/NexoService/* | Sources/nexo-service/* | Sources/NexoMCP/* | Sources/nexo-mcp/* | Sources/NexoCodex/* | Sources/nexo-cli/* | Sources/NexoProtocol/* | Sources/NexoProcess/* | Sources/NexoStorage/* | Sources/NexoHandoff/* | Sources/NexoChat/* | Sources/NexoChatStorage/* | Sources/NexoUpdate/* | Sources/NexoFeedback/*) outsideEmulator+=("$file") ;;
    esac
    case "$file" in
        # Sends a feedback, and only that. No other file of its module may.
        Sources/NexoFeedback/FeedbackTransport.swift) ;;
        *) outsideFeedback+=("$file") ;;
    esac
    case "$file" in
        Sources/NexoService/GitCommand.swift | Sources/NexoUI/AgentCLIRunner.swift) ;;
        *) outsideGit+=("$file") ;;
    esac
    case "$file" in
        Sources/NexoUI/Appearance/*) ;;
        *) outsideAppearance+=("$file") ;;
    esac
    case "$file" in
        Sources/NexoUI/Appearance/*) ;;
        Sources/NexoUI/*) window+=("$file") interface+=("$file") ;;
        Sources/Nexo/*) interface+=("$file") ;;
    esac
done < <(find Sources \( -type f -o -type l \) \( -name '*.swift' -o -name '*.c' -o -name '*.h' -o -name '*.m' \))

# `Color` is also a SwiftTerm type; it is an interface color only where SwiftUI is present.
# If this search fails, its "grep failed" line is not a file, so the check of these files fails too.
while IFS= read -r file; do
    swiftUI+=("$file")
done < <(search -lE -e "${import}SwiftUI${end}" -- ${outsideAppearance[@]+"${outsideAppearance[@]}"})

while IFS= read -r file; do
    package+=("$file")
done < <(find scripts Package.swift \( -type f -o -type l \) ! -name check-boundaries.sh)

# In bash 3.2 an empty list counts as an unset variable, hence `${list[@]+...}`.
check "graphical interface outside the window" "${import}(AppKit|SwiftUI|Cocoa)${end}" ${outsideWindow[@]+"${outsideWindow[@]}"}
check "SwiftTerm outside TerminalEmulator.swift" "${import}SwiftTerm${end}" ${outsideEmulator[@]+"${outsideEmulator[@]}"}
check "process outside GitCommand.swift" "$process" ${outsideGit[@]+"${outsideGit[@]}"}
check "TCP or network" "$tcp" ${all[@]+"${all[@]}"}
check "TCP or network" "$https" ${outsideFeedback[@]+"${outsideFeedback[@]}"}
check "force option" '--force' ${all[@]+"${all[@]}"} ${package[@]+"${package[@]}"}
check "measure outside Appearance" "$measure" ${window[@]+"${window[@]}"}
check "color outside Appearance" "$implicitColor" ${interface[@]+"${interface[@]}"}
check "font outside Appearance" "$implicitFont" ${interface[@]+"${interface[@]}"}
check "color outside Appearance" "$color" ${outsideAppearance[@]+"${outsideAppearance[@]}"}
check "font outside Appearance" "$font" ${outsideAppearance[@]+"${outsideAppearance[@]}"}
check "SwiftUI color outside Appearance" "$swiftUIColor" ${swiftUI[@]+"${swiftUI[@]}"}

if [ "$violations" -ne 0 ]; then
    exit 1
fi
echo "boundaries: ok"
