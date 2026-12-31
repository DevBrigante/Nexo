# Shared by the scripts of this folder, which source it. It never runs by itself. Works with the bash 3.2 of macOS.
#
# How secrets are kept:
# - They are only in the variables of `secrets`, which are never exported, and go to other programs through pipes made by
#   `printf`, which is part of bash. So they are never arguments (`ps`), environment or files. No here-strings either: bash writes
#   them to a file.
# - `security` takes passwords from arguments only, so its commands go through the standard input of `security -i`.
# - The keychain is open only while something is read from it or signed with it.
# - What the programs say when they fail is not repeated, because it may have the secret in it.
#
# A function called by `if`, `&&` or `||` runs without the protection of `set -e`, so each step in them has its own `|| return`.
set +x +a
set -euo pipefail
export LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
ulimit -c 0

keychain="$HOME/Library/Keychains/nexo-release.keychain-db"
login="$HOME/Library/Keychains/login.keychain-db"
certificate_name="Nexo Self-Signed Release"
seed_service=nexo.eddsa.seed
seed_account=local.nexo.desktop
state="$HOME/Library/Application Support/Nexo Release Setup"
# The search list and the default keychain of macOS belong to the person. What a script is about to change in them is written here
# first: the entry that comes in, the default keychain and the list as they were.
pending="$state/pending"
# The names of the temporary folders of the run that has the lock, written down before anything is put in them.
folder_in_use="$state/folder"
# macOS locks the keychain by itself after so many seconds without use, also when a script was cut by force. Assembling and signing
# the app takes less than half of it, and compiling is done before with the keychain locked.
seconds_open=120
feed_address=https://github.com/DevBrigante/Nexo/releases/latest/download/appcast.xml

# Every variable that ever has a secret, even for a moment or a part of it. One that came exported from the shell of the person
# would stay exported, also when a function makes it local, so all of them are unset before anything else.
secrets=(keychain_phrase backup_phrase typed first signing_pem transport_phrase test_phrase seed payload content line word letter
    quoted command_line restored_seed restored_phrase restored_p12 note)
drop_secrets() { unset "${secrets[@]}"; }
drop_secrets

say() { printf '%s\n' "$@"; }

# Reading or signing with a locked keychain makes macOS open a window that asks for its password, and the program waits for it for
# as long as nobody answers. So none of them waits more than this: perl -e "$within" <seconds> <program> [<argument>...] ends with
# 142 then.
seconds_to_answer=30
within='alarm shift; exec { $ARGV[0] } @ARGV; exit 127'
# Which command it was. Only from when this script has the lock.
no_answer=
# in_time <command, for the message> <program> [<argument>...]
in_time() {
    local command=$1 status=0
    shift
    perl -e "$within" "$seconds_to_answer" "$@" || status=$?
    [ "$status" -ne 142 ] || printf '%s\n' "$command" >"$no_answer"
    return "$status"
}
security() { in_time "$1" security "$@"; }
codesign() { in_time codesign codesign "$@"; }

unanswered() {
    local command
    command=$(cat "$no_answer")
    printf 'macOS não respondeu em %s segundos quando pedi para ' "$seconds_to_answer"
    case "$command" in
        codesign) printf 'assinar ou conferir uma assinatura' ;;
        create-keychain) printf 'criar um chaveiro' ;;
        delete-keychain) printf 'apagar um chaveiro temporário' ;;
        lock-keychain) printf 'trancar um chaveiro' ;;
        unlock-keychain) printf 'abrir um chaveiro' ;;
        import | add-generic-password) printf 'guardar uma chave no chaveiro' ;;
        find-*) printf 'ler o chaveiro' ;;
        list-keychains | default-keychain) printf 'ver ou mudar a lista de chaveiros' ;;
        *) printf 'configurar um chaveiro' ;;
    esac
}

# go_on_unanswered: after a command that the script can do without. It is said now, and is not the reason of a stop that comes later.
go_on_unanswered() {
    [ -e "$no_answer" ] || return 0
    say "ATENÇÃO: o $(unanswered). Continuei mesmo assim."
    rm -f "$no_answer" || true
}

work=
# stop <what happened> <what to do>
has_explained=no
stop() {
    has_explained=yes
    printf '\nPAREI: %s\n' "$1" >&2
    if [ -e "$no_answer" ]; then
        # Whatever was missing is only because of this, so the other advice does not apply.
        printf 'O %s.\n' "$(unanswered)" >&2
        rm -f "$no_answer"
        set -- "" "se apareceu uma janela pedindo uma senha, clique em Cancelar, sem digitar nada. Depois rode de novo. Se repetir, reinicie o Mac, rode mais uma vez e, se ainda parar, avise o líder do Nexo."
    fi
    printf 'O que fazer: %s\n' "$2" >&2
    exit 1
}

# same <text> <text>: equal, and not two failures that gave nothing.
same() { [ -n "$1" ] && [ "$1" = "$2" ]; }

# absolute <path>: the scripts work in a folder of their own.
absolute() { case "$1" in /* | "") printf '%s\n' "$1" ;; *) printf '%s\n' "$PWD/$1" ;; esac; }

exists() { [ -e "$1" ] || [ -L "$1" ]; }

# digest <file> [<algorithm>]: prints its SHA-256, or fails.
digest() {
    local sum
    sum=$(shasum -a "${2:-256}" <"$1" 2>/dev/null) || return 1
    sum=${sum%% *}
    [ "${#sum}" -ge 40 ] || return 1
    printf '%s\n' "$sum"
}

terminal_settings=
temporary=
keychains=
drafts=
temporary_keychains=()
problems=()
# Was this script started by another one of them, that already has the lock?
handed=no

# clean_up_more is what each script has to undo besides this, first of all.
clean_up_more() { :; }
clean_up() {
    local status=$? one is_locked=no
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    drop_secrets
    # A command that macOS did not answer, in a place that has no explanation of its own.
    if [ "$status" -eq 142 ] && [ -e "$no_answer" ]; then
        (stop "um comando do macOS não terminou." "")
        has_explained=yes
        status=1
    fi
    clean_up_more
    if [ -e "$keychain" ]; then
        if lock_keychain "$keychain"; then
            is_locked=yes
        else
            problems+=("o chaveiro do Nexo pode estar ABERTO. Rode: security lock-keychain \"$keychain\"")
        fi
    fi
    give_search_list_back ||
        problems+=("não confirmei que a lista de chaveiros do macOS voltou a ser como era. Guardei a anotação de como ela era. A próxima execução deste script conserta.")
    for one in ${temporary_keychains[@]+"${temporary_keychains[@]}"}; do
        [ ! -e "$one" ] || security delete-keychain "$one" >/dev/null 2>&1
    done
    rm -rf "$work"
    [ -z "$drafts" ] || rm -rf "$drafts"
    if exists "$work" || exists "$drafts"; then
        problems+=("não consegui apagar a pasta temporária $work${drafts:+ ou $drafts}. A próxima execução deste script apaga.")
    else
        rm -f "$folder_in_use"
    fi
    [ ! -e "$no_answer" ] || problems+=("durante a execução ou a limpeza, o $(unanswered).")
    rm -f "$no_answer"
    stty "$terminal_settings" 2>/dev/null
    if [ "$status" -gt 128 ]; then
        printf '\nInterrompido.\n' >&2
    elif [ "$status" -ne 0 ] && [ "$has_explained" = no ]; then
        printf '\nPAREI: um comando do macOS falhou sem explicação.\nO que fazer: rode de novo. Se repetir, avise o líder do Nexo.\n' >&2
    fi
    if [ "$status" -ne 0 ]; then
        printf '\n' >&2
        [ "$is_locked" = no ] || printf 'O chaveiro do Nexo está trancado. ' >&2
        [ "${#problems[@]}" -ne 0 ] || printf 'Os arquivos temporários foram apagados.' >&2
        # Whoever stopped already said what to do, which may be not to run it again.
        [ "${#problems[@]}" -ne 0 ] || [ "$has_explained" = yes ] || printf ' Pode rodar o mesmo comando de novo.' >&2
        printf '\n' >&2
    fi
    for one in ${problems[@]+"${problems[@]}"}; do printf '\nATENÇÃO: %s\n' "$one" >&2; done
    if [ "$status" -gt 128 ] && [ "$has_explained" = no ] && [ "${#problems[@]}" -ne 0 ]; then
        printf '\nDepois de seguir os avisos acima, se houver algo a seguir, pode rodar o mesmo comando de novo.\n' >&2
    fi
    [ "${#problems[@]}" -eq 0 ] || [ "$status" -ne 0 ] || status=1
    exit "$status"
}

# start <name>: checks the terminal, lets only one of these scripts run at a time, repairs what one that was cut by force left, and
# from here on every way out goes through clean_up.
start() {
    [ "$(uname -s)" = Darwin ] || stop "este script só funciona no macOS." "rode no seu Mac."
    [ "$(id -u)" -ne 0 ] || stop "o script está rodando como administrador." "rode sem sudo."
    [ -t 0 ] && [ -t 1 ] || stop "o script precisa de uma janela do Terminal." "rode direto no Terminal, sem redirecionar."
    mkdir -p "$HOME/Library/Keychains" "$state"
    [ -d "$state" ] && [ ! -L "$state" ] && [ -O "$state" ] ||
        stop "$state não é uma pasta comum sua." "avise o líder do Nexo."
    chmod 0700 "$state"
    # macOS itself lets go of this lock when the last process that has it ends, however it ends, so none is ever left behind. The
    # programs started here have it too: after a `kill -9`, it is still taken while one of them runs. The file means nothing.
    # A script started by another one comes with it, and it has to be this very file.
    [ "$handed" = yes ] || exec 9>>"$state/lock"
    perl -e 'use Fcntl ":flock"; open(my $lock, ">>&=", 9) or exit 1; my @mine = stat($lock); my @right = stat($ARGV[0]);
        exit(@mine && @right && "@mine[0, 1]" eq "@right[0, 1]" && flock($lock, LOCK_EX | LOCK_NB) ? 0 : 1)' "$state/lock" ||
        stop "outro script de chaves ou de versão do Nexo ainda está rodando." \
            "termine ou feche a outra janela, espere um minuto e rode de novo. Esta janela não mexeu em nada."
    # Always the folder that macOS gives to each person, and not TMPDIR, so that a name is enough to find it again.
    temporary=$(getconf DARWIN_USER_TEMP_DIR) && temporary=$(cd "$temporary" && pwd -P) && [ -O "$temporary" ] &&
        [ "$(stat -f %Lp "$temporary")" = 700 ] || stop "a pasta temporária do macOS não é só sua." "avise o líder do Nexo."
    keychains=$(cd "${keychain%/*}" && pwd -P)
    no_answer="$state/no-answer"
    rm -f "$no_answer" "$state"/{pending,copy-made,copy-1,copy-2,done,nexo-release-keys.enc}.new
    # A script started by another one works inside the folder of that one, which is in use and goes away with everything in it.
    if [ "$handed" = yes ]; then
        find_left_behind "$(cat "$folder_in_use" 2>/dev/null)" ||
            stop "não achei a pasta temporária do build-release.sh." "rode o build-release.sh de novo."
        temporary=$left
        folder_in_use="$left/folder"
    fi
    for_each_left_behind lock_left_behind
    if [ -f "$pending" ]; then
        security lock-keychain "$keychain" >/dev/null 2>&1 || go_on_unanswered
        give_search_list_back ||
            stop "a última execução foi cortada e não consegui arrumar a lista de chaveiros do macOS." "avise o líder do Nexo."
        say "A última execução foi cortada. Arrumei a lista de chaveiros do macOS."
    fi
    for_each_left_behind erase_left_behind
    rm -f "$folder_in_use"
    terminal_settings=$(stty -g)
    # Its name is written down first, so that a cut between the two leaves nothing that nobody knows about.
    work=$(free_name "nexo-$1" "$temporary") || stop "não consegui escolher o nome da pasta temporária." "rode de novo."
    printf '%s\n' "$work" >"$folder_in_use"
    if ! mkdir -m 700 "$temporary/$work" 2>/dev/null; then
        rm -f "$folder_in_use"
        stop "não consegui criar a pasta temporária em $temporary." "veja se há espaço no disco e rode de novo."
    fi
    work="$temporary/$work"
    trap clean_up EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    # Paused, it would keep secrets in memory for as long as the person forgot it.
    trap '' TSTP
    # Nothing typed shows, not even what is typed too early. `ask` turns it on for answers that are not secret.
    stty -echo
    # sign_update reads the key from a file named "-" when the current folder has one.
    cd "$work"
}

# free_name <beginning> <folder>: a name that nothing has there. The next run erases what is written down, so it is never of another.
free_name() {
    local name
    while name="$1.$(openssl rand -hex 3)" || return 1; do
        exists "$2/$name" || break
    done
    printf '%s\n' "$name"
}

# find_left_behind <name>: the folder that a run cut by force left, in `left`. Only a name that these scripts give, in the only place
# where they make it. The lock is taken, so nothing uses it any more.
find_left_behind() {
    if [[ $1 =~ ^nexo-(release-keys|appcast|build-release)\.[A-Za-z0-9]{6}$ ]]; then
        left="$temporary/$1"
    elif [[ $1 =~ ^nexo-draft\.[A-Za-z0-9]{6}$ ]]; then
        left="$keychains/$1"
    else
        return 1
    fi
    [ -d "$left" ] && [ ! -L "$left" ] && [ -O "$left" ]
}

# for_each_left_behind <function>
for_each_left_behind() {
    local left name names=()
    [ -f "$folder_in_use" ] || return 0
    while IFS= read -r name || [ -n "$name" ]; do names+=("$name"); done <"$folder_in_use"
    for name in ${names[@]+"${names[@]}"}; do
        ! find_left_behind "$name" || "$1"
    done
}

# for_each_keychain_left <command of security>. One that was cut while it was created may not even lock. All of them are erased.
for_each_keychain_left() {
    local one
    for one in "$left"/*.keychain-db; do
        [ ! -f "$one" ] || [ -L "$one" ] || [ ! -O "$one" ] || security "$1" "$one" >/dev/null 2>&1 || go_on_unanswered
    done
}

lock_left_behind() { for_each_keychain_left lock-keychain; }

erase_left_behind() {
    local one is_free=yes
    # Disk images that it had open.
    for one in "$left"/{,nexo-appcast.*/}{image,nexo-dmg-scan-*}; do
        [ -d "$one" ] && [ ! -L "$one" ] && [ "$(stat -f %d "$one")" != "$(stat -f %d "$left")" ] || continue
        hdiutil detach -force "$one" >/dev/null 2>&1 || is_free=no
    done
    if [ "$is_free" = yes ]; then
        for_each_keychain_left delete-keychain
        rm -rf "${left:?}" 2>/dev/null || true
    fi
    ! exists "$left" ||
        stop "a última execução foi cortada e não consegui apagar a pasta temporária dela, $left." "reinicie o Mac e rode de novo. Se repetir, avise o líder do Nexo."
    say "A última execução foi cortada. Apaguei os arquivos temporários dela."
}

# make_draft_folder: a second folder, in `drafts`, in the disk of the keychains. The new keychain is built there because `link`, which
# gives it its name without ever replacing another, does not go from one disk to another.
make_draft_folder() {
    local name
    name=$(free_name nexo-draft "$keychains") && printf '%s\n' "$name" >>"$folder_in_use" || return 1
    if ! mkdir -m 700 "$keychains/$name" 2>/dev/null; then
        printf '%s\n' "${work##*/}" >"$folder_in_use"
        return 1
    fi
    drafts="$keychains/$name"
}

list_entry() { printf '    "%s"' "$1"; }

# set_search_list <list as macOS prints it>, which has at least one.
set_search_list() {
    local entry paths=()
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        entry=${entry#*\"}
        paths+=("${entry%\"*}")
    done < <(printf '%s\n' "$1")
    security list-keychains -d user -s "${paths[@]}" >/dev/null 2>&1
}

# default_keychain: what macOS answers, in one line: the entry, or with 1 the message that there is none, in the language of the
# person. Fails when it does not answer.
default_keychain() {
    local answer status=0
    answer=$(security default-keychain -d user 2>&1) || status=$?
    [ "$status" -le 1 ] || return 1
    printf '%s\n' "${answer%%$'\n'*}"
}

is_entry() { case "$1" in '    "'*'"') ;; *) return 1 ;; esac; }

# What is in $state always gets there whole: written beside its place, and then renamed, which is only at once in the same disk.
#
# note_change <keychain>: before any command that may put it in the search list or make it the default one, as creating it does.
note_change() {
    local list default
    give_search_list_back && list=$(security list-keychains -d user 2>/dev/null) && default=$(default_keychain) || return 1
    printf '%s\n' "$(list_entry "$1")" "$default" "$list" >"$pending.new" && mv -f "$pending.new" "$pending"
}

# Takes out only what note_change wrote down. What the person or another app changed meanwhile stays as it is. The note only goes
# away when macOS confirmed all of it; until then, the next run tries again.
#
# macOS has no way to change one entry: the whole list is read and written. It is read right before, but another app that changes it
# in the milliseconds between the two would lose its change. This is known and accepted.
#
# There is no command to have no default keychain either. If there was none and ours took the place, it goes to the login one, which is
# what macOS itself answers when nobody chose. The same when the default one was ours and is already erased, and for a list that would
# be empty without ours.
give_search_list_back() {
    local ours default now entry kept=
    [ -f "$pending" ] || return 0
    { IFS= read -r ours && IFS= read -r default; } <"$pending" || return 1
    now=$(default_keychain) || return 1
    if [ "$now" = "$ours" ] || { [ "$now" != "$default" ] && ! is_entry "$now"; }; then
        is_entry "$default" || default=$(list_entry "$login")
        default=${default#*\"}
        security default-keychain -d user -s "${default%\"*}" >/dev/null 2>&1 && now=$(default_keychain) &&
            is_entry "$now" && [ "$now" != "$ours" ] || return 1
    fi
    now=$(security list-keychains -d user 2>/dev/null) || return 1
    while IFS= read -r entry; do
        [ "$entry" = "$ours" ] || kept="$kept${kept:+$'\n'}$entry"
    done < <(printf '%s\n' "$now")
    if [ "$kept" != "$now" ]; then
        [ -n "$kept" ] || kept=$(list_entry "$login")
        set_search_list "$kept" || return 1
        now=$(security list-keychains -d user 2>/dev/null) && [ "$now" = "$kept" ] || return 1
    fi
    rm -f "$pending"
}

# codesign only finds a certificate whose keychain is in the search list. borrow_search_list <keychain> puts it there until
# give_search_list_back, which every way out calls.
borrow_search_list() {
    local entry now
    entry=$(list_entry "$1")
    now=$(security list-keychains -d user 2>/dev/null) || return 1
    case "$now" in *"$entry"*) return 0 ;; esac
    # Read again, because writing it down takes a moment.
    note_change "$1" && now=$(security list-keychains -d user 2>/dev/null) && set_search_list "$entry"$'\n'"$now" || return 1
    case "$(security list-keychains -d user 2>/dev/null)" in *"$entry"*) ;; *) return 1 ;; esac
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
    printf '%s\n' "$command_line" | in_time "$1" security -i >/dev/null 2>&1
}

# open_keychain <path> <phrase>. An open keychain accepts any phrase, so it is locked first.
wrong_phrase=51
open_keychain() {
    security lock-keychain "$1" >/dev/null 2>&1 || return 1
    security_command unlock-keychain -p "$2" "$1" || return $?
    is_open "$1"
}

# is_open <path>: is it open right now? Never asks for anything. Comes before whatever needs the keychain open.
is_open() {
    local status=0
    "$work/helper" is-locked "$1" 2>/dev/null || status=$?
    [ "$status" -eq 1 ]
}

# lock_keychain <path>: locks it and looks at it again. No keychain is opened before there is a helper to look with.
lock_keychain() {
    security lock-keychain "$1" >/dev/null 2>&1 || return 1
    [ ! -x "$work/helper" ] || "$work/helper" is-locked "$1" 2>/dev/null
}

# scan-dmg.py opens the disk image in a temporary folder, which is inside ours when TMPDIR is. Cut in the middle, it stays open.
close_scanned_images() {
    local one
    for one in "$work"/nexo-dmg-scan-*; do
        [ ! -d "$one" ] || hdiutil detach -force "$one" >/dev/null 2>&1
    done
}

close_keychain() {
    lock_keychain "$1" || stop "não consegui trancar o chaveiro." "rode: security lock-keychain \"$1\" e avise o líder do Nexo."
}

# Asks for the phrase of the dedicated keychain until it opens, and leaves it in `keychain_phrase`, with the keychain open.
unlock_release_keychain() {
    local attempt status
    for attempt in 1 2 3; do
        ask_secret "Senha do chaveiro do Nexo"
        status=0
        open_keychain "$keychain" "$typed" || status=$?
        if [ "$status" -eq 0 ]; then
            keychain_phrase=$typed
            typed=
            return 0
        fi
        [ "$status" -eq "$wrong_phrase" ] ||
            stop "o macOS não conseguiu abrir o chaveiro do Nexo (código $status). Não é a senha." "o arquivo $keychain pode estar estragado. Não apague nada e avise o líder do Nexo."
        say "Senha errada: ela não abre o chaveiro."
    done
    stop "a senha do chaveiro estava errada 3 vezes." "confira no papel a senha do chaveiro do Nexo e rode de novo."
}

# identity_in <keychain>: the SHA-1 of the certificate, or nothing unless there is exactly one with its private key.
identity_in() {
    security find-identity -p codesigning "$1" 2>/dev/null |
        awk -v name="\"$certificate_name\"" 'index($0, name) && length($2) == 40 && !seen[$2]++ { found = $2; count++ }
            END { if (count == 1) print found }'
}

# Puts the private seed of the dedicated keychain, which has to be open, in `seed`. Empty when there is none.
read_seed() {
    is_open "$keychain" || stop "o chaveiro do Nexo trancou antes de eu ler as chaves. Elas continuam nele." "rode de novo."
    seed=$(security find-generic-password -a "$seed_account" -s "$seed_service" -w "$keychain" 2>/dev/null) || seed=
}

# Both halves of the key of the updates have 32 bytes.
is_key() { [[ $1 =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }

public_key_of() { printf '%s\n' "$1" | "$work/helper" public 2>/dev/null; }

# Are $public_key and $certificate the ones that setup-keys.sh wrote down when a copy was restored?
are_approved() {
    [ -n "$public_key" ] && [ -n "$certificate" ] || return 1
    same "$(cat "$state/done" 2>/dev/null)" "$public_key $certificate"
}

# sign <seed> <file>: prints the signature of a file, or writes it inside a feed.
sign() {
    printf '%s\n' "$1" | "$work/sparkle/bin/sign_update" --ed-key-file - -p "$2" 2>/dev/null
}

# signer_of <app or program>: the SHA-1 of the certificate that signed it. Fails when it is ad hoc.
signer_of() {
    local sum
    rm -f "$work"/signer[0-9]*
    codesign -d --extract-certificates="$work/signer" "$1" >/dev/null 2>&1 || return 1
    [ -f "${work}/signer0" ] || return 1
    sum=$(digest "${work}/signer0" 1) || return 1
    printf '%s\n' "$sum" | tr '[:lower:]' '[:upper:]'
}

# prepare_tools <root of the repository>
prepare_tools() {
    local said
    # Without the developer tools, xcrun would open a window to install them.
    xcode-select -p >/dev/null 2>&1 ||
        stop "faltam as ferramentas de desenvolvedor da Apple." "abra o Xcode uma vez, ou rode: xcode-select --install"
    mkdir "$work/sparkle"
    said=$(bash "$1/scripts/fetch-sparkle.sh" --with-tools "$work/sparkle" 2>&1) || case "$said" in
        *"failed to download"*) stop "não consegui baixar o Sparkle." "confira a internet e rode de novo. Se repetir, avise o líder do Nexo." ;;
        *mismatch*) stop "o Sparkle que chegou não é o arquivo esperado. Não usei." "não rode de novo. Avise o líder do Nexo: alguém pode ter trocado o arquivo, ou a sua rede responde no lugar do GitHub." ;;
        *) stop "não consegui preparar o Sparkle: $said" "avise o líder do Nexo." ;;
    esac
    xcrun swiftc -swift-version 6 -suppress-warnings -module-cache-path "$work/modules" "$1/scripts/release/helper.swift" \
        -o "$work/helper" ||
        stop "não consegui preparar o conferidor de assinaturas." "abra o Xcode, aceite a licença se ele pedir, e rode de novo."
}
