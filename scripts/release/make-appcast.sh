#!/bin/bash
# Signs the disk image of a release and writes the signed appcast.xml beside it. It publishes nothing. Only the owner of the
# project runs it, with the keychain made by setup-keys.sh. What goes in the feed is read from the app inside the disk image, and
# both signatures are checked against the public key that this app has, which is what the installed ones will do.
#
# usage: bash scripts/release/make-appcast.sh <Nexo-VERSION-buildBUILD.dmg> <vVERSION> [<short notes, plain text>]
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
. "$here/common.sh"

root=$(cd "$here/../.." && pwd -P)
feed_address=https://github.com/DevBrigante/Nexo/releases/latest/download/appcast.xml
again="confira se este é o DMG que o build-dmg.sh acabou de montar com as chaves de produção. Nada foi assinado."
mount=

[ $# -eq 2 ] || [ $# -eq 3 ] ||
    stop "faltou dizer o DMG e a tag." "rode: bash scripts/release/make-appcast.sh dist/Nexo-1.2.3-build456.dmg v1.2.3 \"O que mudou\""
image=$1 tag=$2 notes=${3:-Nova versão do Nexo.}
[ -f "$image" ] && [ ! -L "$image" ] || stop "não encontrei o DMG $image." "confira o caminho e rode de novo."
image="$(cd "$(dirname "$image")" && pwd -P)/$(basename "$image")"
feed="$(dirname "$image")/appcast.xml"
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || stop "a tag $tag não tem o formato esperado." "use a letra v e a versão, como v1.2.3."
case "$notes" in *[[:cntrl:]]*) stop "as notas têm quebra de linha ou outro caractere invisível." "escreva as notas numa linha só." ;; esac
[ "${#notes}" -le 500 ] || stop "as notas são longas demais." "use até 500 letras."
[ ! -e "$feed" ] && [ ! -L "$feed" ] || stop "já existe um appcast.xml em $(dirname "$image")." "mude esse arquivo de lugar, para não confundir com o novo, e rode de novo."
[ -f "$keychain" ] || stop "o chaveiro do Nexo não está neste Mac." "rode antes: bash scripts/release/setup-keys.sh"

clean_up_more() {
    [ -z "$mount" ] || hdiutil detach "$mount" >/dev/null 2>&1 || hdiutil detach -force "$mount" >/dev/null 2>&1
}

app_value() { plutil -extract "$1" raw -o - "$app/Contents/Info.plist" 2>/dev/null || true; }

start appcast
say "Conferindo o DMG..."
before=$(shasum -a 256 "$image")
mkdir "$work/image"
mount="$work/image"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$image" >/dev/null 2>&1 || {
    mount=
    stop "o DMG não abriu." "monte o DMG de novo com build-dmg.sh. Nada foi assinado."
}
app="$mount/Nexo.app"
[ -d "$app" ] && [ ! -L "$app" ] || stop "o DMG não tem o Nexo.app." "$again"
codesign --verify --strict --deep "$app" >/dev/null 2>&1 || stop "a assinatura do app dentro do DMG não confere." "$again"
if codesign -dv "$app" 2>&1 | grep -q '^Signature=adhoc'; then
    stop "o app dentro do DMG não foi assinado com o certificado do Nexo (é uma montagem de teste)." "$again"
fi
[ "$(app_value CFBundleIdentifier)" = local.nexo.desktop ] && [ "$(app_value NexoChannel)" = production ] ||
    stop "o app dentro do DMG não é o Nexo de produção." "$again"
[ "$(app_value LSMinimumSystemVersion)" = 26.0 ] || stop "o app dentro do DMG pede outra versão do macOS." "$again"
[ "$(app_value SUFeedURL)" = "$feed_address" ] || stop "o app dentro do DMG procura atualizações em outro endereço." "$again"
app_key=$(app_value SUPublicEDKey)
is_seed "$app_key" || stop "o app dentro do DMG não tem a chave pública de atualização." "$again"
version=$(app_value CFBundleShortVersionString)
build=$(app_value CFBundleVersion)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ $build =~ ^[1-9][0-9]*$ ]] || stop "a versão do app dentro do DMG é inválida." "$again"
[ "$tag" = "v$version" ] || stop "a tag é $tag, mas o app dentro do DMG é a versão $version." "use a tag v$version ou monte a versão certa."
name="Nexo-$version-build$build.dmg"
[ "$(basename "$image")" = "$name" ] || stop "o app dentro do DMG é a versão $version (build $build), e o nome do arquivo diz outra coisa." "o nome certo seria $name. $again"
codesign -d --extract-certificates="$work/signer" "$app" >/dev/null 2>&1 && [ -f "${work}/signer0" ] ||
    stop "não consegui ler o certificado do app." "$again"
signer=$(shasum -a 1 "${work}/signer0" | awk '{ print toupper($1) }')
hdiutil detach "$mount" >/dev/null 2>&1 || hdiutil detach -force "$mount" >/dev/null 2>&1 || stop "não consegui fechar o DMG." "feche o que estiver usando o DMG e rode de novo."
mount=

prepare_tools "$root"
say "Nexo $version (build $build). Digite a senha do chaveiro do Nexo para assinar."
unlock_release_keychain
keychain_phrase=
certificate=$(identity_in "$keychain")
read_seed
close_keychain "$keychain"
[ -n "$certificate" ] && is_seed "$seed" || stop "o chaveiro do Nexo está incompleto." "rode: bash scripts/release/setup-keys.sh"
[ "$certificate" = "$signer" ] || stop "o app dentro do DMG foi assinado com outro certificado." "$again"
[ "$(public_key_of "$seed")" = "$app_key" ] || stop "o app dentro do DMG tem a chave pública de outra chave de atualização." "$again"

signature=$(sign "$seed" "$image") && "$work/ed25519" verify "$app_key" "$signature" "$image" 2>/dev/null ||
    stop "a assinatura do DMG não confere." "avise o líder do Nexo. Nada foi gravado."

python3 -I - "$version" "$build" "https://github.com/DevBrigante/Nexo/releases/download/$tag/$name" "$(stat -f %z "$image")" \
    "$signature" "$notes" >"$work/appcast.xml" <<'PY'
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
sign "$seed" "$work/appcast.xml" >/dev/null && "$work/ed25519" verify-feed "$app_key" "$work/appcast.xml" 2>/dev/null &&
    printf '%s\n' "$seed" | "$work/sparkle/bin/sign_update" --verify --ed-key-file - "$work/appcast.xml" >/dev/null 2>&1 ||
    stop "a assinatura do appcast.xml não confere." "avise o líder do Nexo. Nada foi gravado."
seed=
[ "$(shasum -a 256 "$image")" = "$before" ] || stop "o DMG mudou enquanto eu assinava." "$again"

# Never over a file that appeared meanwhile.
cp "$work/appcast.xml" "$feed.new"
chmod 0644 "$feed.new"
ln "$feed.new" "$feed" || { rm -f "$feed.new"; stop "não consegui gravar $feed." "confira a pasta e rode de novo."; }
rm -f "$feed.new"
say "" "PRONTO. Assinei e conferi o DMG e o $feed com a chave que está no app." \
    "Não edite nenhum dos dois: qualquer mudança invalida a assinatura. Nada foi publicado."
