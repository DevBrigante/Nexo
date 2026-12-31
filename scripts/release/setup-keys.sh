#!/bin/bash
# Creates the keys that sign the releases of Nexo, and proves that two encrypted copies of them can be restored. Only the owner
# of the project runs it, on their own Mac, as many times as needed: it continues from where it stopped.
#
# usage: bash scripts/release/setup-keys.sh
#
# The keys are a self-signed certificate, for codesign, and an Ed25519 key, for the updates. They live in a keychain of their own,
# always locked, and nothing here ever puts a second pair in the place of an existing one:
# - The keychain is built in a temporary folder and only gets its name when complete, together with the encrypted copy.
# - The public key only shows at the end, when both copies were restored. A key without copies is never in use.
#
# What is where, besides the keychain, in $state:
#   unfinished.enc            the encrypted copy while the keychain does not have its name yet
#   nexo-release-keys.enc     the encrypted copy, until both places have one that was restored
#   usb-copied, usb-tested, manager-sent, manager-tested     how far it got, each with the SHA-256 of the copy
#   done                      the public key and the SHA-1 of the certificate, once everything is ready
#
# To open a copy by hand (it prints the private keys):
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -in nexo-release-keys.enc
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
. "$here/common.sh"

root=$(cd "$here/../.." && pwd -P)
state="$HOME/Library/Application Support/Nexo Release Setup"
copy_name=nexo-release-keys.enc
copy="$state/$copy_name"
unfinished="$state/unfinished.enc"
public_key=
certificate=
volume=
device=

step() { printf '\n== Passo %s de 7: %s\n' "$1" "$2"; }

digest() { shasum -a 256 "$1" | awk '{ print $1 }'; }

mark() {
    printf '%s\n' "$2" >"$work/mark"
    mv -f "$work/mark" "$state/$1"
}
unmark() { rm -f "$state/$1"; }
# is_marked <name>: only for the copy that exists now.
is_marked() { [ -f "$state/$1" ] && [ "$(cat "$state/$1")" = "$(digest "$copy")" ]; }

# Only for keys that were never shown nor used. The person decides, and nothing is erased.
stop_to_start_over() {
    stop "$1" "não criei outra chave no lugar.
  Se as chaves já foram usadas, ou se você não tem certeza, não mexa em nada e avise o líder do Nexo.
  Se o script nunca chegou a dizer PRONTO, elas nunca foram usadas e dá para recomeçar. Guarde as antigas com outro nome:
    mv \"$keychain\" \"${keychain%.keychain-db}-antigo-$(date +%Y%m%d%H%M%S).keychain-db\"
    mv \"$state\" \"$state antigo $(date +%Y%m%d%H%M%S)\"
  Se um desses comandos disser que o arquivo não existe, tudo bem. Depois rode o script de novo."
}

# decrypt <file> <phrase>: puts what is in the copy in the restored_* variables.
decrypt() {
    local line
    restored_seed= restored_phrase= restored_p12=
    # The wrong phrase may give bytes that bash complains about.
    { payload=$(openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -in "$1" -pass fd:3 3< <(printf '%s\n' "$2")); } \
        2>/dev/null || return 1
    while IFS= read -r line; do
        case "$line" in
            ed25519_seed=*) restored_seed=${line#*=} ;;
            p12_phrase=*) restored_phrase=${line#*=} ;;
            p12_base64=*) restored_p12=${line#*=} ;;
        esac
    done < <(printf '%s\n' "$payload")
    payload=
    is_seed "$restored_seed" && [ -n "$restored_phrase" ] && [ -n "$restored_p12" ]
}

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
    local draft="$work/new.keychain-db"
    printf '%s\n' '[req]' 'distinguished_name = dn' 'prompt = no' 'x509_extensions = ext' '[dn]' "CN = $certificate_name" \
        '[ext]' 'basicConstraints = critical,CA:FALSE' 'keyUsage = critical,digitalSignature' \
        'extendedKeyUsage = critical,codeSigning' >"$work/certificate.cnf"
    signing_pem=$(openssl req -newkey rsa:4096 -nodes -x509 -sha256 -days 3650 -config "$work/certificate.cnf" \
        -keyout /dev/stdout -out "$work/certificate" 2>/dev/null) ||
        stop "não consegui criar o certificado." "rode de novo. Nada foi guardado."
    # The phrase of this file goes with it, inside the encrypted copy: `security` does not import one without a phrase.
    transport_phrase=$(openssl rand -hex 24)
    printf '%s\n' "$signing_pem" | openssl pkcs12 -export -name "$certificate_name" -inkey /dev/stdin -in "$work/certificate" \
        -passout fd:3 -out "$work/identity" 3< <(printf '%s\n' "$transport_phrase") 2>/dev/null ||
        stop "não consegui preparar o certificado." "rode de novo. Nada foi guardado."
    signing_pem=
    seed=$("$work/ed25519" generate)
    is_seed "$seed" || stop "a chave de atualização saiu num formato inesperado." "avise o líder do Nexo. Nada foi guardado."

    temporary_keychains+=("$draft")
    security_command create-keychain -p "$keychain_phrase" "$draft" && [ -f "$draft" ] ||
        stop "o macOS não criou o chaveiro." "rode de novo. Nada foi guardado."
    keep_search_list
    # Locks when the Mac sleeps and after 15 minutes.
    security set-keychain-settings -l -u -t 900 "$draft"
    open_keychain "$draft" "$keychain_phrase" || stop "o chaveiro novo não abriu com a sua senha." "avise o líder do Nexo. Nada foi guardado."
    security_command import "$work/identity" -f pkcs12 -k "$draft" -P "$transport_phrase" -T /usr/bin/codesign ||
        stop "o macOS não aceitou o certificado no chaveiro." "avise o líder do Nexo. Nada foi guardado."
    # Without it, macOS would open a window at every signature.
    security_command set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_phrase" "$draft" ||
        stop "o macOS não liberou o certificado para assinar." "avise o líder do Nexo. Nada foi guardado."
    security_command add-generic-password -a "$seed_account" -s "$seed_service" -w "$seed" -T /usr/bin/security "$draft" ||
        stop "o macOS não guardou a chave de atualização." "avise o líder do Nexo. Nada foi guardado."

    printf 'nexo-release-keys 1\ned25519_seed=%s\np12_phrase=%s\np12_base64=%s\n' "$seed" "$transport_phrase" \
        "$(openssl base64 -A -in "$work/identity")" |
        openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -salt -out "$unfinished" -pass fd:3 \
            3< <(printf '%s\n' "$backup_phrase") 2>/dev/null ||
        stop "não consegui cifrar a cópia das chaves." "veja se há espaço no disco e rode de novo. Nada foi guardado."
    decrypt "$unfinished" "$backup_phrase" && [ "$restored_seed" = "$seed" ] ||
        stop "a cópia cifrada não abriu de volta." "avise o líder do Nexo. Nada foi guardado."
    drop_restored
    transport_phrase= seed=
    close_keychain "$draft"

    # From here on the keys exist. A hard link never replaces a file, and the next run finishes what stops between the two lines.
    ln "$draft" "$keychain" || stop "não consegui guardar o chaveiro em $keychain." "se já existe um arquivo aí, rode de novo para eu conferir."
    mv "$unfinished" "$copy"
    rm -f "$draft"
    sync
}

drop_restored() { restored_seed= restored_phrase= restored_p12=; }

# Reads from the dedicated keychain, which has to be open, what every copy has to match, and locks it.
read_official_keys() {
    certificate=$(identity_in "$keychain")
    read_seed
    close_keychain "$keychain"
    if [ -z "$certificate" ] || ! is_seed "$seed"; then
        local missing="a chave de atualização"
        [ -n "$certificate" ] || missing="o certificado"
        [ -n "$certificate" ] || is_seed "$seed" || missing="o certificado e a chave de atualização"
        stop_to_start_over "o chaveiro do Nexo existe, mas está incompleto: falta $missing."
    fi
    public_key=$(public_key_of "$seed")
    # The key has to work with the tool that signs the updates, and not only here.
    printf 'nexo\n' >"$work/sample"
    is_signed_by "$seed" || stop "a chave de atualização não assinou como deveria." "avise o líder do Nexo."
    seed=
}

# is_signed_by <seed>: does it sign for the official public key?
is_signed_by() {
    local signature
    signature=$(sign "$1" "$work/sample") || return 1
    "$work/ed25519" verify "$public_key" "$signature" "$work/sample" 2>/dev/null
}

# test_copy <file that came back>: the phrase is in `backup_phrase`, and already opens the copy that is on this Mac.
test_copy() {
    local again="$work/restored.keychain-db" found
    [ "$(digest "$1")" = "$(digest "$copy")" ] || return 1
    decrypt "$1" "$backup_phrase" || return 1
    printf '%s' "$restored_p12" | openssl base64 -A -d >"$work/restored-identity" || return 1
    test_phrase=$(openssl rand -hex 24)
    temporary_keychains+=("$again")
    security_command create-keychain -p "$test_phrase" "$again" || return 1
    keep_search_list
    open_keychain "$again" "$test_phrase" || return 1
    security_command import "$work/restored-identity" -f pkcs12 -k "$again" -P "$restored_phrase" -T /usr/bin/codesign || return 1
    found=$(identity_in "$again")
    security delete-keychain "$again" >/dev/null 2>&1 || return 1
    rm -f "$work/restored-identity"
    [ "$found" = "$certificate" ] || return 1
    is_signed_by "$restored_seed" || return 1
    drop_restored
    say "Certificado: é o mesmo. Chave de atualização: assina como a oficial."
}

need_backup_phrase() {
    local attempt
    for attempt in 1 2 3; do
        ask_secret "$1"
        if decrypt "$copy" "$typed"; then
            drop_restored
            backup_phrase=$typed
            typed=
            return 0
        fi
        say "Essa senha não abre a cópia."
    done
    stop_to_start_over "a senha das cópias não conferiu 3 vezes. Se ela só está errada no gerenciador, corrija lá e rode de novo."
}

disk_value() { plutil -extract "$1" raw -o - "$work/disk" 2>/dev/null || true; }

# is_drive <folder in /Volumes>: something that can be taken away and written to, and never the disk of the system, the network
# or a synchronized folder, which have no device of their own. Leaves its device in `device` and what it is in `kind`.
is_drive() {
    [ -d "$1" ] && [ ! -L "$1" ] && diskutil info -plist "$1" >"$work/disk" 2>/dev/null || return 1
    [ "$(disk_value MountPoint)" = "$1" ] && [ "$(disk_value WritableVolume)" = true ] || return 1
    [ "$(disk_value Internal)" = false ] || [ "$(disk_value RemovableMedia)" = true ] || return 1
    device=$(disk_value DeviceIdentifier)
    kind=$(disk_value BusProtocol)
    case "$device" in disk[0-9]*) ;; *) return 1 ;; esac
    [ "$(stat -f %d "$1")" != "$(stat -f %d /)" ] && [ "$(stat -f %d "$1")" != "$(stat -f %d "$HOME")" ]
}

# Leaves the chosen one in `volume` and `device`.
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
            [ "$kind" != "Disk Image" ] || label=" (imagem de disco: NÃO é um pendrive)"
            printf '  %s. %s, %s%s\n' "$((one + 1))" "$(printf '%s' "${drives[one]#/Volumes/}" | tr -d '[:cntrl:]')" \
                "$(disk_value TotalSize | awk '{ printf "%.1f GB", $1 / 1000000000 }')" "$label"
        done
        ask "Digite o número do seu pendrive e tecle Enter. Para procurar de novo, só Enter."
        [[ $answer =~ ^[1-9][0-9]?$ ]] && [ "$answer" -le "${#drives[@]}" ] || continue
        volume=${drives[answer - 1]}
        is_drive "$volume" || continue
        if [ "$kind" = "Disk Image" ]; then
            ask "Isso é um arquivo aberto como disco, que pode estar neste mesmo Mac. Se for mesmo o que você quer, digite: imagem"
            [ "$answer" = imagem ] || continue
        fi
        return 0
    done
}

copy_to_drive() {
    local target part
    say "Vou copiar o arquivo cifrado para o pendrive. Não apago nem troco nada do que já está nele." \
        "Se o macOS perguntar se o Terminal pode usar o disco removível, clique em Permitir."
    choose_drive
    target="$volume/$copy_name"
    part="$volume/.$copy_name.part"
    if [ -e "$target" ]; then
        cmp -s "$copy" "$target" ||
            stop "o pendrive já tem um $copy_name diferente deste." "ele pode ser a cópia de outra chave. Use outro pendrive ou avise o líder do Nexo."
    else
        if ! { cp -X "$copy" "$part" && cmp -s "$copy" "$part" && mv -n "$part" "$target" && [ ! -e "$part" ]; } 2>/dev/null; then
            rm -f "$part" 2>/dev/null || true
            stop "não consegui gravar no pendrive." "veja se ele está cheio, protegido contra gravação ou sem permissão para o Terminal (Ajustes > Privacidade e Segurança > Arquivos e Pastas) e rode de novo."
        fi
    fi
    sync
    mark usb-copied "$(digest "$copy")"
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
    if [ -z "$volume" ] || [ ! -f "$volume/$copy_name" ]; then
        unmark usb-copied
        stop "a cópia não está neste pendrive." "rode de novo e escolha o pendrive certo; se for ele, eu copio outra vez."
    fi
    if ! { cp -X "$volume/$copy_name" "$work/from-drive" 2>/dev/null && test_copy "$work/from-drive"; }; then
        unmark usb-copied
        stop "a cópia do pendrive está estragada ou não é a destas chaves." "apague o arquivo $copy_name do pendrive, ou use outro, e rode de novo."
    fi
    mark usb-tested "$(digest "$copy")"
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

# Where the person takes the copy from: Downloads, unless it is a synchronized folder.
find_outbox() {
    outbox=$(cd "$HOME/Downloads" 2>/dev/null && pwd -P) || outbox=$HOME
    if is_synced "$outbox"; then outbox=$HOME; fi
    outgoing="$outbox/$copy_name"
}

send_to_manager() {
    find_outbox
    say "Agora a segunda cópia, no gerenciador de senhas." \
        "Se o macOS perguntar se o Terminal pode usar a pasta Downloads, clique em Permitir."
    if [ -e "$outgoing" ] && ! cmp -s "$copy" "$outgoing"; then
        stop "já existe um $copy_name diferente em $outbox." "mude esse arquivo de lugar e rode de novo. Se não souber o que ele é, avise o líder do Nexo."
    fi
    [ -e "$outgoing" ] || cp -X "$copy" "$outgoing" 2>/dev/null ||
        stop "não consegui gravar em $outbox." "libere a pasta para o Terminal em Ajustes > Privacidade e Segurança > Arquivos e Pastas e rode de novo."
    ask "Deixei o arquivo $copy_name em $outbox.
Anexe esse arquivo a um item novo no gerenciador de senhas e salve.
Quando estiver salvo, tecle Enter. Eu apago o arquivo desta pasta, para o teste usar só o que voltar do gerenciador."
    if cmp -s "$copy" "$outgoing"; then rm -f "$outgoing"; fi
    mark manager-sent "$(digest "$copy")"
}

# Turns what Terminal writes when a file is dropped on it into a path: \ before some letters, or quotes, and a space at the end.
dropped_path() {
    local text=$1 result= letter at
    while [ "${text% }" != "$text" ]; do text=${text% }; done
    case "$text" in
        \'*\') result=${text:1:${#text}-2} ;;
        *)
            for ((at = 0; at < ${#text}; at++)); do
                letter=${text:at:1}
                if [ "$letter" = '\' ]; then
                    at=$((at + 1))
                    letter=${text:at:1}
                fi
                result="$result$letter"
            done
            ;;
    esac
    case "$result" in '~/'*) result="$HOME/${result#??}" ;; esac
    path=$result
}

test_manager() {
    local real
    find_outbox
    while :; do
        ask "Baixe o arquivo $copy_name do gerenciador de senhas para a pasta $outbox e tecle Enter.
Se ele foi para outro lugar, arraste o arquivo para esta janela e tecle Enter.
Para eu deixar outra cópia para você salvar, digite: copiar"
        if [ "$answer" = copiar ]; then
            send_to_manager
            continue
        fi
        path=$outgoing
        [ -z "$answer" ] || dropped_path "$answer"
        if [ ! -f "$path" ] || [ -L "$path" ]; then
            say "Não achei esse arquivo."
            continue
        fi
        real="$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")"
        case "$real" in
            /Volumes/*) say "Esse arquivo está num disco externo. Preciso do que voltou do gerenciador de senhas." ;;
            "$copy") say "Esse é o meu arquivo de trabalho. Preciso do que voltou do gerenciador de senhas." ;;
            *) break ;;
        esac
    done
    say "Agora copie do gerenciador a senha das cópias e cole aqui. Assim provo que a senha guardada também funciona."
    need_backup_phrase "Senha das cópias, vinda do gerenciador"
    if ! { cp -X "$real" "$work/from-manager" 2>/dev/null && test_copy "$work/from-manager"; }; then
        stop "o arquivo que voltou do gerenciador está estragado ou não é o destas chaves." "confira se baixou o arquivo certo e rode de novo. Para salvar outra cópia, digite copiar quando eu pedir o arquivo."
    fi
    # It is the encrypted copy, byte by byte, and the manager has it.
    if cmp -s "$copy" "$real"; then rm -f "$real"; fi
    mark manager-tested "$(digest "$copy")"
    say "Cópia do gerenciador APROVADA. Apaguei o arquivo baixado."
}

show_result() {
    say "" "PRONTO. As chaves estão no chaveiro do Nexo, trancado, e as duas cópias foram restauradas com sucesso." \
        "Mande estas duas linhas para o líder do Nexo. Elas não são segredo:" "" \
        "Chave pública: $public_key" "SHA-1 do certificado: $certificate" "" \
        "Nunca mande para ninguém as senhas nem o arquivo $copy_name."
}

# Everything is ready since another time: only checks it.
check_finished() {
    say "As chaves já foram criadas e as duas cópias já foram testadas. Vou só conferir; nada vai mudar."
    unlock_release_keychain
    read_official_keys
    [ "$(cat "$state/done")" = "$public_key $certificate" ] ||
        stop "as chaves do chaveiro não são as que foram aprovadas." "não use este chaveiro e avise o líder do Nexo."
    # Only left behind when the last run was stopped at the very end.
    rm -f "$copy" "$state"/usb-* "$state"/manager-*
    show_result
}

# Without the keychain, the copy of keys that were not finished is worth nothing.
clean_up_more() { [ -e "$keychain" ] || rm -f "$unfinished"; }

start release-keys
say "Este script cria as chaves que assinam as versões do Nexo e guarda duas cópias cifradas." \
    "Você vai precisar de um pendrive e do seu gerenciador de senhas. Nada do que é segredo aparece na tela." \
    "Para parar, digite sair ou aperte Control+C. Para continuar depois, rode o mesmo comando."

step 1 "conferir este Mac"
say "Vou baixar a ferramenta de assinatura e conferir o que já existe. Você não precisa digitar nada."
is_synced "$HOME" && stop "sua pasta pessoal está numa pasta sincronizada." "avise o líder do Nexo antes de criar as chaves."
prepare_tools "$root"
mkdir -p "$HOME/Library/Keychains" "$state"
chmod 0700 "$state"
if [ ! -e "$keychain" ] && [ ! -L "$keychain" ]; then
    if [ -e "$copy" ] || [ -e "$state/done" ]; then
        stop "as chaves do Nexo já foram criadas, mas o chaveiro sumiu de $keychain." \
            "não criei outra chave. Procure o chaveiro no Lixo ou no backup do Mac, ou avise o líder do Nexo para restaurar de uma das cópias."
    fi
    # The keychain never got its name, so the keys of this copy were never seen by anyone.
    rm -f "$unfinished"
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
    say "Chaves criadas e guardadas no chaveiro do Nexo, que já está trancado."
else
    [ -f "$keychain" ] && [ ! -L "$keychain" ] || stop "$keychain não é um arquivo comum." "avise o líder do Nexo."
    # The last run stopped right after the keychain got its name.
    if [ -e "$unfinished" ] && [ ! -e "$copy" ] && [ ! -e "$state/done" ]; then mv "$unfinished" "$copy"; fi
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
    step 3 "criar as chaves"
    say "Já feito. As chaves continuam as mesmas."
fi
backup_phrase=${backup_phrase:-}

step 4 "guardar a primeira cópia no pendrive"
if is_marked usb-tested || is_marked usb-copied; then say "Já feito."; else copy_to_drive; fi

step 5 "testar a cópia do pendrive"
if is_marked usb-tested; then say "Já feito. Esta cópia foi aprovada."; else test_drive; fi

step 6 "guardar a segunda cópia no gerenciador de senhas"
if is_marked manager-tested || is_marked manager-sent; then say "Já feito."; else send_to_manager; fi

step 7 "testar a cópia do gerenciador e terminar"
if is_marked manager-tested; then say "Já feito. Esta cópia foi aprovada."; else test_manager; fi
is_marked usb-tested && is_marked manager-tested || stop "falta aprovar uma das cópias." "rode de novo."
mark done "$public_key $certificate"
rm -f "$copy" "$state"/usb-* "$state"/manager-*
say "Apaguei deste Mac o arquivo cifrado de trabalho. As cópias são só as duas que você guardou."
show_result
