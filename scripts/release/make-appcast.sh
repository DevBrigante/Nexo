#!/bin/bash
# Signs the disk image of a release and writes the signed appcast.xml beside it. It publishes nothing. Only the owner of the
# project runs it, with the keychain made by setup-keys.sh. What goes in the feed is read from the app inside the disk image, and
# both signatures are checked against the public key that this app has, which is what the installed ones will do. Everything is
# checked and signed in a private copy of the disk image, and in the end the original has to be the same.
#
# usage: bash scripts/release/make-appcast.sh <Nexo-VERSION-buildBUILD.dmg> <vVERSION> [<short notes, plain text>]
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
. "$here/common.sh"

root=$(cd "$here/../.." && pwd -P)
again="confira se este é o DMG que o build-dmg.sh acabou de montar com as chaves de produção. Nada foi gravado."
mount=
new_feed=

# build-release.sh, which already has the lock and the phrase, sends the phrase through this pipe. Nothing else gets to read it.
if [ "${1:-}" = --phrase-on-7 ]; then
    shift
    handed=yes
    IFS= read -r keychain_phrase <&7 || stop "a senha não chegou." "rode o build-release.sh de novo."
    exec 7<&-
fi

clean_up_more() {
    close_scanned_images
    if [ -n "$mount" ]; then
        hdiutil detach "$mount" >/dev/null 2>&1 || hdiutil detach -force "$mount" >/dev/null 2>&1 ||
            problems+=("o DMG continua aberto. Rode: hdiutil detach -force \"$mount\"")
    fi
    if [ -n "$new_feed" ]; then
        # The feed only stays when everything was checked, up to the end.
        [ ! "$new_feed" -ef "$feed" ] || rm -f "${feed:?}" || problems+=("não use este arquivo. Rode: rm \"$feed\"")
        rm -f "${new_feed:?}" || problems+=("sobrou um arquivo temporário. Rode: rm \"$new_feed\"")
    fi
}

app_value() { plutil -extract "$1" raw -o - "$app/Contents/Info.plist" 2>/dev/null || true; }

image=$(absolute "${1:-}")
start appcast
[ $# -eq 2 ] || [ $# -eq 3 ] ||
    stop "faltou dizer o DMG e a tag." "rode: bash scripts/release/make-appcast.sh dist/Nexo-1.2.3-build456.dmg v1.2.3 \"O que mudou\""
tag=$2 notes=${3:-Nova versão do Nexo.}
[ -f "$image" ] && [ ! -L "$image" ] || stop "não encontrei o DMG $image." "confira o caminho e rode de novo."
folder=$(cd "$(dirname "$image")" && pwd -P)
image="$folder/$(basename "$image")"
feed="$folder/appcast.xml"
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || stop "a tag $tag não tem o formato esperado." "use a letra v e a versão, como v1.2.3."
case "$notes" in *[[:cntrl:]]*) stop "as notas têm quebra de linha ou outro caractere invisível." "escreva as notas numa linha só." ;; esac
[ "${#notes}" -le 500 ] || stop "as notas são longas demais." "use até 500 letras."
# The feed while it is being written. Only a run that was cut leaves it, and only one runs at a time.
unfinished="$folder/.appcast.xml.new"
rm -f "$unfinished" || stop "não consegui gravar em $folder." "confira a pasta e rode de novo."
! exists "$feed" || stop "já existe um appcast.xml em $folder." "mude esse arquivo de lugar, para não confundir com o novo, e rode de novo."
[ -f "$keychain" ] || stop "o chaveiro do Nexo não está neste Mac." "rode antes: bash scripts/release/setup-keys.sh"

say "Conferindo o DMG..."
private="$work/private.dmg"
cp "$image" "$private" || stop "não consegui ler o DMG." "$again"
mkdir "$work/image"
mount="$work/image"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$private" >/dev/null 2>&1 || {
    mount=
    stop "o DMG não abriu." "monte o DMG de novo com build-dmg.sh. Nada foi gravado."
}
app="$mount/Nexo.app"
[ -d "$app" ] && [ ! -L "$app" ] || stop "o DMG não tem o Nexo.app." "$again"
codesign --verify --strict --deep "$app" >/dev/null 2>&1 || stop "a assinatura do app dentro do DMG não confere." "$again"
signer=$(signer_of "$app") ||
    stop "o app dentro do DMG não foi assinado com o certificado do Nexo (é uma montagem de teste)." "$again"
[ "$(app_value CFBundleIdentifier)" = local.nexo.desktop ] && [ "$(app_value NexoChannel)" = production ] ||
    stop "o app dentro do DMG não é o Nexo de produção." "$again"
[ "$(app_value LSMinimumSystemVersion)" = 26.0 ] || stop "o app dentro do DMG pede outra versão do macOS." "$again"
[ "$(app_value SUFeedURL)" = "$feed_address" ] || stop "o app dentro do DMG procura atualizações em outro endereço." "$again"
app_key=$(app_value SUPublicEDKey)
is_key "$app_key" || stop "o app dentro do DMG não tem a chave pública de atualização." "$again"
version=$(app_value CFBundleShortVersionString)
build=$(app_value CFBundleVersion)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ $build =~ ^[1-9][0-9]*$ ]] || stop "a versão do app dentro do DMG é inválida." "$again"
[ "$tag" = "v$version" ] || stop "a tag é $tag, mas o app dentro do DMG é a versão $version." "use a tag v$version ou monte a versão certa."
name="Nexo-$version-build$build.dmg"
[ "$(basename "$image")" = "$name" ] || stop "o app dentro do DMG é a versão $version (build $build), e o nome do arquivo diz outra coisa." "o nome certo seria $name. $again"
hdiutil detach "$mount" >/dev/null 2>&1 || hdiutil detach -force "$mount" >/dev/null 2>&1 || stop "não consegui fechar o DMG." "feche o que estiver usando o DMG e rode de novo."
mount=
TMPDIR="$work" python3 "$root/scripts/scan-dmg.py" "$private" >/dev/null 2>"$work/scan" || {
    cat "$work/scan" >&2
    stop "o DMG tem alguma coisa que não deveria estar nele." "$again"
}

prepare_tools "$root"
if [ "$handed" = no ]; then
    say "Nexo $version (build $build). Digite a senha do chaveiro do Nexo para assinar."
    unlock_release_keychain
else
    open_keychain "$keychain" "$keychain_phrase" || stop "o chaveiro do Nexo não abriu para assinar o DMG." "rode de novo."
fi
keychain_phrase=
certificate=$(identity_in "$keychain")
read_seed
close_keychain "$keychain"
[ -n "$certificate" ] && is_key "$seed" || stop "o chaveiro do Nexo está incompleto." "rode: bash scripts/release/setup-keys.sh"
same "$certificate" "$signer" || stop "o app dentro do DMG foi assinado com outro certificado." "$again"
public_key=$(public_key_of "$seed") || public_key=
are_approved || stop "as chaves do chaveiro do Nexo ainda não têm uma cópia testada." "termine antes: bash scripts/release/setup-keys.sh"
same "$public_key" "$app_key" || stop "o app dentro do DMG tem a chave pública de outra chave de atualização." "$again"

signature=$(sign "$seed" "$private") && "$work/helper" verify "$app_key" "$signature" "$private" 2>/dev/null ||
    stop "a assinatura do DMG não confere." "avise o líder do Nexo. Nada foi gravado."
length=$(stat -f %z "$private")

python3 -I - "$version" "$build" "https://github.com/DevBrigante/Nexo/releases/download/$tag/$name" "$length" "$signature" \
    "$notes" >"$work/appcast.xml" <<'PY'
import os
import sys
from xml.sax.saxutils import escape, quoteattr

version, build, address, length, signature, notes = (os.fsencode(word).decode("utf-8") for word in sys.argv[1:])
sys.stdout.buffer.write(("""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel>
<title>Nexo</title>
<sparkle:bundleIdentifier>local.nexo.desktop</sparkle:bundleIdentifier>
<item>
<title>%s</title>
<sparkle:version>%s</sparkle:version>
<sparkle:shortVersionString>%s</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
<description sparkle:format="plain-text">%s</description>
<enclosure url=%s length="%d" type="application/octet-stream" sparkle:edSignature=%s/>
</item>
</channel>
</rss>
""" % (escape(version), escape(build), escape(version), escape(notes), quoteattr(address), int(length),
       quoteattr(signature))).encode("utf-8"))
PY
sign "$seed" "$work/appcast.xml" >/dev/null && "$work/helper" verify-feed "$app_key" "$work/appcast.xml" 2>/dev/null &&
    printf '%s\n' "$seed" | "$work/sparkle/bin/sign_update" --verify --ed-key-file - "$work/appcast.xml" >/dev/null 2>&1 ||
    stop "a assinatura do appcast.xml não confere." "avise o líder do Nexo. Nada foi gravado."
seed=

# A file of its own first, and then a name that `link` only gives when nothing has it.
new_feed=$unfinished
cp "$work/appcast.xml" "$new_feed" && chmod 0644 "$new_feed" && cmp -s "$work/appcast.xml" "$new_feed" ||
    stop "não consegui gravar em $folder." "confira a pasta e rode de novo."
# The last thing before the feed exists: until here, another program could have changed the disk image that the person has.
[ ! -L "$image" ] && cmp -s "$image" "$private" || stop "o DMG mudou enquanto eu assinava. Não deixei nenhum appcast.xml." "$again"
link "$new_feed" "$feed" 2>/dev/null || stop "não consegui gravar $feed." "se apareceu um arquivo com esse nome, mude de lugar e rode de novo."
rm -f "${new_feed:?}"
new_feed=
[ "$handed" = yes ] || say "" "PRONTO. Assinei e conferi o DMG e o $feed com a chave que está no app." \
    "Não edite nenhum dos dois: qualquer mudança invalida a assinatura. Nada foi publicado."
