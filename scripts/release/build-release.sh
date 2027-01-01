#!/bin/bash
# Builds a release of Nexo, from the commit of main to the three files that go in it: the disk image, its SHA-256 and the signed
# appcast.xml. Only the owner of the project runs it, with the keychain made by setup-keys.sh. It publishes nothing, makes no tag
# and pushes nothing.
#
# usage: bash scripts/release/build-release.sh <vVERSION> [<short notes, plain text>]
#
# The public key that goes in the app is not an option nor a file of the repository: it is computed from the private one, in the
# keychain, and has to be the one that setup-keys.sh wrote down when a copy was restored. So an app never goes out with a
# key that does not sign its updates, or that has no tested copy.
#
# The address that takes the feedback of the app is the one that deploy-feedback.sh saved, or NEXO_FEEDBACK_URL when it is set.
# Without a valid one there is no release, so that the app never goes out with a feedback that cannot be sent.
#
# Everything is compiled and assembled in a private copy of that commit, which starts with nothing compiled, and with none of the
# variables of the person. So nothing that is only in this folder gets into a release: what is in dist/ and .build/, or what Git
# ignores.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
. "$here/common.sh"

root=$(cd "$here/../.." && pwd -P)
repository=https://github.com/DevBrigante/Nexo
job=

step() { printf '\n== Passo %s de 6: %s\n' "$1" "$2"; }

# compilers [<pid>...]: the programs that the job started in other groups, as swift does with each compiler, and whatever those
# started. The ones already found are given again, because nothing ties them to the job when the one that started them ends.
compilers() {
    ps -axo pid=,ppid=,pgid= | awk -v job="$job" -v known="$*" '
        { parent[$1] = $2; if ($3 == job) of_job[$1] = 1 }
        END {
            count = split(known, found, " ")
            for (one = 1; one <= count; one++) if (found[one] in parent) born[found[one]] = 1
            do {
                more = 0
                for (one in parent) if (!(one in of_job) && !(one in born) && (parent[one] in of_job || parent[one] in born)) more = born[one] = 1
            } while (more)
            for (one in born) print one
        }' | sort -n
}

# The programs of a job are in a group of their own, so that all of them end together. The compilers would go on, and make the folder
# again after it is erased. While they are looked for, everything is paused, so that nothing new starts.
stop_job() {
    local attempt found others=
    [ -n "$job" ] || return 0
    kill -STOP -- "-$job" 2>/dev/null || true
    for ((attempt = 0; attempt < 50; attempt++)); do
        found=$(compilers $others) || true
        [ "$found" != "$others" ] || break
        others=$found
        [ -z "$others" ] || kill -STOP $others 2>/dev/null || true
    done
    [ -z "$others" ] || kill -KILL $others 2>/dev/null || true
    kill -TERM -- "-$job" 2>/dev/null || true
    kill -CONT -- "-$job" 2>/dev/null || true
    for ((attempt = 0; attempt < 50; attempt++)); do
        kill -0 -- "-$job" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL -- "-$job" 2>/dev/null || true
    job=
}

# run_job <what it is, for the person> <minutes> <command>...: with `wait`, a signal acts at once instead of after minutes. The Mac
# does not sleep meanwhile, which would lock the keychain. What it prints only shows when it fails. Past the minutes, all of it is
# ended: a program that signs with a keychain that locked itself waits for its password, in a window, for as long as nobody answers.
run_job() {
    local what=$1 minutes=$2 status=0
    shift 2
    set -m
    # The lock (9) stays with the shell of this group, which lasts as long as the command, and does not go to the command: the tools
    # of Xcode leave a program running (ibtoold), and it would keep the lock from the next run. Not a function here: to close 9 for
    # one, bash 3.2 keeps a copy of it that goes to the programs.
    { perl -e "$within" "$((minutes * 60))" caffeinate -i "$@" 9>&-; } </dev/null >"$work/output" 2>&1 &
    job=$!
    set +m
    wait "$job" || status=$?
    [ "$status" -eq 0 ] || stop_job
    job=
    [ "$status" -eq 0 ] && return 0
    [ "$status" -ne 142 ] || stop "$what passou de $minutes minutos e eu parei." "se apareceu uma janela pedindo uma senha, clique em Cancelar, sem digitar nada. Depois rode de novo. Se repetir, avise o líder do Nexo. Nada foi publicado."
    printf '\n---- fim do que o comando disse:\n' >&2
    tail -n 25 "$work/output" >&2
    stop "$what não deu certo." "mande as linhas acima para o líder do Nexo. Nada foi publicado."
}

clean_up_more() {
    stop_job
    close_scanned_images
}

git_here() { git -C "$root" "$@"; }

# Exactly the commit of main that is on GitHub, and nothing else: a file that Git does not know could be compiled too.
check_tree() {
    local changes
    [ "$(git_here symbolic-ref --quiet --short HEAD)" = main ] || stop "esta pasta não está na branch main." "rode: git switch main"
    changes=$(git_here status --porcelain --untracked-files=all) || stop "o Git não funcionou nesta pasta." "avise o líder do Nexo."
    [ -z "$changes" ] || stop "a pasta tem mudanças ou arquivos que não estão na main:
$changes" "guarde ou tire essas mudanças e rode de novo. Não mexi em nenhuma."
    # Git can be told not to look at a file, and then says nothing when it changes: a small letter or an S here.
    changes=$(git_here ls-files -v) || stop "o Git não funcionou nesta pasta." "avise o líder do Nexo."
    changes=$(printf '%s\n' "$changes" | grep '^[a-zS]' | cut -c 3-) || true
    [ -z "$changes" ] || stop "o Git está ignorando mudanças nestes arquivos:
$changes" "avise o líder do Nexo. O comando que desfaz isso é: git update-index --no-assume-unchanged --no-skip-worktree <arquivo>"
}

app_value() { plutil -extract "$1" raw -o - "$app/Contents/Info.plist" 2>/dev/null || true; }

# The same rule as in info-plist.sh, so that a bad address stops here and not only when the app is assembled.
is_feedback_url() {
    [ "${#1}" -le 2048 ] && [[ $1 =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]\<\&\"\'\>#]*)?$ ]]
}

start build-release
source="$work/source"
[ $# -eq 1 ] || [ $# -eq 2 ] || stop "faltou dizer a tag da versão." "rode: bash scripts/release/build-release.sh v1.2.3 \"O que mudou\""
tag=$1 notes=${2:-Nova versão do Nexo.}
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || stop "a tag $tag não tem o formato esperado." "use a letra v e a versão, como v1.2.3."
version=${tag#v}
case "$notes" in *[[:cntrl:]]*) stop "as notas têm quebra de linha ou outro caractere invisível." "escreva as notas numa linha só." ;; esac
[ "${#notes}" -le 500 ] || stop "as notas são longas demais." "use até 500 letras."
output="$root/dist/release-$tag"
# A signal ends the job first: with the keychain locked, codesign would open a window to ask for its password.
trap 'stop_job; exit 130' INT
trap 'stop_job; exit 143' TERM
trap 'stop_job; exit 129' HUP
# The folder of `work` is private. What goes in the disk image has to be readable by everyone.
umask 022
# The only variable of the person that counts, kept before all of them are unset.
given_feedback_url=${NEXO_FEEDBACK_URL:-}
unset ${!GIT_@} ${!NEXO_@}
# A commit that `git replace` changed keeps its hash.
export GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1

say "Este script monta e assina a versão $tag do Nexo. Ele não publica nada, não cria tag e não envia nada." \
    "Você digita uma senha só. Para parar, aperte Control+C: tudo volta a ser como era."

step 1 "conferir a versão e o código"
check_tree
commit=$(git_here rev-parse HEAD)
# Asked to GitHub itself, from outside this folder and with no configuration, which could send Git to another place.
published=$(cd "$work" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
    git ls-remote "$repository" refs/heads/main "refs/tags/$tag" 2>/dev/null) ||
    stop "não consegui falar com o GitHub." "confira a internet e rode de novo."
same "$commit" "$(printf '%s\n' "$published" | awk '$2 == "refs/heads/main" { print $1 }')" ||
    stop "a sua main não é igual à do GitHub." "rode: git pull --ff-only. Se não funcionar, avise o líder do Nexo."
source_version=$(plutil -extract CFBundleShortVersionString raw -o - "$root/scripts/Info.plist") || source_version=
same "$source_version" "$version" ||
    stop "a tag é $tag, mas o código é da versão $source_version." "use a tag v$source_version, ou mude a versão do código antes."
if git_here rev-parse --verify --quiet "refs/tags/$tag" >/dev/null; then
    stop "a tag $tag já existe neste Mac." "cada versão usa uma tag nova. Avise o líder do Nexo."
fi
case "$published" in
    *"refs/tags/$tag"*) stop "a tag $tag já existe no GitHub." "cada versão usa uma tag nova. Avise o líder do Nexo." ;;
esac
! exists "$output" || stop "já existe a pasta $output." "se ela é de uma tentativa antiga, mude de lugar e rode de novo. Não mexi nela."
build=$(bash "$root/scripts/build-number.sh") || stop "não consegui calcular o número da montagem." "avise o líder do Nexo."
# build-number.sh counts from what this folder last knew of the main of GitHub.
same "$build" "$(git_here rev-list --count "$commit" --)" ||
    stop "esta pasta ainda não sabe qual é a main do GitHub." "rode: git pull --ff-only. Se não funcionar, avise o líder do Nexo."
[ -f "$keychain" ] || stop "o chaveiro do Nexo não está neste Mac." "rode antes: bash scripts/release/setup-keys.sh"
[ -f "$state/done" ] || stop "as chaves ainda não têm uma cópia testada." "termine antes: bash scripts/release/setup-keys.sh"
configure="rode antes: bash scripts/release/deploy-feedback.sh <dono/repositorio>"
feedback_url=$given_feedback_url
saved="$state/feedback-url"
if [ -z "$feedback_url" ] && exists "$saved"; then
    # Only the file as deploy-feedback.sh leaves it: a plain one, of this person, that no one else can read or write.
    [ -f "$saved" ] && [ ! -L "$saved" ] && [ -O "$saved" ] && [ "$(stat -f %Lp "$saved")" = 600 ] ||
        stop "o arquivo $saved não é como o deploy-feedback.sh deixa." "apague esse arquivo e $configure"
    feedback_url=$(cat "$saved")
fi
[ -n "$feedback_url" ] || stop "o endereço que recebe o feedback não está configurado." "$configure"
is_feedback_url "$feedback_url" ||
    stop "o endereço que recebe o feedback não é um endereço HTTPS válido." \
        "se você definiu NEXO_FEEDBACK_URL, corrija ou rode: unset NEXO_FEEDBACK_URL. Se não, $configure"
prepare_tools "$root"
say "Nexo $version (build $build), do commit ${commit:0:12}, igual ao do GitHub."

step 2 "conferir as chaves"
unlock_release_keychain
certificate=$(identity_in "$keychain")
read_seed
close_keychain "$keychain"
[ -n "$certificate" ] || stop "o certificado do Nexo não está no chaveiro." "não crie outro. Avise o líder do Nexo."
is_key "$seed" || stop "a chave de atualização não está no chaveiro." "não crie outra. Avise o líder do Nexo."
public_key=$(public_key_of "$seed") && is_key "$public_key" || stop "não consegui ler a chave pública." "avise o líder do Nexo."
seed=
are_approved || stop "as chaves do chaveiro não são as que tiveram uma cópia testada." "não use este chaveiro e avise o líder do Nexo."
say "As chaves são as que tiveram uma cópia testada. O chaveiro está trancado até a hora de assinar."

step 3 "compilar"
say "Leva alguns minutos e você não precisa digitar nada."
mkdir "$source"
git_here archive --format=tar "$commit" | tar -xf - -C "$source" || stop "não consegui copiar o código." "veja se há espaço no disco e rode de novo."
# The attributes of the person can leave files out or change them. So the copy is read again, by a repository that has none.
tree_of_copy=$(
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_ATTR_NOSYSTEM=1
    git init --quiet --bare --template= "$work/check" &&
        cd "$source" && find . \( -type f -o -type l \) -print0 |
        git --git-dir="$work/check" --work-tree=. -c core.attributesFile=/dev/null update-index --add -z --stdin >/dev/null 2>&1 &&
        git --git-dir="$work/check" write-tree
) || tree_of_copy=
same "$tree_of_copy" "$(git_here rev-parse "$commit^{tree}")" ||
    stop "a cópia do código não é igual à do commit." "avise o líder do Nexo. Nada foi publicado."
# Only for build-number.sh, which counts the commits of the real repository.
printf 'gitdir: %s\n' "$(git_here rev-parse --absolute-git-dir)" >"$source/.git"
clean=(env -i HOME="$HOME" USER="$(id -un)" PATH="$PATH" LC_ALL=C TMPDIR="$work" GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1
    NEXO_DIST_DIR="$work/dist" NEXO_SPARKLE_DIR="$work/sparkle")
run_job "a compilação" 60 "${clean[@]}" NEXO_COMPILE_ONLY=yes bash "$source/scripts/build-app.sh" production

step 4 "montar e assinar o app"
say "O chaveiro do Nexo fica aberto e na lista de chaveiros do macOS só durante esta parte."
open_keychain "$keychain" "$keychain_phrase" || stop "o chaveiro do Nexo não abriu." "rode de novo."
# Measured on macOS 26: outside the list, codesign says "no identity found", even with --keychain and the SHA-1 of the certificate.
borrow_search_list "$keychain" || stop "não consegui pôr o chaveiro do Nexo na lista de chaveiros do macOS." "rode de novo."
is_open "$keychain" || stop "o chaveiro do Nexo trancou antes da hora." "rode de novo."
run_job "a montagem do app" 5 "${clean[@]}" NEXO_SIGN_IDENTITY="$certificate" NEXO_SIGN_KEYCHAIN="$keychain" \
    NEXO_UPDATE_PUBLIC_KEY="$public_key" NEXO_UPDATE_FEED_URL="$feed_address" NEXO_FEEDBACK_URL="$feedback_url" \
    bash "$source/scripts/build-app.sh" production
close_keychain "$keychain"
give_search_list_back || stop "a lista de chaveiros do macOS não voltou a ser como era." "rode de novo, que o script conserta."
same "$(git_here rev-parse HEAD)" "$commit" || stop "a pasta mudou de commit durante a montagem." "rode de novo sem mexer na pasta."

app="$work/dist/Nexo.app"
wrong="avise o líder do Nexo. Nada foi publicado."
codesign --verify --strict --deep "$app" >/dev/null 2>&1 || stop "a assinatura do app não confere." "$wrong"
for one in "$app" "$app/Contents/MacOS/"* "$app/Contents/Helpers/NexoUpdater.app"; do
    signer=$(signer_of "$one") || stop "$(basename "$one") ficou sem a assinatura do certificado do Nexo." "$wrong"
    same "$signer" "$certificate" || stop "$(basename "$one") foi assinado com outro certificado." "$wrong"
done
[ "$(app_value CFBundleIdentifier)" = local.nexo.desktop ] && [ "$(app_value NexoChannel)" = production ] &&
    [ "$(app_value CFBundleShortVersionString)" = "$version" ] && [ "$(app_value CFBundleVersion)" = "$build" ] &&
    [ "$(app_value SUPublicEDKey)" = "$public_key" ] && [ "$(app_value SUFeedURL)" = "$feed_address" ] &&
    [ "$(app_value NexoFeedbackURL)" = "$feedback_url" ] ||
    stop "o app montado não é o que eu pedi." "$wrong"
# scan-dmg.py finds the folder of a person in the app, and this one is not in it.
! grep -rqF "${work##*/}" "$app" || stop "o app guardou o caminho da pasta temporária." "$wrong"
say "App montado e assinado com o certificado do Nexo. Chaveiro trancado e lista de chaveiros como era."

step 5 "montar o DMG e assinar a atualização"
name="Nexo-$version-build$build.dmg"
mkdir "$work/release"
run_job "a montagem do DMG" 10 "${clean[@]}" bash "$source/scripts/build-dmg.sh" "$app" "$work/release/$name"
# The phrase goes by a pipe, so it does not have to be typed again.
bash "$source/scripts/release/make-appcast.sh" --phrase-on-7 "$work/release/$name" "$tag" "$notes" 7< <(printf '%s\n' "$keychain_phrase") || {
    has_explained=yes
    exit 1
}
keychain_phrase=
(cd "$work/release" && shasum -a 256 -c "$name.sha256" >/dev/null 2>&1) && [ -f "$work/release/appcast.xml" ] ||
    stop "os arquivos da versão não ficaram completos." "$wrong"
mkdir -p "$root/dist"
! exists "$output" || stop "apareceu uma pasta $output enquanto eu trabalhava." "mude essa pasta de lugar e rode de novo."
mv "$work/release" "$output" || stop "não consegui guardar a versão em $output." "veja se há espaço no disco e rode de novo."
# With a folder of that name there, `mv` puts it inside.
[ -f "$output/$name" ] && [ -f "$output/$name.sha256" ] && [ -f "$output/appcast.xml" ] ||
    stop "apareceu uma pasta $output enquanto eu guardava a versão." "mude essa pasta de lugar e rode de novo."
say "DMG varrido e assinado. As duas assinaturas conferem com a chave que está no app."

step 6 "conferir antes de publicar"
say "Os três arquivos estão em $output:" "  $name" "  $name.sha256" "  appcast.xml" "" \
    "SHA-256 do DMG: $(digest "$output/$name")" "Commit: $commit" "" \
    "Confira antes de publicar:" \
    "  1. Abra o DMG, arraste o Nexo para uma pasta de teste e abra o app." \
    "  2. Em Sobre o Nexo, a versão é $version e o build é $build." \
    "  3. Atualize uma versão anterior para esta." \
    "  4. As notas são estas: $notes" "" \
    "PRONTO. Nada foi publicado, e nenhuma tag foi criada." \
    "Próximo passo: avise o líder do Nexo. Quando você der o ok, a versão vira um rascunho no GitHub com a tag $tag e os três" \
    "arquivos juntos. Não mude o nome nem o conteúdo de nenhum deles."
