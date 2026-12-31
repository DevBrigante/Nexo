#!/bin/bash
# Creates the keys that sign the releases of Nexo, and proves that two encrypted copies of them can be restored. Only the owner
# of the project runs it, on their own Mac, as many times as needed: it continues from where it stopped.
#
# usage: bash scripts/release/setup-keys.sh
#        bash scripts/release/setup-keys.sh --restore <copy>     makes the keychain again from one of the copies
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
#   copy-made, usb-copied, usb-tested, manager-sent, manager-tested     how far it got, each with the SHA-256 of the copy, the public
#                             key and the SHA-1 of the certificate, so that it is worth nothing for another copy or other keys
#   done                      the public key and the SHA-1 of the certificate, once everything is ready
#   pending                   see common.sh
#
# To restore a copy, use --restore. For whoever does not have this script any more: a copy is a text encrypted by
# `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256`. After the line "nexo-release-keys 2" it has name=value lines:
# public_key, certificate_sha1, ed25519_seed (what sign_update reads), p12_phrase and p12_base64 (the certificate and its private
# key). The last one, sha256, is of all the lines before it. Do not write any of it to a file.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
. "$here/common.sh"

root=$(cd "$here/../.." && pwd -P)
copy_name=nexo-release-keys.enc
copy="$state/$copy_name"
unfinished="$state/unfinished.enc"
marks=(copy-made usb-copied usb-tested manager-sent manager-tested)
public_key=
certificate=
copy_digest=
volume=
device=
kind=
# What this run made outside its own folder, and has to take away if it does not get to the end.
part=
outgoing=
is_creating=no

step() { printf '\n== Passo %s de 7: %s\n' "$1" "$2"; }

put_in_state() {
    printf '%s\n' "$2" >"$work/mark"
    mv -f "$work/mark" "$state/$1"
}

# mark <name> [<detail>], and is_marked <name>: for this copy of these keys, and no other.
mark() { put_in_state "$1" "$copy_digest $public_key $certificate${2:+ $2}"; }
is_marked() {
    [ -f "$state/$1" ] && [ -n "$copy_digest" ] && [ -n "$public_key" ] && [ -n "$certificate" ] || return 1
    case "$(cat "$state/$1")" in
        "$copy_digest $public_key $certificate" | "$copy_digest $public_key $certificate image") return 0 ;;
        *) return 1 ;;
    esac
}
unmark() { rm -f "${state:?}/${1:?}"; }
is_image() { case "$(cat "$state/$1" 2>/dev/null)" in *" image") return 0 ;; *) return 1 ;; esac; }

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
        ask_secret "Repita a mesma senha"
        if [ "$typed" = "$first" ]; then return 0; fi
        say "As duas não são iguais. Vamos de novo."
    done
    stop "não consegui uma senha nova em 3 tentativas." "rode de novo com calma. Nenhuma chave foi criada."
}

create_keys() {
    local draft="$work/new.keychain-db" content sum again="avise o líder do Nexo. Nenhuma chave foi guardada."
    printf '%s\n' '[req]' 'distinguished_name = dn' 'prompt = no' 'x509_extensions = ext' '[dn]' "CN = $certificate_name" \
        '[ext]' 'basicConstraints = critical,CA:FALSE' 'keyUsage = critical,digitalSignature' \
        'extendedKeyUsage = critical,codeSigning' >"$work/certificate.cnf"
    signing_pem=$(openssl req -newkey rsa:4096 -nodes -x509 -sha256 -days 3650 -config "$work/certificate.cnf" \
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
    [ "$file" != "$copy" ] || stop_to_start_over "$reason. Se a senha só está errada no gerenciador, corrija lá e rode de novo."
    stop "$reason." "confira o arquivo e a senha das cópias no gerenciador, ou use a outra cópia. Não apague nada."
}

disk_value() { plutil -extract "$1" raw -o - "$work/disk" 2>/dev/null || true; }

# is_drive <folder in /Volumes>: something that can be taken away and written to, and never the disk of the system, the network
# or a synchronized folder, which have no device of their own. Leaves its device in `device` and what it is in `kind`.
is_drive() {
    [ -d "$1" ] && [ ! -L "$1" ] && diskutil info -plist "$1" >"$work/disk" 2>/dev/null || return 1
    [ "$(disk_value MountPoint)" = "$1" ] && [ "$(disk_value WritableVolume)" = true ] || return 1
    [ "$(disk_value Internal)" = false ] || [ "$(disk_value RemovableMedia)" = true ] || return 1
    device=$(disk_value DeviceIdentifier)
    kind=
    [ "$(disk_value BusProtocol)" != "Disk Image" ] || kind=image
    case "$device" in disk[0-9]*) ;; *) return 1 ;; esac
    [ "$(stat -f %d "$1")" != "$(stat -f %d /)" ] && [ "$(stat -f %d "$1")" != "$(stat -f %d "$HOME")" ]
}

# Leaves the chosen one in `volume`, `device` and `kind`.
choose_drive() {
    local one drives label
    while :; do
        drives=()
        for one in /Volumes/*; do
            if is_drive "$one"; then drives+=("$one"); fi
        done
        if [ "${#drives[@]}" -eq 0 ]; then
            ask "Não encontrei nenhum pendrive em que eu possa gravar. Conecte um e tecle Enter (ou digite sair)."
            continue
        fi
        say "" "Discos externos conectados:"
        for ((one = 0; one < ${#drives[@]}; one++)); do
            is_drive "${drives[one]}" || true
            label=
            [ "$kind" != image ] || label=" (imagem de disco: NÃO é um pendrive)"
            printf '  %s. %s, %s%s\n' "$((one + 1))" "$(printf '%s' "${drives[one]#/Volumes/}" | tr -d '[:cntrl:]')" \
                "$(disk_value TotalSize | awk '{ printf "%.1f GB", $1 / 1000000000 }')" "$label"
        done
        ask "Digite o número do seu pendrive e tecle Enter. Para procurar de novo, só Enter."
        [[ $answer =~ ^[1-9][0-9]?$ ]] && [ "$answer" -le "${#drives[@]}" ] || continue
        volume=${drives[answer - 1]}
        is_drive "$volume" || continue
        if [ "$kind" = image ]; then
            ask "Isso é um arquivo aberto como disco, que pode estar neste mesmo Mac. Se for mesmo o que você quer, digite: imagem"
            [ "$answer" = imagem ] || continue
        fi
        return 0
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

copy_to_drive() {
    say "Vou copiar o arquivo cifrado para o pendrive. Não apago nem troco nada do que já está nele." \
        "Se o macOS perguntar se o Terminal pode usar o disco removível, clique em Permitir."
    choose_drive
    while exists "$volume/$copy_name" && ! is_copy "$volume/$copy_name"; do
        say "" "Este pendrive já tem outra coisa com o nome que eu uso, e não mexi nela:" "  $volume/$copy_name" \
            "Não apague: pode ser a cópia boa de outras chaves. Guarde este pendrive e conecte outro."
        ask "Quando o outro estiver conectado, tecle Enter (ou digite sair)."
        choose_drive
    done
    is_copy "$volume/$copy_name" || place_copy "$volume" ||
        stop "não consegui gravar no pendrive." "veja se ele está cheio, protegido contra gravação ou sem permissão para o Terminal (Ajustes > Privacidade e Segurança > Arquivos e Pastas) e rode de novo."
    sync
    mark usb-copied
    say "Copiado."
}

test_drive() {
    say "Vou desconectar e reconectar o pendrive sozinho, ler a cópia de volta e restaurar as chaves num chaveiro de teste."
    [ -n "$volume" ] || choose_drive
    [ -n "$backup_phrase" ] || need_backup_phrase "Senha das cópias"
    # What was just written could come from the memory of the Mac, and not from the drive.
    if ! { diskutil unmount "$device" && diskutil mount "$device"; } >/dev/null 2>&1; then
        diskutil mount "$device" >/dev/null 2>&1 || true
        stop "não consegui desconectar e reconectar o pendrive." "feche o que estiver usando o pendrive, conecte de novo e rode de novo."
    fi
    diskutil info -plist "$device" >"$work/disk" 2>/dev/null || true
    volume=$(disk_value MountPoint)
    if [ -z "$volume" ] || [ ! -f "$volume/$copy_name" ] || [ -L "$volume/$copy_name" ]; then
        unmark usb-copied
        stop "a cópia não está neste pendrive." "rode de novo e escolha o pendrive certo; se for ele, eu copio outra vez."
    fi
    if ! cat "$volume/$copy_name" 2>/dev/null >"$work/from-drive"; then
        unmark usb-copied
        stop "não consegui ler a cópia de volta do pendrive." "ele pode estar com defeito. Rode de novo com outro pendrive."
    fi
    if ! test_copy "$work/from-drive"; then
        unmark usb-copied
        stop "a cópia que está em $volume/$copy_name não serve: $problem." "não apague esse arquivo: guarde este pendrive, conecte outro e rode de novo."
    fi
    mark usb-tested "$kind"
    if diskutil eject "$device" >/dev/null 2>&1; then
        say "Cópia do pendrive APROVADA. Já ejetei: pode tirar o pendrive e guardar longe do Mac."
    else
        say "Cópia do pendrive APROVADA. Ejete o pendrive pelo Finder e guarde longe do Mac."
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

send_to_manager() {
    find_downloads
    say "Agora a segunda cópia, no gerenciador de senhas." \
        "Se o macOS perguntar se o Terminal pode usar a pasta Downloads, clique em Permitir."
    outgoing=$(mktemp -d "$downloads/nexo-para-o-gerenciador.XXXXXX" 2>/dev/null) || outgoing=
    [ -n "$outgoing" ] && place_copy "$outgoing" ||
        stop "não consegui gravar em $downloads." "libere a pasta para o Terminal em Ajustes > Privacidade e Segurança > Arquivos e Pastas e rode de novo."
    ask "Criei uma pasta com o arquivo $copy_name dentro:
  $outgoing
Anexe esse arquivo a um item novo no gerenciador de senhas e salve.
Quando estiver salvo, tecle Enter. Eu apago essa pasta, para o teste usar só o que voltar do gerenciador."
    if ! take_outgoing_back; then
        say "" "ATENÇÃO: deixei a pasta $outgoing, porque ela tem alguma coisa que não é o arquivo que eu criei." \
            "Veja o que é antes de apagar."
        outgoing=
    fi
    mark manager-sent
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

test_manager() {
    local real
    find_downloads
    while :; do
        ask "Baixe o arquivo $copy_name do gerenciador de senhas para a pasta $downloads e tecle Enter.
Se ele foi para outro lugar, arraste o arquivo para esta janela e tecle Enter.
Eu não tenho como saber de onde o arquivo veio: use mesmo o que o gerenciador devolver, e não outra cópia.
Para eu criar outra pasta com o arquivo para você salvar, digite: copiar"
        if [ "$answer" = copiar ]; then
            send_to_manager
            continue
        fi
        path="$downloads/$copy_name"
        [ -z "$answer" ] || dropped_path "$answer"
        if [ ! -f "$path" ] || [ -L "$path" ]; then
            say "Não achei esse arquivo: $path"
            continue
        fi
        real=$(cd "$(dirname "$path")" && pwd -P) || continue
        real="$real/$(basename "$path")"
        case "$real" in
            /Volumes/*) say "Esse arquivo está num disco externo. Preciso do que voltou do gerenciador de senhas." ;;
            "$downloads"/nexo-para-o-gerenciador.*) say "Essa é uma pasta que eu criei para enviar o arquivo. Preciso do que voltou do gerenciador de senhas." ;;
            *)
                if [ "$real" -ef "$copy" ]; then
                    say "Esse é o meu arquivo de trabalho. Preciso do que voltou do gerenciador de senhas."
                else
                    break
                fi
                ;;
        esac
    done
    say "Agora copie do gerenciador a senha das cópias e cole aqui. Assim provo que a senha guardada também funciona."
    need_backup_phrase "Senha das cópias, vinda do gerenciador"
    cat "$real" 2>/dev/null >"$work/from-manager" || stop "não consegui ler $real." "confira se o Terminal pode abrir essa pasta e rode de novo."
    test_copy "$work/from-manager" ||
        stop "o arquivo $real não serve: $problem." "confira se baixou o arquivo certo e rode de novo. Para salvar outra cópia, digite copiar quando eu pedir o arquivo."
    mark manager-tested
    say "Cópia do gerenciador APROVADA."
    ask "O arquivo baixado continua em $real.
Ele está cifrado e não faz mais falta. Para eu apagar, digite: apagar. Para deixar onde está, só Enter."
    if [ "$answer" = apagar ] && is_copy "$real" && rm -f "${real:?}"; then
        say "Apaguei o arquivo baixado."
    else
        say "Deixei o arquivo baixado em $real."
    fi
}

# finish_with <image or nothing>: writes down that everything is ready. While the first copy is only in a disk image, the
# encrypted copy stays on this Mac, to go to a real drive later.
finish_with() {
    local one
    put_in_state done "$public_key $certificate${1:+ $1}"
    if [ -z "$1" ]; then
        rm -f "${copy:?}"
        for one in "${marks[@]}"; do unmark "$one"; done
        ! exists "$copy" || stop "não consegui apagar a cópia de trabalho." "rode: rm \"$copy\""
    fi
}

show_result() {
    if is_image done; then
        say "" "PRONTO, MAS FALTA UM PENDRIVE DE VERDADE." \
            "A primeira cópia está numa imagem de disco, que é um arquivo e pode se perder junto com este Mac." \
            "Rode este script de novo com um pendrive para trocar. Até lá, a cópia cifrada continua neste Mac."
    else
        say "" "PRONTO. As duas cópias foram restauradas com sucesso."
    fi
    say "As chaves estão no chaveiro do Nexo, trancado." \
        "Nunca mande para ninguém as senhas nem o arquivo $copy_name." \
        "Mande para o líder do Nexo só estas duas linhas, que não são segredo:" "" \
        "Chave pública: $public_key" "SHA-1 do certificado: $certificate"
}

# Everything is ready since another time: checks it, and offers a real drive in the place of a disk image.
check_finished() {
    say "As chaves já foram criadas e as duas cópias já foram testadas. Vou conferir; as chaves não mudam."
    unlock_release_keychain
    keychain_phrase=
    read_official_keys
    are_approved || stop "as chaves do chaveiro não são as que foram aprovadas." "não use este chaveiro e avise o líder do Nexo."
    if is_image done && [ -f "$copy" ]; then
        ask "A primeira cópia está numa imagem de disco. Para trocar agora por um pendrive de verdade, digite: pendrive. Para deixar assim, só Enter."
        if [ "$answer" = pendrive ]; then
            read_copy_digest
            copy_to_drive
            test_drive
            finish_with "$kind"
        fi
    elif ! is_image done; then
        # Only does something when the last run was stopped at the very end.
        finish_with ""
    fi
    show_result
}

# restore <copy>: makes the keychain again, with the same keys. What is approved stays approved; without the record of that, the
# next run tests both copies again.
restore() {
    local draft="$work/new.keychain-db"
    ! exists "$keychain" || stop "o chaveiro do Nexo já existe neste Mac." "não mexi nele. Só restaure uma cópia se ele sumir."
    say "Vou refazer o chaveiro do Nexo a partir da cópia $1. O arquivo da cópia não muda."
    cat "$1" 2>/dev/null >"$work/copy" || stop "não consegui ler o arquivo $1." "confira o caminho e se o Terminal pode abrir essa pasta."
    prepare_tools "$root"
    need_backup_phrase "Senha das cópias" "$work/copy"
    decrypt "$work/copy" "$backup_phrase" || stop "a cópia não abriu pela segunda vez." "rode de novo."
    backup_phrase=
    public_key=$restored_public_key certificate=$restored_certificate
    ! exists "$state/done" || are_approved ||
        stop "esta cópia não é das chaves que foram aprovadas neste Mac." "não apague nada e avise o líder do Nexo."
    exists "$state/done" || ! exists "$copy" || cmp -s "$work/copy" "$copy" ||
        stop "este Mac tem uma cópia de outras chaves em $copy." "não apague nada e avise o líder do Nexo."
    say "A cópia está inteira. Agora crie uma senha para o chaveiro novo. Pode ser a mesma do chaveiro antigo."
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

[ $# -eq 0 ] || { [ $# -eq 2 ] && [ "$1" = --restore ] && [ -n "$2" ]; } ||
    stop "não entendi o que vem depois do nome do script." "rode só: bash scripts/release/setup-keys.sh"
from=$(absolute "${2:-}")
start release-keys
if [ -n "$from" ]; then
    restore "$from"
    exit 0
fi
say "Este script cria as chaves que assinam as versões do Nexo e guarda duas cópias cifradas." \
    "Você vai precisar de um pendrive e do seu gerenciador de senhas. Nada do que é segredo aparece na tela." \
    "Para parar, digite sair ou aperte Control+C. Para continuar depois, rode o mesmo comando."

step 1 "conferir este Mac"
say "Vou baixar a ferramenta de assinatura e conferir o que já existe. Você não precisa digitar nada."
is_synced "$HOME" && stop "sua pasta pessoal está numa pasta sincronizada." "avise o líder do Nexo antes de criar as chaves."
prepare_tools "$root"
backup_phrase=
if ! exists "$keychain"; then
    if exists "$copy" || exists "$state/done"; then
        stop "as chaves do Nexo já foram criadas, mas o chaveiro sumiu de $keychain." \
            "não criei outra chave. Para refazer o chaveiro com uma das cópias: bash scripts/release/setup-keys.sh --restore <arquivo da cópia>"
    fi
    # From a run that was cut by force before the keychain got its name. Nobody ever saw these keys.
    ! exists "$unfinished" || mv "$unfinished" "$unfinished.$(date +%Y%m%d%H%M%S)"
    unmark copy-made
    is_creating=yes
    say "Tudo certo. Ainda não existe nenhuma chave."

    step 2 "escolher duas senhas"
    say "Crie duas senhas novas e diferentes no gerenciador, com 12 caracteres ou mais, e digite ou cole cada uma duas vezes." \
        "A primeira abre o chaveiro do Nexo neste Mac. A segunda abre as cópias. Elas não aparecem enquanto você digita."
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
    is_marked copy-made || stop "o chaveiro guardado não é o que eu criei." "não apague nada e avise o líder do Nexo."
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
    is_marked copy-made || stop_to_start_over "a cópia cifrada deste Mac não é das chaves que estão no chaveiro do Nexo."
    step 3 "criar as chaves"
    say "Já feito. As chaves continuam as mesmas."
fi

step 4 "guardar a primeira cópia no pendrive"
if is_marked usb-tested || is_marked usb-copied; then say "Já feito."; else copy_to_drive; fi

step 5 "testar a cópia do pendrive"
if is_marked usb-tested; then say "Já feito. Esta cópia foi aprovada."; else test_drive; fi

step 6 "guardar a segunda cópia no gerenciador de senhas"
if is_marked manager-tested || is_marked manager-sent; then say "Já feito."; else send_to_manager; fi

step 7 "testar a cópia do gerenciador e terminar"
if is_marked manager-tested; then say "Já feito. Esta cópia foi aprovada."; else test_manager; fi
is_marked usb-tested && is_marked manager-tested || stop "falta aprovar uma das cópias." "rode de novo."
if is_image usb-tested; then finish_with image; else finish_with ""; fi
show_result
