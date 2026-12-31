# Shared by setup-keys.sh and make-appcast.sh, which source it. It never runs by itself. Works with the bash 3.2 of macOS.
#
# How secrets are kept:
# - They are only in variables that are not exported, and go to other programs through pipes made by `printf`, which is part of
#   bash. So they are never arguments (`ps`), environment or files. No here-strings either: bash writes them to a file.
# - `security` takes passwords from arguments only, so its commands go through the standard input of `security -i`.
# - The keychain is open only while something is read from it or written to it.
# - What the programs say when they fail is not repeated, because it may have the secret in it.
set +x +a
set -euo pipefail
export LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
ulimit -c 0

keychain="$HOME/Library/Keychains/nexo-release.keychain-db"
certificate_name="Nexo Self-Signed Release"
seed_service=nexo.eddsa.seed
seed_account=local.nexo.desktop

# One that came exported from the shell of the person would stay exported.
secrets=(keychain_phrase backup_phrase typed signing_pem transport_phrase test_phrase seed payload quoted command_line
    restored_seed restored_phrase restored_p12)
drop_secrets() { unset "${secrets[@]}"; }
drop_secrets

say() { printf '%s\n' "$@"; }

# stop <what happened> <what to do>
stop() {
    has_explained=yes
    printf '\nPAREI: %s\n' "$1" >&2
    printf 'O que fazer: %s\n' "$2" >&2
    exit 1
}

has_explained=no
work=
terminal_settings=
temporary_keychains=()
known_list=
known_default=

# clean_up_more is what each script has to undo besides this.
clean_up_more() { :; }
clean_up() {
    local status=$? one
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    drop_secrets
    [ ! -e "$keychain" ] || security lock-keychain "$keychain" >/dev/null 2>&1
    clean_up_more
    for one in ${temporary_keychains[@]+"${temporary_keychains[@]}"}; do
        [ ! -e "$one" ] || security delete-keychain "$one" >/dev/null 2>&1
    done
    keep_search_list
    if [ -n "$work" ]; then
        rm -rf "$work"
        [ ! -e "$work" ] || printf '\nATENÇÃO: não consegui apagar a pasta temporária %s. Apague-a.\n' "$work" >&2
    fi
    [ -z "$terminal_settings" ] || stty "$terminal_settings" 2>/dev/null
    if [ "$status" -gt 128 ]; then
        printf '\nInterrompido.\n' >&2
    elif [ "$status" -ne 0 ] && [ "$has_explained" = no ]; then
        printf '\nPAREI: um comando do macOS falhou sem explicação.\nO que fazer: rode de novo. Se repetir, avise o líder do Nexo.\n' >&2
    fi
    if [ "$status" -ne 0 ]; then
        printf '\nO chaveiro ficou trancado e os arquivos temporários foram apagados. Pode rodar o mesmo comando de novo.\n' >&2
    fi
    exit "$status"
}

# start <name>: checks the terminal, and from here on every way out goes through clean_up.
start() {
    [ "$(uname -s)" = Darwin ] || stop "este script só funciona no macOS." "rode no seu Mac."
    [ "$(id -u)" -ne 0 ] || stop "o script está rodando como administrador." "rode sem sudo."
    [ -t 0 ] && [ -t 1 ] || stop "o script precisa de uma janela do Terminal." "rode direto no Terminal, sem redirecionar."
    terminal_settings=$(stty -g)
    trap clean_up EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    # Paused, it would keep secrets in memory for as long as the person forgot it.
    trap '' TSTP
    # Nothing typed shows, not even what is typed too early. `ask` turns it on for answers that are not secret.
    stty -echo
    known_list=$(security list-keychains -d user 2>/dev/null) || known_list=
    known_default=$(security default-keychain -d user 2>/dev/null) || known_default=
    work=$(mktemp -d "${TMPDIR:-/tmp}/nexo-$1.XXXXXX")
    work=$(cd "$work" && pwd -P)
    # sign_update reads the key from a file named "-" when the current folder has one.
    cd "$work"
}

# The search list and the default keychain belong to the person. Creating a keychain may change both.
keep_search_list() {
    local now line paths=()
    now=$(security list-keychains -d user 2>/dev/null) || return 0
    if [ -n "$known_list" ] && [ "$now" != "$known_list" ]; then
        while IFS= read -r line; do
            line=${line#*\"}
            paths+=("${line%\"*}")
        done < <(printf '%s\n' "$known_list")
        security list-keychains -d user -s "${paths[@]}"
    fi
    now=$(security default-keychain -d user 2>/dev/null) || return 0
    if [ -n "$known_default" ] && [ "$now" != "$known_default" ]; then
        line=${known_default#*\"}
        security default-keychain -d user -s "${line%\"*}"
    fi
}

# ask <question>: the answer, which is not a secret, goes to `answer`. "sair" ends the script.
ask() {
    stty echo
    printf '\n%s\n> ' "$1"
    IFS= read -r answer || stop "a janela parou de responder." "rode de novo para continuar."
    stty -echo
    [ "$answer" != sair ] || stop "você pediu para sair." "rode de novo quando quiser; continuo deste ponto."
}

# ask_secret <question>: what was typed goes to `typed`, and nothing shows.
ask_secret() {
    printf '%s: ' "$1"
    IFS= read -r typed || stop "a janela parou de responder." "rode de novo para continuar."
    printf '\n'
}

# security_command <word>...: runs one command of `security` without its words being arguments. Inside quotes, \ is an escape.
security_command() {
    local word letter at
    command_line=
    for word in "$@"; do
        quoted=
        for ((at = 0; at < ${#word}; at++)); do
            letter=${word:at:1}
            case "$letter" in '\' | '"') quoted="$quoted\\" ;; esac
            quoted="$quoted$letter"
        done
        command_line="$command_line \"$quoted\""
    done
    printf '%s\n' "$command_line" | security -i >/dev/null 2>&1
}

# open_keychain <path> <phrase>. An open keychain accepts any phrase, so it is locked first.
open_keychain() {
    security lock-keychain "$1" >/dev/null 2>&1 && security_command unlock-keychain -p "$2" "$1"
}

close_keychain() {
    security lock-keychain "$1" >/dev/null 2>&1 || stop "não consegui trancar o chaveiro $1." "feche o Terminal e avise o líder do Nexo."
}

# Asks for the phrase of the dedicated keychain until it opens, and leaves it in `keychain_phrase`, with the keychain open.
unlock_release_keychain() {
    local attempt
    for attempt in 1 2 3; do
        ask_secret "Senha do chaveiro do Nexo"
        if open_keychain "$keychain" "$typed"; then
            keychain_phrase=$typed
            typed=
            return 0
        fi
        say "Essa senha não abre o chaveiro."
    done
    stop "a senha do chaveiro não conferiu 3 vezes." "procure no gerenciador de senhas a senha do chaveiro do Nexo e rode de novo."
}

# identity_in <keychain>: the SHA-1 of the certificate, or nothing unless there is exactly one with its private key.
identity_in() {
    security find-identity -p codesigning "$1" 2>/dev/null |
        awk -v name="\"$certificate_name\"" 'index($0, name) && length($2) == 40 && !seen[$2]++ { found = $2; count++ }
            END { if (count == 1) print found }'
}

# Puts the private seed of the dedicated keychain, which has to be open, in `seed`. Empty when there is none.
read_seed() {
    seed=$(security find-generic-password -a "$seed_account" -s "$seed_service" -w "$keychain" 2>/dev/null) || seed=
}

is_seed() { [[ $1 =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }

# sign <seed> <file>: prints the signature of a file, or writes it inside a feed.
sign() {
    printf '%s\n' "$1" | "$work/sparkle/bin/sign_update" --ed-key-file - -p "$2" 2>/dev/null
}

public_key_of() { printf '%s\n' "$1" | "$work/ed25519" public 2>/dev/null; }

# prepare_tools <root of the repository>
prepare_tools() {
    # Without the developer tools, xcrun would open a window to install them.
    xcode-select -p >/dev/null 2>&1 ||
        stop "faltam as ferramentas de desenvolvedor da Apple." "abra o Xcode uma vez, ou rode: xcode-select --install"
    mkdir "$work/sparkle"
    bash "$1/scripts/fetch-sparkle.sh" --with-tools "$work/sparkle" ||
        stop "não consegui baixar e conferir o Sparkle." "confira a internet e rode de novo."
    xcrun swiftc -swift-version 6 -module-cache-path "$work/modules" "$1/scripts/release/ed25519.swift" -o "$work/ed25519" ||
        stop "não consegui preparar o conferidor de assinaturas." "abra o Xcode, aceite a licença se ele pedir, e rode de novo."
}
