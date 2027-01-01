#!/bin/bash
# Deploys the Worker that receives the feedback of Nexo, from the Mac of the owner, and keeps its public address for
# build-release.sh. It may run again at any time: it reuses what exists, and it is also how the token of GitHub is renewed.
#
# usage: bash scripts/release/deploy-feedback.sh <owner/repository>
#
# The token of GitHub is typed once, without echo. It is only in a variable of this shell, which is never exported, and goes to
# wrangler through a pipe made by `printf`, which is part of bash: never an argument, an environment variable or a file. What
# `wrangler secret put` says is not repeated, because it may have the secret in it.
#
# It does not source common.sh, which is only for macOS and replaces PATH, where node and wrangler are. Works with bash 3.2.
set +x +a
set -euo pipefail
export LC_ALL=C
umask 077
ulimit -c 0
# One that came exported from the shell of the person would stay exported.
unset github_phrase salt

usage="bash scripts/release/deploy-feedback.sh <dono/repositorio>"
state="$HOME/Library/Application Support/Nexo Release Setup"
# build-release.sh reads it from here.
saved="$state/feedback-url"
namespace=feedback-rate-limit

say() { printf '%s\n' "$@"; }

# stop <what happened> <what to do>
stop() {
    printf '\nPAREI: %s\n' "$1" >&2
    printf 'O que fazer: %s\n' "$2" >&2
    exit 1
}

work=
draft=
terminal_settings=
session_active=no
login_completed=no

dir_has_entries() {
    [ -d "$1" ] || return 1
    [ -n "$(ls -A "$1" 2>/dev/null)" ]
}

no_wrangler_config() {
    ! dir_has_entries "$work/xdg/.wrangler/config" \
        && ! dir_has_entries "$HOME/Library/Preferences/.wrangler/config" \
        && ! dir_has_entries "$HOME/.config/.wrangler/config" \
        && [ ! -e "$HOME/.wrangler" ] \
        && [ ! -L "$HOME/.wrangler" ]
}

# Ends the Cloudflare session and confirms no Wrangler config file remains on this Mac.
end_cloudflare_session() {
    [ "$session_active" = yes ] && [ -n "$work" ] || return 0
    local logout_ok=no
    # Redirect inside a subshell so an interrupt here cannot leave clean_up writing to /dev/null.
    if ( run_wrangler logout </dev/null >/dev/null 2>&1 ); then
        logout_ok=yes
    fi
    if [ "$logout_ok" = yes ] && ! logged_in && no_wrangler_config; then
        session_active=no
        say "Sessão da Cloudflare encerrada neste Mac."
        return 0
    fi
    if [ "$login_completed" = no ] && ! logged_in && no_wrangler_config; then
        session_active=no
        say "Nenhuma sessão da Cloudflare ficou aberta neste Mac."
        return 0
    fi
    session_active=no
    printf '\nATENÇÃO: não consegui confirmar o encerramento da sessão da Cloudflare.\n' >&2
    printf 'O que fazer: no painel da Cloudflare (https://dash.cloudflare.com), abra My Profile > Access Management > Connected Applications e revogue o acesso do Wrangler.\n' >&2
    return 1
}

clean_up() {
    local status=$?
    trap - EXIT
    trap '' INT TERM HUP
    unset github_phrase salt
    [ -z "$terminal_settings" ] || stty "$terminal_settings" 2>/dev/null || true
    end_cloudflare_session || true
    [ -z "$draft" ] || rm -f "$draft"
    [ -z "$work" ] || rm -rf "$work" || printf '\nATENÇÃO: não consegui apagar a pasta temporária %s\n' "$work" >&2
    exit "$status"
}
trap clean_up EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

[ $# -eq 1 ] || stop "faltou dizer o repositório que recebe os feedbacks." "rode: $usage"
repository=$1
# The owner as the Worker accepts it, and a name that is not a folder.
[[ $repository =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] && [[ ! $repository =~ /\.\.?$ ]] ||
    stop "isso não é o nome de um repositório." "use o formato dono/nome, sem espaços: $usage"

for tool in node openssl curl; do
    command -v "$tool" >/dev/null 2>&1 ||
        stop "não achei o programa $tool." "instale o que falta (o node vem de https://nodejs.org, versão 22 ou mais nova) e rode de novo."
done
if found=$(command -v wrangler); then
    case "$found" in /*) ;; *) found="$PWD/$found" ;; esac
    wrangler=("$found")
elif found=$(command -v npx); then
    case "$found" in /*) ;; *) found="$PWD/$found" ;; esac
    wrangler=("$found" --yes wrangler@4)
else
    stop "não achei o wrangler nem o npx." "instale o Node 22 ou mais novo, de https://nodejs.org, e rode de novo."
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
template="$root/workers/feedback/wrangler.toml"
entry="$root/workers/feedback/src/index.js"
[ -f "$template" ] && [ -f "$entry" ] ||
    stop "não achei o código do Worker nesta pasta." "rode: git pull --ff-only. Se não funcionar, avise o líder do Nexo."

# Refuse to proceed if a pre-existing Wrangler directory or session would bypass or outlive isolation.
if [ -e "$HOME/.wrangler" ] || [ -L "$HOME/.wrangler" ]; then
    stop "a pasta antiga ~/.wrangler existe e impede o login isolado." \
        "rode npx --yes wrangler@4 logout, remova ~/.wrangler se não precisar dela e rode este script de novo."
fi
if dir_has_entries "$HOME/Library/Preferences/.wrangler/config" || dir_has_entries "$HOME/.config/.wrangler/config"; then
    stop "há uma sessão da Cloudflare já guardada neste Mac." \
        "rode npx --yes wrangler@4 logout para encerrar a sessão antiga e depois rode este script de novo."
fi

mkdir -p "$state"
[ -d "$state" ] && [ ! -L "$state" ] && [ -O "$state" ] || stop "$state não é uma pasta comum sua." "avise o líder do Nexo."
chmod 0700 "$state"
[ ! -d "$saved" ] || stop "$saved é uma pasta." "avise o líder do Nexo."

work=$(mktemp -d "${TMPDIR:-/tmp}/nexo-deploy-feedback.XXXXXX") && work=$(cd "$work" && pwd -P) ||
    stop "não consegui criar uma pasta temporária." "veja se há espaço no disco e rode de novo."
chmod 0700 "$work"
mkdir -p "$work/xdg" && chmod 0700 "$work/xdg"

# Nothing that would write what is sent in a log, and what wrangler keeps goes away with our folder.
unset WRANGLER_LOG WRANGLER_OUTPUT_FILE_DIRECTORY WRANGLER_OUTPUT_FILE_PATH CLOUDFLARE_ENV NODE_DEBUG \
    CLOUDFLARE_API_TOKEN CLOUDFLARE_API_KEY CLOUDFLARE_EMAIL CLOUDFLARE_AUTH_USE_KEYRING \
    CF_API_TOKEN CF_API_KEY CF_EMAIL
export XDG_CONFIG_HOME="$work/xdg"
export CLOUDFLARE_AUTH_USE_KEYRING=false
export WRANGLER_SEND_METRICS=false WRANGLER_SEND_ERROR_REPORTS=false WRANGLER_LOG_SANITIZE=true
export WRANGLER_LOG_PATH="$work/logs" WRANGLER_CACHE_DIR="$work/cache"

# It reads .env and settings of the folder it runs in, so it runs in ours.
run_wrangler() { (cd "$work" && "${wrangler[@]}" "$@"); }

# `whoami` ends well also without a login, and then says so.
logged_in() {
    local answer
    answer=$(run_wrangler whoami </dev/null 2>&1) || return 1
    case "$answer" in *"not authenticated"* | *"Not authenticated"*) return 1 ;; esac
}

say "" "== 1 de 4: entrar na Cloudflare"
if logged_in; then
    session_active=yes
    login_completed=yes
else
    session_active=yes
    say "O navegador vai abrir para você entrar na sua conta da Cloudflare."
    run_wrangler login && logged_in ||
        stop "o login na Cloudflare não terminou." "confira a internet e se o Node é 22 ou mais novo (node --version). Depois rode de novo."
    login_completed=yes
fi
say "Login feito."

# namespace_id: the id of the namespace of the limits, or nothing when there is none. Fails when there is no list to read.
namespace_id() {
    run_wrangler kv namespace list </dev/null >"$work/namespaces" || return 1
    node -e '
        const text = require("fs").readFileSync(process.argv[1], "utf8");
        const start = text.search(/^\[(?:\s*[\]{}]|\s*$)/m);
        const end = text.lastIndexOf("]");
        if (start < 0 || end < start) process.exit(1);
        const list = JSON.parse(text.slice(start, end + 1));
        if (!Array.isArray(list)) process.exit(1);
        const found = list.find((one) => one && one.title === process.argv[2]);
        if (found && !/^[0-9a-f]{32}$/.test(found.id)) process.exit(1);
        if (found) console.log(found.id);
    ' "$work/namespaces" "$namespace" 2>/dev/null
}

say "" "== 2 de 4: limite de envios (KV $namespace)"
account_hint="veja a mensagem acima e rode de novo. Se ela falar em mais de uma conta, rode antes: export CLOUDFLARE_ACCOUNT_ID=<id da conta que você quer>"
kv_id=$(namespace_id) || stop "não consegui ler a lista de namespaces KV." "$account_hint"
if [ -z "$kv_id" ]; then
    run_wrangler kv namespace create "$namespace" </dev/null || stop "não consegui criar o namespace KV." "$account_hint"
    kv_id=$(namespace_id) && [ -n "$kv_id" ] || stop "criei o namespace KV, mas não achei o id dele." "rode de novo."
else
    say "Já existe. Vou usar o mesmo."
fi

# A copy of the configuration with the namespace in it. The one of the repository is not touched.
config="$work/wrangler.toml"
node -e '
    const fs = require("fs");
    const [from, to, main, id] = process.argv.slice(1);
    const text = fs.readFileSync(from, "utf8");
    if (!/^main = .*$/m.test(text) || /^\[\[kv_namespaces\]\]/m.test(text)) process.exit(1);
    const kv = `[[kv_namespaces]]\nbinding = "RATE_LIMIT_KV"\nid = ${JSON.stringify(id)}\n`;
    fs.writeFileSync(to, `${text.replace(/^main = .*$/m, () => `main = ${JSON.stringify(main)}`).trimEnd()}\n\n${kv}`);
' "$template" "$config" "$entry" "$kv_id" || stop "o wrangler.toml do Worker não é como eu esperava." "avise o líder do Nexo."

say "" "== 3 de 4: publicar o Worker" \
    "Cole o token do GitHub (fine-grained) e aperte Enter. Nada vai aparecer na tela."
[ ! -t 0 ] || terminal_settings=$(stty -g)
printf 'Token: '
IFS= read -rs github_phrase || github_phrase=
printf '\n'
printable='^[!-~]+$'
[[ $github_phrase =~ $printable ]] ||
    stop "o token está vazio, ou tem espaço ou caractere invisível." "copie o token de novo, inteiro, e rode o script outra vez."

# Where wrangler writes the address of the deploy. Reading its screen instead would take away its questions, which a new
# account of Cloudflare has to answer.
export WRANGLER_OUTPUT_FILE_PATH="$work/deploy.ndjson"
# Wrangler only takes a secret for a Worker that exists. Until it has them, it answers not_configured and does nothing.
run_wrangler deploy --config "$config" ||
    stop "a publicação do Worker não deu certo." "veja a mensagem acima e rode de novo. O token não foi enviado."
unset WRANGLER_OUTPUT_FILE_PATH

# put_secret <name> <value>
put_secret() {
    printf '%s' "$2" | run_wrangler secret put "$1" --config "$config" >/dev/null 2>&1 ||
        stop "não consegui guardar o segredo $1 no Worker." "confira a internet e rode de novo."
}
put_secret GITHUB_TOKEN "$github_phrase"
unset github_phrase
put_secret GITHUB_REPO "$repository"
salt=$(openssl rand -hex 32) && [ "${#salt}" -eq 64 ] || stop "o openssl não gerou o número aleatório." "rode de novo."
put_secret IP_HASH_SALT "$salt"
unset salt
say "Os 3 segredos estão no Worker."
# No further wrangler calls are needed: end the Cloudflare session right away.
end_cloudflare_session || true

# Only the public address of workers.dev: with HTTPS, a server, and no credentials, path or space.
url=$(node -e '
    const fs = require("fs");
    let lines;
    try {
        lines = fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean);
    } catch {
        process.exit(1);
    }
    const targets = lines.flatMap((line) => {
        try {
            const one = JSON.parse(line);
            return one && one.type === "deploy" && Array.isArray(one.targets) ? one.targets : [];
        } catch {
            return [];
        }
    });
    const found = [...new Set(targets
        .filter((one) => typeof one === "string")
        .map((one) => one.replace(/\/$/, ""))
        .filter((one) => /^https:\/\/([A-Za-z0-9-]+\.){2,}workers\.dev$/.test(one)))];
    if (found.length !== 1) process.exit(1);
    console.log(found[0]);
' "$work/deploy.ndjson") ||
    stop "o Worker foi publicado, mas não achei o endereço .workers.dev dele." "confira no painel da Cloudflare se o workers.dev está ligado e rode de novo."

say "" "== 4 de 4: testar com um print de um ponto"
request_id=$(node -e 'console.log(require("crypto").randomUUID())')
printf '{"clientRequestId":"%s","description":"Teste do feedback","appVersion":"0.0.0","appBuild":"0","macOSVersion":"15.0","screenshot":{"contentType":"image/png","base64":"%s"}}' \
    "$request_id" "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==" >"$work/payload.json"

# A new address takes a few minutes to answer, and new secrets a few seconds. Only what never got to GitHub is tried again,
# with the same id, so that it cannot open two issues.
attempts=18
for ((attempt = 1; attempt <= attempts; attempt++)); do
    : >"$work/answer"
    status=$(curl -q -sS --proto '=https' --connect-timeout 10 --max-time 60 -o "$work/answer" -w '%{http_code}' \
        -H 'Content-Type: application/json' --data-binary "@$work/payload.json" "$url/feedback" 2>"$work/curl-error") || status=000
    case "$status" in
        000 | 404 | 503 | 52? | 530) [ "$attempt" -lt "$attempts" ] || break ;;
        *) break ;;
    esac
    [ "$attempt" -ne 1 ] || say "O endereço ainda está entrando no ar. Vou tentar de novo por alguns minutos."
    sleep 10
done

# 200 is the answer for one that was already created, which only a second attempt can be.
if ! { [ "$status" = 201 ] || { [ "$status" = 200 ] && [ "$attempt" -gt 1 ]; }; } || [ "$(cat "$work/answer")" != '{"ok":true}' ]; then
    code=$(node -e '
        try {
            const error = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).error;
            if (typeof error === "string" && /^[a-z_]+$/.test(error)) console.log(error);
        } catch {}
    ' "$work/answer") || code=
    case "$status" in
        000) hint="o endereço não respondeu. Espere alguns minutos e rode o mesmo comando de novo." ;;
        429) hint="o Worker aceita poucos envios por hora. Espere uma hora e rode de novo." ;;
        502) hint="o GitHub recusou. Confira no token o repositório, as permissões Issues e Contents (Read and write) e a validade, e rode de novo." ;;
        503) hint="confira o nome do repositório que você passou, espere um minuto e rode de novo." ;;
        *) hint="rode de novo. Se repetir, avise o líder do Nexo." ;;
    esac
    stop "o teste do feedback falhou (HTTP $status${code:+, $code}). Não salvei o endereço." "$hint"
fi
say "O Worker respondeu HTTP $status."

# Written beside its place and then renamed, so that it is never there by half.
draft=$(mktemp "$state/.feedback-url.XXXXXX") && printf '%s\n' "$url" >"$draft" && chmod 0600 "$draft" && mv -f "$draft" "$saved" ||
    stop "o feedback funciona, mas não consegui salvar o endereço em $saved." "veja se há espaço no disco e rode de novo."
draft=

say "" "PRONTO." \
    "Endereço: $url" \
    "Salvo em: $saved" \
    "" \
    "A issue de teste está no repositório privado dos feedbacks. Pode fechar." \
    "O próximo build-release.sh já põe esse endereço no app."
