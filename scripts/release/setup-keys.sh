#!/bin/bash
# Creates the keys that sign the releases of Nexo, and proves that two encrypted copies of them can be restored. Only the owner
# of the project runs it, on their own Mac, as many times as needed: it continues from where it stopped.
#
# usage: bash scripts/release/setup-keys.sh
#        bash scripts/release/setup-keys.sh --restore <copy>     makes the keychain again from one of the copies
#        bash scripts/release/setup-keys.sh --restore            the same, from the text of a note, which has to be in the clipboard
#
# The keys are a self-signed certificate, for codesign, and an Ed25519 key, for the updates. They live in a keychain of their own,
# always locked, and nothing here ever puts a second pair in the place of an existing one:
# - The keychain is built in a temporary folder and only gets its name when complete, after its encrypted copy was read back from
#   the disk and restored.
# - The public key only shows at the end, when both copies were restored. A key without copies is never in use.
# - It erases only what it made, and never writes over anything.
#
# What is where, besides the keychain, in $state:
#   unfinished.enc            the encrypted copy while the keychain does not have its name yet
#   nexo-release-keys.enc     the encrypted copy, until both places have one that was restored
#   copy-made, copy-1, copy-2 how far it got, each with the SHA-256 of the copy, the public key and the SHA-1 of the certificate, so
#                             that it is worth nothing for another copy or other keys. The last two also have the letter of the
#                             place and "sent" or "tested"
#   done                      the public key and the SHA-1 of the certificate, once everything is ready
#   pending                   see common.sh
#
# To restore a copy, use --restore. For whoever does not have this script any more: a copy is a text encrypted by
# `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256`, and the text of a note is that file in base64. After the line
# "nexo-release-keys 2" it has name=value lines: public_key, certificate_sha1, ed25519_seed (what sign_update reads), p12_phrase and
# p12_base64 (the certificate and its private key). The last one, sha256, is of all the lines before it. Do not write any of it to
# a file.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
. "$here/common.sh"

root=$(cd "$here/../.." && pwd -P)
copy_name=nexo-release-keys.enc
copy="$state/$copy_name"
unfinished="$state/unfinished.enc"
marks=(copy-made copy-1 copy-2)
public_key=
certificate=
copy_digest=
volume=
device=
used_clipboard=no
# What this run made outside its own folder, and has to take away if it does not get to the end.
part=
outgoing=
is_creating=no

step() { printf '\n== Passo %s de 5: %s\n' "$1" "$2"; }

put_in_state() {
    printf '%s\n' "$2" >"$work/mark"
    mv -f "$work/mark" "$state/$1"
}

# mark <name> [<words>], and marked <name>, which prints the words: for this copy of these keys, and no other.
mark() { put_in_state "$1" "$copy_digest $public_key $certificate${2:+ $2}"; }
marked() {
    local found
    [ -n "$copy_digest" ] && [ -n "$public_key" ] && [ -n "$certificate" ] || return 1
    found=$(cat "$state/$1" 2>/dev/null) || return 1
    case "$found " in "$copy_digest $public_key $certificate "*) ;; *) return 1 ;; esac
    printf '%s\n' "${found#"$copy_digest $public_key $certificate"}"
}
unmark() { rm -f "${state:?}/${1:?}"; }

read_copy_digest() {
    copy_digest=$(digest "$copy") || stop "não consegui ler a cópia cifrada $copy." "avise o líder do Nexo e não apague nada."
}

# Only for keys that were never shown nor used. The person decides, and nothing is erased.
stop_to_start_over() {
    local now
    now=$(date +%Y%m%d%H%M%S)
    stop "$1" "não criei outra chave no lugar.
  Se as chaves já foram usadas, ou se você não tem certeza, não mexa em nada e avise o líder do Nexo.
  Se o script nunca chegou a dizer PRONTO, elas nunca foram usadas e dá para recomeçar. Guarde as antigas com outro nome:
    mv \"$keychain\" \"${keychain%.keychain-db}-antigo-$now.keychain-db\"
    mv \"$state\" \"$state antigo $now\"
  Se um desses comandos disser que o arquivo não existe, tudo bem. Depois rode o script de novo."
}

# decrypt <file> <phrase>: checks what is in the copy and puts it in the restored_* variables. Fails with 1 when it does not open,
# 2 when what is inside is not whole, 3 when the file cannot be read and 4 when it is something else.
decrypt() {
    local line content sum
    drop_restored
    content=$(head -c 8 "$1" 2>/dev/null) || return 3
    [ "$content" = Salted__ ] || return 4
    # The wrong phrase may give bytes that bash complains about.
    { payload=$(openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -in "$1" -pass fd:3 3< <(printf '%s\n' "$2")); } \
        2>/dev/null || return 1
    case "$payload" in "nexo-release-keys 2"$'\n'*) ;; *) return 1 ;; esac
    content=${payload%$'\n'sha256=*}
    [ "$content" != "$payload" ] || return 2
    sum=$(printf '%s\n' "$content" | digest /dev/stdin) || return 2
    same "${payload##*$'\n'}" "sha256=$sum" || return 2
    payload=
    while IFS= read -r line; do
        case "$line" in
            public_key=*) restored_public_key=${line#*=} ;;
            certificate_sha1=*) restored_certificate=${line#*=} ;;
            ed25519_seed=*) restored_seed=${line#*=} ;;
            p12_phrase=*) restored_phrase=${line#*=} ;;
            p12_base64=*) restored_p12=${line#*=} ;;
        esac
    done < <(printf '%s\n' "$content")
    content=
    is_key "$restored_public_key" && is_key "$restored_seed" && [ "${#restored_certificate}" -eq 40 ] &&
        [ -n "$restored_phrase" ] && [ -n "$restored_p12" ] || return 2
}

drop_restored() { restored_public_key= restored_certificate= restored_seed= restored_phrase= restored_p12=; }

ask_new_phrase() {
    local attempt first
    for attempt in 1 2 3; do
        ask_secret "$1"
        first=$typed
        if [ "${#first}" -lt 12 ]; then
            say "Muito curta: use pelo menos 12 caracteres."
            continue
        fi
        case "$first" in *[!\ -~]*)
            say "Use só letras sem acento, números, espaços e sinais comuns do teclado."
            continue
            ;;
        esac
        if [ "$first" = "$2" ]; then
            say "Esta senha precisa ser diferente da senha do chaveiro."
            continue
        fi
        ask_secret "Digite de novo, lendo do papel"
        if [ "$typed" = "$first" ]; then return 0; fi
        say "As duas não são iguais. Confira o que está no papel. Vamos de novo."
    done
    stop "não consegui uma senha nova em 3 tentativas." "rode de novo com calma. Nenhuma chave foi criada."
}

create_keys() {
    local draft="$work/new.keychain-db" content sum again="avise o líder do Nexo. Nenhuma chave foi guardada."
    printf '%s\n' '[req]' 'distinguished_name = dn' 'prompt = no' 'x509_extensions = ext' '[dn]' "CN = $certificate_name" \
        '[ext]' 'basicConstraints = critical,CA:FALSE' 'keyUsage = critical,digitalSignature' \
        'extendedKeyUsage = critical,codeSigning' >"$work/certificate.cnf"
    # As long as the ones of Apple for developers: the text of the note has to be short.
    signing_pem=$(openssl req -newkey rsa:2048 -nodes -x509 -sha256 -days 3650 -config "$work/certificate.cnf" \
        -keyout /dev/stdout -out "$work/certificate" 2>/dev/null) || stop "não consegui criar o certificado." "$again"
    # The phrase of this file goes with it, inside the encrypted copy: `security` does not import one without a phrase.
    transport_phrase=$(openssl rand -hex 24) && [ "${#transport_phrase}" -eq 48 ] || stop "o openssl não funcionou." "$again"
    printf '%s\n' "$signing_pem" | openssl pkcs12 -export -name "$certificate_name" -inkey /dev/stdin -in "$work/certificate" \
        -passout fd:3 -out "$work/identity" 3< <(printf '%s\n' "$transport_phrase") 2>/dev/null ||
        stop "não consegui preparar o certificado." "$again"
    signing_pem=
    seed=$("$work/helper" generate) && is_key "$seed" || stop "a chave de atualização saiu num formato inesperado." "$again"

    make_keychain "$draft" "$keychain_phrase" "$work/identity" "$transport_phrase" "$seed" || stop "$problem." "$again"
    certificate=$(identity_in "$draft")
    public_key=$(public_key_of "$seed") || public_key=
    [ -n "$certificate" ] && is_key "$public_key" || stop "o chaveiro novo não ficou completo." "$again"

    content=$(openssl base64 -A -in "$work/identity") && [ -n "$content" ] || stop "não consegui ler o certificado novo." "$again"
    content=$(printf '%s\n' "nexo-release-keys 2" "public_key=$public_key" "certificate_sha1=$certificate" "ed25519_seed=$seed" \
        "p12_phrase=$transport_phrase" "p12_base64=$content")
    transport_phrase= seed=
    sum=$(printf '%s\n' "$content" | digest /dev/stdin) || stop "não consegui conferir a cópia das chaves." "$again"
    printf '%s\nsha256=%s\n' "$content" "$sum" |
        openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -salt -out "$unfinished" -pass fd:3 \
            3< <(printf '%s\n' "$backup_phrase") 2>/dev/null ||
        stop "não consegui cifrar a cópia das chaves." "veja se há espaço no disco e rode de novo. Nenhuma chave foi guardada."
    content=
    sync
    copy_digest=$(digest "$unfinished") && test_copy "$unfinished" || stop "a cópia cifrada não voltou inteira: $problem." "$again"
    mark copy-made
    close_keychain "$draft"
    sync

    # From here on the keys exist. `link` never replaces anything, and the next run finishes what stops between these lines.
    link "$draft" "$keychain" 2>/dev/null || stop "não consegui guardar o chaveiro em $keychain." "se já existe alguma coisa aí, não apague e avise o líder do Nexo."
    sync
    mv "$unfinished" "$copy"
    rm -f "$draft"
    sync
}

# make_keychain <new path> <its phrase> <certificate file> <phrase of the file> <seed>: leaves it open. When it fails, the reason
# goes to `problem`. Without the partition list, macOS would open a window at every signature.
make_keychain() {
    temporary_keychains+=("$1")
    problem="o macOS não criou o chaveiro"
    note_change "$1" || return 1
    security_command create-keychain -p "$2" "$1" && [ -f "$1" ] || return 1
    problem="a lista de chaveiros do macOS mudou e não voltou"
    give_search_list_back || return 1
    problem="o macOS não configurou o chaveiro"
    # It also locks when the Mac sleeps.
    security set-keychain-settings -l -u -t "$seconds_open" "$1" && open_keychain "$1" "$2" || return 1
    problem="o macOS não aceitou o certificado no chaveiro"
    security_command import "$3" -f pkcs12 -k "$1" -P "$4" -T /usr/bin/codesign &&
        security_command set-key-partition-list -S apple-tool:,apple: -s -k "$2" "$1" || return 1
    problem="o macOS não guardou a chave de atualização"
    security_command add-generic-password -a "$seed_account" -s "$seed_service" -w "$5" -T /usr/bin/security "$1" || return 1
}

# Reads from the dedicated keychain, which has to be open, what every copy has to match, and locks it.
read_official_keys() {
    local missing
    certificate=$(identity_in "$keychain")
    read_seed
    close_keychain "$keychain"
    if [ -z "$certificate" ] || ! is_key "$seed"; then
        missing="a chave de atualização"
        [ -n "$certificate" ] || missing="o certificado"
        [ -n "$certificate" ] || is_key "$seed" || missing="o certificado e a chave de atualização"
        stop_to_start_over "o chaveiro do Nexo existe, mas está incompleto: falta $missing."
    fi
    public_key=$(public_key_of "$seed") && is_key "$public_key" || stop "não consegui ler a chave pública." "avise o líder do Nexo."
    # The key has to work with the tool that signs the updates, and not only here.
    signs_as_official "$seed" || stop "a chave de atualização não assinou como deveria." "avise o líder do Nexo."
    seed=
}

# signs_as_official <seed>: does it sign for the official public key?
signs_as_official() {
    local signature
    printf 'nexo\n' >"$work/sample" || return 1
    signature=$(sign "$1" "$work/sample") && [ -n "$signature" ] || return 1
    "$work/helper" verify "$public_key" "$signature" "$work/sample" 2>/dev/null
}

# test_copy <file>: is it the copy that was made, and do the keys inside it work? The phrase is in `backup_phrase`. When not, the
# reason goes to `problem`.
test_copy() {
    local again="$work/restored.keychain-db" found
    problem="não consegui ler o arquivo"
    found=$(digest "$1") || return 1
    problem="ele é diferente da cópia que eu criei, porque estragou ou porque é de outras chaves"
    same "$found" "$copy_digest" || return 1
    problem="ele não abre com a senha das cópias, ou o conteúdo está incompleto"
    decrypt "$1" "$backup_phrase" || return 1
    problem="as chaves dentro dele não são as do chaveiro do Nexo"
    same "$restored_public_key" "$public_key" && same "$restored_certificate" "$certificate" || return 1
    test_phrase=$(openssl rand -hex 24) && [ "${#test_phrase}" -eq 48 ] || return 1
    restore_to "$again" "$test_phrase" || return 1
    problem="não consegui apagar o chaveiro de teste"
    security delete-keychain "$again" >/dev/null 2>&1 || return 1
    problem=
}

# restore_to <new keychain> <its phrase>: puts there what `decrypt` read, and proves that both keys sign.
restore_to() {
    local found
    problem="a chave de atualização dentro dele não assina como a oficial"
    signs_as_official "$restored_seed" || return 1
    problem="o certificado dentro dele está estragado"
    # Encrypted, with a phrase that is never written.
    printf '%s' "$restored_p12" | openssl base64 -A -d >"$work/restored-identity" 2>/dev/null || return 1
    make_keychain "$1" "$2" "$work/restored-identity" "$restored_phrase" "$restored_seed" || return 1
    drop_restored
    rm -f "${work:?}/restored-identity"
    problem="o certificado restaurado não assinou uma amostra"
    found=$(identity_in "$1")
    same "$found" "$certificate" || return 1
    cp "$work/helper" "$work/signed" || return 1
    borrow_search_list "$1" || return 1
    codesign -f -s "$certificate" --keychain "$1" --timestamp=none "$work/signed" >/dev/null 2>&1 || return 1
    give_search_list_back || return 1
    codesign --verify --strict "$work/signed" >/dev/null 2>&1 || return 1
    found=$(signer_of "$work/signed") || return 1
    same "$found" "$certificate"
}

# need_backup_phrase <question> [<file>]: asks until it opens the encrypted copy, and leaves it in `backup_phrase`.
need_backup_phrase() {
    local attempt status reason file=${2:-$copy}
    for attempt in 1 2 3; do
        ask_secret "$1"
        status=0
        decrypt "$file" "$typed" || status=$?
        drop_restored
        reason="a cópia não abriu em 3 tentativas: ou a senha está errada, ou o arquivo está estragado"
        case "$status" in
            0)
                backup_phrase=$typed
                typed=
                return 0
                ;;
            1) say "Não abriu: ou a senha está errada, ou o arquivo está estragado." ;;
            2) reason="a senha está certa, mas o conteúdo da cópia está estragado" && break ;;
            3) stop "não consegui ler o arquivo da cópia." "rode de novo. Se repetir, avise o líder do Nexo. Não é a senha." ;;
            *) reason="o arquivo não é uma cópia das chaves do Nexo, ou está estragado. Não é a senha" && break ;;
        esac
    done
    [ "$file" != "$copy" ] || stop_to_start_over "$reason. Confira a senha das cópias no papel e rode de novo."
    stop "$reason." "confira a senha das cópias no papel, ou use a outra cópia. Não apague nada."
}

disk_value() { plutil -extract "$1" raw -o - "$work/disk" 2>/dev/null || true; }

# is_drive <folder in /Volumes>: something that can be taken away and written to, and never the disk of the system, the network,
# a synchronized folder, which have no device of their own, or a disk image, which is a file of this Mac. Leaves its device in
# `device`.
is_drive() {
    [ -d "$1" ] && [ ! -L "$1" ] && diskutil info -plist "$1" >"$work/disk" 2>/dev/null || return 1
    [ "$(disk_value MountPoint)" = "$1" ] && [ "$(disk_value WritableVolume)" = true ] || return 1
    [ "$(disk_value Internal)" = false ] || [ "$(disk_value RemovableMedia)" = true ] || return 1
    [ "$(disk_value BusProtocol)" != "Disk Image" ] || return 1
    device=$(disk_value DeviceIdentifier)
    case "$device" in disk[0-9]*) ;; *) return 1 ;; esac
    [ "$(stat -f %d "$1")" != "$(stat -f %d /)" ] && [ "$(stat -f %d "$1")" != "$(stat -f %d "$HOME")" ]
}

# Leaves the chosen one in `volume` and `device`. Fails when the person wants another place.
choose_drive() {
    local one drives
    while :; do
        drives=()
        for one in /Volumes/*; do
            if is_drive "$one"; then drives+=("$one"); fi
        done
        if [ "${#drives[@]}" -eq 0 ]; then
            ask "Não encontrei nenhum pendrive em que eu possa gravar. Conecte um e tecle Enter. Para escolher outro lugar, digite: trocar"
            [ "$answer" != trocar ] || return 1
            continue
        fi
        say "" "Discos externos conectados:"
        for ((one = 0; one < ${#drives[@]}; one++)); do
            is_drive "${drives[one]}" || true
            printf '  %s. %s, %s\n' "$((one + 1))" "$(printf '%s' "${drives[one]#/Volumes/}" | tr -d '[:cntrl:]')" \
                "$(disk_value TotalSize | awk '{ printf "%.1f GB", $1 / 1000000000 }')"
        done
        ask "Digite o número do seu disco e tecle Enter. Para procurar de novo, só Enter. Para escolher outro lugar, digite: trocar"
        [ "$answer" != trocar ] || return 1
        [[ $answer =~ ^[1-9][0-9]?$ ]] && [ "$answer" -le "${#drives[@]}" ] || continue
        volume=${drives[answer - 1]}
        if is_drive "$volume"; then return 0; fi
    done
}

# is_copy <file>: a common file, equal to the encrypted copy.
is_copy() { [ -f "$1" ] && [ ! -L "$1" ] && cmp -s "$copy" "$1"; }

# place_copy <folder>: puts the copy there with its name, through a file with a random one. Never touches what is there.
place_copy() {
    part=$(mktemp "$1/.$copy_name.XXXXXX" 2>/dev/null) || { part=; return 1; }
    if cat "$copy" 2>/dev/null >"$part" && cmp -s "$copy" "$part" && ! exists "$1/$copy_name" &&
        mv -n "$part" "$1/$copy_name" 2>/dev/null && ! exists "$part" && is_copy "$1/$copy_name"; then
        part=
        return 0
    fi
    rm -f "${part:?}" 2>/dev/null
    part=
    return 1
}

# send_to_drive and bring_from_drive: like send_out and bring_back, for a drive.
send_to_drive() {
    say "Vou copiar o arquivo cifrado para o disco. Não apago nem troco nada do que já está nele." \
        "Se o macOS perguntar se o Terminal pode usar o disco removível, clique em Permitir."
    choose_drive || return 1
    while exists "$volume/$copy_name" && ! is_copy "$volume/$copy_name"; do
        say "" "Este disco já tem outra coisa com o nome que eu uso, e não mexi nela:" "  $volume/$copy_name" \
            "Não apague: pode ser a cópia boa de outras chaves. Guarde este disco e conecte outro."
        ask "Quando o outro estiver conectado, tecle Enter (ou digite sair)."
        choose_drive || return 1
    done
    is_copy "$volume/$copy_name" || place_copy "$volume" ||
        stop "não consegui gravar no disco." "veja se ele está cheio, protegido contra gravação ou sem permissão para o Terminal (Ajustes > Privacidade e Segurança > Arquivos e Pastas) e rode de novo."
    sync
    say "Copiado."
}

bring_from_drive() {
    say "Vou desconectar e reconectar o disco sozinho e ler a cópia de volta."
    [ -n "$volume" ] || choose_drive || return 1
    # What was just written could come from the memory of the Mac, and not from the drive.
    if ! { diskutil unmount "$device" && diskutil mount "$device"; } >/dev/null 2>&1; then
        diskutil mount "$device" >/dev/null 2>&1 || true
        stop "não consegui desconectar e reconectar o disco." "feche o que estiver usando o disco, conecte de novo e rode de novo."
    fi
    diskutil info -plist "$device" >"$work/disk" 2>/dev/null || true
    volume=$(disk_value MountPoint)
    came_from="$volume/$copy_name"
    if [ -z "$volume" ] || [ ! -f "$came_from" ] || [ -L "$came_from" ] || ! cat "$came_from" 2>/dev/null >"$work/came-back"; then
        unmark "copy-$number"
        stop "não consegui ler a cópia neste disco." "rode de novo e escolha o disco certo. Se for ele, eu copio outra vez; se repetir, use outro lugar."
    fi
}

is_synced() {
    case "$1/" in
        */Library/Mobile\ Documents/* | */Library/CloudStorage/* | */Dropbox*/* | */OneDrive*/* | */Google\ Drive*/*) return 0 ;;
        *) return 1 ;;
    esac
}

# Where the person takes the copy from and brings it back to: Downloads, unless it is a synchronized folder.
find_downloads() {
    downloads=$(cd "$HOME/Downloads" 2>/dev/null && pwd -P) || downloads=$HOME
    if is_synced "$downloads"; then downloads=$HOME; fi
}

# The copy to send goes in a new folder with a random name, so it never meets anything that was there. The person had this folder
# open meanwhile: only the very same copy is erased, and nothing else that is there.
take_outgoing_back() {
    [ -n "$outgoing" ] || return 0
    ! is_copy "$outgoing/$copy_name" || rm -f "${outgoing:?}/${copy_name:?}" 2>/dev/null
    rmdir "$outgoing" 2>/dev/null
    ! exists "$outgoing" || return 1
    outgoing=
}

# read_note <file>: puts there the copy whose text is in the clipboard, and its length in `length`. An application may break the
# lines or add spaces. Fails when the clipboard has something else.
read_note() {
    pbpaste 2>/dev/null | tr -cd 'A-Za-z0-9+/=' >"$work/note" || true
    length=$(wc -c <"$work/note" | tr -d ' ')
    openssl base64 -A -d -in "$work/note" -out "$1" 2>/dev/null || true
    # "Salted__", as every copy begins.
    [ "$(head -c 10 "$work/note")" = U2FsdGVkX1 ]
}

# Only while the clipboard still has the copy: the person may have copied something else.
clear_clipboard() {
    read_note "$work/clipboard" || true
    ! same "$(digest "$work/clipboard")" "$copy_digest" || pbcopy </dev/null
    used_clipboard=no
}

# send_out: takes the copy out of this Mac, to the place whose letter is in `place`. What was used for that goes away before the
# test, so that only what comes back is tested.
send_out() {
    if [ "$place" = b ]; then
        ask "Vou pôr o texto da cópia cifrada na área de transferência, no lugar do que estiver copiado agora. Tecle Enter."
        used_clipboard=yes
        openssl base64 -A -in "$copy" | pbcopy || stop "não consegui usar a área de transferência." "rode de novo e escolha outro lugar."
        ask "Pronto. O texto tem $(openssl base64 -A -in "$copy" | wc -c | tr -d ' ') letras e números sem sentido. Guarde numa nota do gerenciador.
No app Senhas, da Apple, por exemplo:
  1. Abra o app Senhas e clique em + para criar uma senha nova.
  2. No nome, escreva: cópia das chaves do Nexo. Se ele pedir uma senha, deixe a que ele sugerir: ela não é usada.
  3. Clique em Notas, cole com Command+V e salve.
Quando estiver salvo, tecle Enter. Eu limpo a área de transferência."
        clear_clipboard
        return 0
    fi
    find_downloads
    say "Se o macOS perguntar se o Terminal pode usar a pasta Downloads, clique em Permitir."
    outgoing=$(mktemp -d "$downloads/nexo-para-enviar.XXXXXX" 2>/dev/null) || outgoing=
    [ -n "$outgoing" ] && place_copy "$outgoing" ||
        stop "não consegui gravar em $downloads." "libere a pasta para o Terminal em Ajustes > Privacidade e Segurança > Arquivos e Pastas e rode de novo."
    if [ "$place" = a ]; then
        ask "Criei uma pasta com o arquivo $copy_name dentro:
  $outgoing
No Finder, clique nele com o botão direito, escolha Compartilhar > AirDrop e mande para o outro Mac.
No outro Mac, guarde o arquivo num lugar de onde você não vá apagar. Quando estiver lá, tecle Enter. Eu apago a pasta daqui."
    else
        ask "Criei uma pasta com o arquivo $copy_name dentro:
  $outgoing
Anexe esse arquivo a um item novo no gerenciador de senhas e salve.
Quando estiver salvo, tecle Enter. Eu apago essa pasta, para o teste usar só o que voltar do gerenciador."
    fi
    if ! take_outgoing_back; then
        say "" "ATENÇÃO: deixei a pasta $outgoing, porque ela tem alguma coisa que não é o arquivo que eu criei." \
            "Veja o que é antes de apagar."
        outgoing=
    fi
}

# Turns what Terminal writes when a file is dropped on it into a path: \ before some letters, or quotes, and a space at the end.
dropped_path() {
    local text=$1 result= character at
    while [ "${text% }" != "$text" ]; do text=${text% }; done
    case "$text" in
        \'*\') result=${text:1:${#text}-2} ;;
        *)
            for ((at = 0; at < ${#text}; at++)); do
                character=${text:at:1}
                if [ "$character" = '\' ]; then
                    at=$((at + 1))
                    character=${text:at:1}
                fi
                result="$result$character"
            done
            ;;
    esac
    case "$result" in '~/'*) result="$HOME/${result#??}" ;; esac
    path=$result
}

# bring_back: puts in $work/came-back what the person brings from the place in `place`, and says in `came_from` where it was. Fails
# when the person wants another place.
bring_back() {
    local how length whole again="Eu não tenho como saber de onde ele veio: use mesmo o que está guardado lá, e não outra cópia.
Para eu mandar a cópia outra vez, digite: copiar. Para escolher outro lugar, digite: trocar"
    came_from="o texto da nota"
    find_downloads
    case "$place" in
        a) how="No outro Mac, mande o arquivo $copy_name de volta para este por AirDrop, sem apagar o de lá.
Quando ele chegar na pasta $downloads, tecle Enter." ;;
        c) how="Baixe o arquivo $copy_name do gerenciador de senhas para a pasta $downloads e tecle Enter." ;;
        b) how="Abra a nota no gerenciador de senhas, copie o texto inteiro com Command+C e tecle Enter aqui. Não cole nesta janela." ;;
    esac
    [ "$place" = b ] || how="$how
Se ele ficou em outro lugar ou com outro nome, arraste o arquivo para esta janela e tecle Enter."
    while :; do
        ask "$how
$again"
        case "$answer" in
            trocar) return 1 ;;
            copiar) send_out && continue ;;
        esac
        if [ "$place" = b ]; then
            if ! read_note "$work/came-back"; then
                say "A área de transferência não tem o texto da cópia, que começa com U2FsdGVkX1."
                continue
            fi
            whole=$(openssl base64 -A -in "$copy" | wc -c | tr -d ' ')
            if [ "$length" -lt "$whole" ]; then
                say "" "A NOTA CORTOU O TEXTO: voltaram $length de $whole letras. Se você copiou a nota inteira, ela não serve para esta cópia." \
                    "Digite trocar para escolher outro lugar."
                continue
            fi
            clear_clipboard
            return 0
        fi
        path="$downloads/$copy_name"
        [ -z "$answer" ] || dropped_path "$answer"
        if [ ! -f "$path" ] || [ -L "$path" ]; then
            say "Não achei esse arquivo: $path"
            continue
        fi
        came_from=$(cd "$(dirname "$path")" && pwd -P) || continue
        came_from="$came_from/$(basename "$path")"
        case "$came_from" in
            /Volumes/*) say "Esse arquivo está num disco externo. Preciso do que voltou do lugar que você escolheu." ;;
            "$downloads"/nexo-para-enviar.*) say "Essa é uma pasta que eu criei para enviar o arquivo. Preciso do que voltou." ;;
            *)
                if [ "$came_from" -ef "$copy" ]; then
                    say "Esse é o meu arquivo de trabalho. Preciso do que voltou do lugar que você escolheu."
                elif cat "$came_from" 2>/dev/null >"$work/came-back"; then
                    return 0
                else
                    stop "não consegui ler $came_from." "confira se o Terminal pode abrir essa pasta e rode de novo."
                fi
                ;;
        esac
    done
}

# choose_place: leaves its letter in `place`. The two ways of using the manager are the same place.
choose_place() {
    local other
    other=$(marked "copy-$((3 - number))") || other=
    while :; do
        ask "Onde você quer guardar a cópia $number?
  a) em outro Mac, por AirDrop
  b) numa nota do gerenciador de senhas, como texto (o app Senhas, da Apple, por exemplo)
  c) no gerenciador de senhas, como arquivo anexado
  d) num pendrive ou outro disco
O app Senhas pode existir só neste Mac. Por isso, a cópia do outro Mac é a que salva se este se perder.
Digite a letra e tecle Enter."
        place=$(printf '%s' "${answer%)}" | tr ABCD abcd)
        case "$place" in
            a | b | c | d) ;;
            *)
                say "Digite só uma destas letras: a, b, c ou d."
                continue
                ;;
        esac
        case "$place${other:1:1}" in
            aa | bb | bc | cb | cc | dd)
                say "A outra cópia já está nesse lugar. As duas precisam ficar em lugares diferentes. Escolha outro."
                ;;
            *) return 0 ;;
        esac
    done
}

# store_copy <1 or 2>: from the choice of the place to the approval of what came back from it.
store_copy() {
    local words
    number=$1
    while :; do
        words=$(marked "copy-$number") || words=
        place=${words:1:1}
        case "$words" in
            *" tested")
                say "Já feito. Esta cópia foi aprovada."
                return 0
                ;;
            *" sent") say "Você já guardou esta cópia. Falta testar." ;;
            *)
                choose_place
                if [ "$place" = d ]; then send_to_drive || continue; else send_out; fi
                mark "copy-$number" "$place sent"
                ;;
        esac
        say "" "Agora o teste: a cópia precisa voltar de lá, e eu restauro as chaves num chaveiro de teste."
        if { [ "$place" = d ] && bring_from_drive; } || { [ "$place" != d ] && bring_back; }; then break; fi
        unmark "copy-$number"
        say "" "Vamos escolher outro lugar. O que você já guardou lá está cifrado, e pode apagar depois."
    done
    if [ "$number" = 2 ] || [ -z "$backup_phrase" ]; then
        say "Digite a senha das cópias, lendo do papel. Assim provo que a anotação também funciona."
        need_backup_phrase "Senha das cópias"
    fi
    if ! test_copy "$work/came-back"; then
        [ "$place" != d ] || unmark "copy-$number"
        stop "a cópia que voltou não serve ($came_from): $problem." \
            "não apague nada. Rode de novo e traga a cópia certa, ou digite trocar ou copiar quando eu pedir a cópia."
    fi
    mark "copy-$number" "$place tested"
    say "Cópia $number APROVADA."
    case "$place" in
        a | c)
            ask "O arquivo que voltou continua em $came_from.
Ele está cifrado e não faz mais falta neste Mac. Para eu apagar, digite: apagar. Para deixar onde está, só Enter."
            if [ "$answer" = apagar ] && is_copy "$came_from" && rm -f "${came_from:?}"; then
                say "Apaguei o arquivo que voltou."
            else
                say "Deixei o arquivo em $came_from."
            fi
            ;;
        d)
            if diskutil eject "$device" >/dev/null 2>&1; then
                say "Já ejetei o disco: pode tirar e guardar longe do Mac."
            else
                say "Ejete o disco pelo Finder e guarde longe do Mac."
            fi
            ;;
    esac
}

# Writes down that everything is ready, and takes away what was only needed until here.
finish() {
    local one
    put_in_state done "$public_key $certificate"
    rm -f "${copy:?}"
    for one in "${marks[@]}"; do unmark "$one"; done
    ! exists "$copy" || stop "não consegui apagar a cópia de trabalho." "rode: rm \"$copy\""
}

show_result() {
    say "" "PRONTO. As duas cópias foram restauradas com sucesso." \
        "As chaves estão no chaveiro do Nexo, trancado." \
        "Sem o papel com as senhas, as cópias não servem. Guarde o papel longe deste Mac e das cópias." \
        "Nunca mande para ninguém as senhas nem as cópias." \
        "Mande para o líder do Nexo só estas duas linhas, que não são segredo:" "" \
        "Chave pública: $public_key" "SHA-1 do certificado: $certificate"
}

# Everything is ready since another time.
check_finished() {
    say "As chaves já foram criadas e as duas cópias já foram testadas. Vou conferir; as chaves não mudam."
    unlock_release_keychain
    keychain_phrase=
    read_official_keys
    are_approved || stop "as chaves do chaveiro não são as que foram aprovadas." "não use este chaveiro e avise o líder do Nexo."
    # Only does something when the last run was stopped at the very end.
    finish
    show_result
}

# restore [<copy>]: makes the keychain again, with the same keys. What is approved stays approved; without the record of that, the
# next run tests both copies again.
restore() {
    local draft="$work/new.keychain-db" length
    ! exists "$keychain" || stop "o chaveiro do Nexo já existe neste Mac." "não mexi nele. Só restaure uma cópia se ele sumir."
    say "Vou refazer o chaveiro do Nexo a partir de ${1:-uma nota}. A cópia não muda."
    if [ -z "$1" ]; then
        ask "Abra a nota no gerenciador de senhas, copie o texto inteiro com Command+C e tecle Enter aqui. Não cole nesta janela."
        read_note "$work/copy" || stop "a área de transferência não tem o texto da cópia." "copie o texto da nota e rode de novo."
        copy_digest=$(digest "$work/copy")
        clear_clipboard
    fi
    [ -z "$1" ] || cat "$1" 2>/dev/null >"$work/copy" || stop "não consegui ler o arquivo $1." "confira o caminho e se o Terminal pode abrir essa pasta."
    prepare_tools "$root"
    need_backup_phrase "Senha das cópias" "$work/copy"
    decrypt "$work/copy" "$backup_phrase" || stop "a cópia não abriu pela segunda vez." "rode de novo."
    backup_phrase=
    public_key=$restored_public_key certificate=$restored_certificate
    ! exists "$state/done" || are_approved ||
        stop "esta cópia não é das chaves que foram aprovadas neste Mac." "não apague nada e avise o líder do Nexo."
    exists "$state/done" || ! exists "$copy" || cmp -s "$work/copy" "$copy" ||
        stop "este Mac tem uma cópia de outras chaves em $copy." "não apague nada e avise o líder do Nexo."
    say "A cópia está inteira. Agora escolha a senha do chaveiro novo. Pode ser a do antigo, que está no papel. Se for outra, anote antes."
    ask_new_phrase "Senha nova do chaveiro" ""
    keychain_phrase=$typed
    typed=
    restore_to "$draft" "$keychain_phrase" || stop "a cópia não foi restaurada: $problem." "tente com a outra cópia e avise o líder do Nexo."
    keychain_phrase=
    close_keychain "$draft"
    if ! exists "$state/done"; then
        mv -f "$work/copy" "$copy"
        read_copy_digest
        mark copy-made
    fi
    sync
    link "$draft" "$keychain" 2>/dev/null || stop "não consegui guardar o chaveiro em $keychain." "rode de novo."
    rm -f "$draft"
    sync
    say "" "PRONTO. O chaveiro do Nexo voltou, trancado, e as duas chaves assinam."
    exists "$state/done" || say "Para usar as chaves neste Mac, teste as duas cópias de novo: bash scripts/release/setup-keys.sh"
    say "" "Chave pública: $public_key" "SHA-1 do certificado: $certificate"
}

clean_up_more() {
    [ "$used_clipboard" = no ] || clear_clipboard
    if [ -n "$part" ]; then
        rm -f "${part:?}" 2>/dev/null || problems+=("sobrou um arquivo cifrado temporário. Rode: rm \"$part\"")
    fi
    take_outgoing_back || problems+=("a pasta $outgoing tem alguma coisa que não é o arquivo que eu criei. Veja o que é antes de apagar.")
    # Without the keychain, the copy of keys that were not finished is worth nothing: nobody ever saw them.
    if [ "$is_creating" = yes ] && ! exists "$keychain"; then
        rm -f "${unfinished:?}"
        unmark copy-made
    fi
}

[ $# -eq 0 ] || { [ $# -le 2 ] && [ "$1" = --restore ]; } ||
    stop "não entendi o que vem depois do nome do script." "rode só: bash scripts/release/setup-keys.sh"
from=$(absolute "${2:-}")
start release-keys
if [ $# -gt 0 ]; then
    restore "$from"
    exit 0
fi
say "Este script cria as chaves que assinam as versões do Nexo e guarda duas cópias cifradas." \
    "Cada cópia vai para um lugar fora deste Mac, que você escolhe: outro Mac, o gerenciador de senhas ou um pendrive." \
    "Nada do que é segredo aparece na tela." \
    "Para parar, digite sair ou aperte Control+C. Para continuar depois, rode o mesmo comando."

step 1 "conferir este Mac"
say "Vou baixar a ferramenta de assinatura e conferir o que já existe. Você não precisa digitar nada."
is_synced "$HOME" && stop "sua pasta pessoal está numa pasta sincronizada." "avise o líder do Nexo antes de criar as chaves."
prepare_tools "$root"
backup_phrase=
if ! exists "$keychain"; then
    if exists "$copy" || exists "$state/done"; then
        stop "as chaves do Nexo já foram criadas, mas o chaveiro sumiu de $keychain." \
            "não criei outra chave. Para refazer o chaveiro com uma das cópias: bash scripts/release/setup-keys.sh --restore <arquivo da cópia>
  Se a cópia é o texto de uma nota: bash scripts/release/setup-keys.sh --restore"
    fi
    # From a run that was cut by force before the keychain got its name. Nobody ever saw these keys.
    ! exists "$unfinished" || mv "$unfinished" "$unfinished.$(date +%Y%m%d%H%M%S)"
    unmark copy-made
    is_creating=yes
    say "Tudo certo. Ainda não existe nenhuma chave."

    step 2 "escolher duas senhas"
    ask "Invente duas senhas diferentes e escreva as duas no papel ANTES de digitar, cada uma com o seu nome:
  senha do chaveiro: abre as chaves neste Mac, a cada versão nova do Nexo
  senha das cópias: abre as cópias cifradas, se este Mac se perder
Sugestão: cinco ou mais palavras comuns, sem acento, minúsculas, separadas por espaço. O mínimo é de 12 caracteres.
Sem o papel, as cópias não servem. Guarde o papel longe deste Mac e das cópias.
Quando as duas estiverem no papel, tecle Enter."
    say "" "Agora digite cada uma duas vezes. Elas não aparecem enquanto você digita."
    ask_new_phrase "Senha nova do chaveiro" ""
    keychain_phrase=$typed
    ask_new_phrase "Senha nova das cópias" "$keychain_phrase"
    backup_phrase=$typed
    typed=

    step 3 "criar as chaves"
    say "Vou criar o certificado e a chave de atualização. Leva alguns segundos e você não precisa digitar nada."
    create_keys
    open_keychain "$keychain" "$keychain_phrase" || stop "o chaveiro novo não abriu." "rode de novo para eu conferir."
    keychain_phrase=
    read_official_keys
    marked copy-made >/dev/null || stop "o chaveiro guardado não é o que eu criei." "não apague nada e avise o líder do Nexo."
    say "Chaves criadas e guardadas no chaveiro do Nexo, que já está trancado."
else
    [ -f "$keychain" ] && [ ! -L "$keychain" ] || stop "$keychain não é um arquivo comum." "avise o líder do Nexo."
    # The last run stopped right after the keychain got its name.
    if [ -f "$unfinished" ] && ! exists "$copy" && ! exists "$state/done"; then mv "$unfinished" "$copy"; fi
    say "O chaveiro do Nexo já existe. Continuo de onde parou, com as mesmas chaves."

    step 2 "abrir o chaveiro"
    if [ -e "$state/done" ]; then
        check_finished
        exit 0
    fi
    say "Digite a senha do chaveiro do Nexo, que você criou da outra vez."
    unlock_release_keychain
    keychain_phrase=
    read_official_keys
    [ -f "$copy" ] || stop_to_start_over "as chaves existem, mas a cópia cifrada sumiu antes de ser testada."
    read_copy_digest
    marked copy-made >/dev/null || stop_to_start_over "a cópia cifrada deste Mac não é das chaves que estão no chaveiro do Nexo."
    step 3 "criar as chaves"
    say "Já feito. As chaves continuam as mesmas."
fi

step 4 "guardar e testar a cópia 1"
store_copy 1
step 5 "guardar e testar a cópia 2"
store_copy 2
finish
show_result
