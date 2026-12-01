#!/usr/bin/env bash
# Funções comuns aos scripts do Pi. Não é executado direto: os outros scripts
# o carregam com `source`, e o bash lê o arquivo inteiro nessa hora.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$DEPLOY_DIR/../.." && pwd)"
ENV_FILE="$REPO_DIR/.env"
REPO_OWNER="$(stat -c %U "$REPO_DIR")"
# De onde o script foi chamado, para resolver caminhos que a pessoa digitou.
CALLER_DIR="$(pwd)"

# Todo comando docker compose roda na raiz, onde o .env define COMPOSE_FILE.
cd "$REPO_DIR" || exit 1

# Caminho absoluto de algo que a pessoa passou na linha de comando.
abs_path() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

# Mostra o cabeçalho de comentários do script que chamou (linhas 2..N).
print_header() {
  sed -n "2,${1}p" "$SCRIPT_DIR/$(basename "$0")" | sed 's/^# \{0,1\}//'
}

log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { log "AVISO: $*" >&2; }
die()  { log "ERRO: $*" >&2; exit 1; }

# Exige root e o .env. `require_root --no-env` dispensa o .env: é o caso de um
# Pi novo, em que o restore.sh --with-env o traz do backup.
require_root() {
  [ "$(id -u)" -eq 0 ] || die "rode com sudo (o backup e o docker precisam de root)"
  [ "${1:-}" = "--no-env" ] && return 0
  [ -f "$ENV_FILE" ] || die "não achei $ENV_FILE; crie-o a partir de deploy/raspberry-pi/.env.pi.example"
}

# Um backup, restore ou atualização por vez. O update.sh chama o backup.sh,
# que herda a trava pela variável em vez de esperar por ela.
take_lock() {
  [ -n "${SECURO_LOCK_HELD:-}" ] && return 0
  exec 9>/run/securo-deploy.lock
  flock -n 9 || die "já há um backup, restore ou atualização rodando"
  export SECURO_LOCK_HELD=1
}

# Lê uma chave do .env sem executar o arquivo (nada de `source`): o .env tem
# segredos e não deve virar código. Tira um par de aspas, se houver.
env_get() {
  local key="$1" default="${2-}" value
  value="$(grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | tail -n 1 | cut -d= -f2-)" || true
  value="${value%\"}"; value="${value#\"}"
  value="${value%\'}"; value="${value#\'}"
  if [ -z "$value" ]; then printf '%s' "$default"; else printf '%s' "$value"; fi
}

# Troca o valor de uma chave do .env (ou acrescenta a chave), mantendo dono
# e permissões do arquivo.
env_set() {
  local key="$1" value="$2"
  if grep -qE "^${key}=" "$ENV_FILE"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
  fi
}

# git como o dono do checkout: evita o erro de "dubious ownership" que o git
# dá ao root num repositório de outro usuário, e deixa os arquivos com o dono
# certo. O fork é público, então o fetch não precisa de credencial.
g() {
  if [ "$(id -un)" = "$REPO_OWNER" ]; then
    git -C "$REPO_DIR" "$@"
  else
    sudo -u "$REPO_OWNER" -H git -C "$REPO_DIR" "$@"
  fi
}

frontend_url() {
  local port
  port="$(env_get FRONTEND_PORT 3000)"
  case "$port" in
    *:*) printf 'http://%s' "$port" ;;
    *)   printf 'http://127.0.0.1:%s' "$port" ;;
  esac
}

# --- Banco (Neon) -------------------------------------------------------------
# O app usa a URL do driver asyncpg (postgresql+asyncpg://user:senha@host/db?ssl=require);
# as ferramentas do Postgres querem a forma padrão (postgresql://...?sslmode=require).
# A senha sai da URL e vai à parte (DB_PASS), para nunca virar argumento de
# um processo: argumentos aparecem para qualquer um no `ps` do Pi.
# Preenche DB_URL_NOPASS e DB_PASS.
db_url_parts() {
  local url rest userinfo user pass=""
  url="$(env_get SECURO_DATABASE_URL)"
  [ -n "$url" ] || return 1
  url="${url/postgresql+asyncpg:\/\//postgresql:\/\/}"
  url="${url/\?ssl=/?sslmode=}"
  url="${url/&ssl=/&sslmode=}"
  rest="${url#postgresql://}"
  if [[ "$rest" == *@* ]]; then
    userinfo="${rest%%@*}"
    user="${userinfo%%:*}"
    [[ "$userinfo" == *:* ]] && pass="${userinfo#*:}"
    DB_URL_NOPASS="postgresql://${user}@${rest#*@}"
  else
    DB_URL_NOPASS="$url"
  fi
  # Desfaz a codificação de URL (%40 -> @), que o PGPASSWORD não entende.
  DB_PASS="$(printf '%b' "${pass//%/\\x}")"
}

# Só o servidor e o banco, sem usuário nem senha, para mensagens e metadados.
db_host() {
  local url
  url="$(env_get SECURO_DATABASE_URL)"
  url="${url#*@}"
  printf '%s' "${url%%\?*}"
}

# Roda um comando no container descartável `pgtools`. A URL sem senha entra
# como PGURL e a senha como PGPASSWORD, ambas por variável de ambiente (o
# `-e NOME` sem valor copia do ambiente; nada disso aparece na linha de
# comando do docker). Dentro do container, os comandos usam "$PGURL", e a
# senha vem do PGPASSWORD, que o pg_dump e o psql leem sozinhos.
pg_tools() {
  local DB_URL_NOPASS DB_PASS
  db_url_parts || { warn "SECURO_DATABASE_URL vazio no .env"; return 1; }
  PGURL="$DB_URL_NOPASS" PGPASSWORD="$DB_PASS" \
    docker compose run --rm --no-deps -T -e PGURL -e PGPASSWORD pgtools sh -c "$1"
}

# Espera o banco responder. O Neon dorme quando fica parado e acorda com a
# primeira conexão, o que leva alguns segundos.
db_wait_ready() {
  local _
  for _ in $(seq 1 20); do
    if pg_tools 'psql "$PGURL" -tAc "select 1"' >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# pg_dump no formato custom (-Fc), que o pg_restore lê de volta. Consistente
# mesmo com o app rodando (é um snapshot do Postgres).
db_dump() {
  local out="$1"
  db_wait_ready || return 1
  pg_tools 'exec pg_dump "$PGURL" -Fc' > "$out" || return 1
  [ -s "$out" ] || return 1
}

db_revision() {
  pg_tools 'psql "$PGURL" -tAc "select version_num from alembic_version"' 2>/dev/null \
    | tr -d '[:space:]'
}

# Põe o banco no estado de um dump -Fc. Os serviços do app precisam estar
# parados. Apaga o schema public inteiro (o Securo usa só ele) e o refaz a
# partir do dump, tudo numa transação só: se qualquer parte falhar, o banco
# fica exatamente como estava. Apagar o schema, e não só as tabelas do dump,
# remove também o que uma migration que falhou tenha criado depois do dump.
db_restore() {
  local dump="$1"
  [ -s "$dump" ] || { warn "dump vazio ou ausente: $dump"; return 1; }
  db_wait_ready || { warn "o banco não respondeu"; return 1; }
  pg_tools '{ printf "DROP SCHEMA public CASCADE;\nCREATE SCHEMA public;\n"; pg_restore --no-owner --no-privileges -f -; } | psql "$PGURL" -q -v ON_ERROR_STOP=1 --single-transaction >/dev/null' \
    < "$dump"
}

APP_SERVICES=(frontend celery-beat celery-worker backend)

stop_app() {
  docker compose stop "${APP_SERVICES[@]}"
}

# O app está de pé quando o backend está healthy, o worker e o beat rodam e o
# nginx responde /api/health (o mesmo caminho que a Cloudflare usa).
wait_healthy() {
  local timeout="${1:-300}" start=$SECONDS id url running
  url="$(frontend_url)/api/health"
  while (( SECONDS - start < timeout )); do
    id="$(docker compose ps -q backend 2>/dev/null || true)"
    running="$(docker compose ps --status running --services 2>/dev/null || true)"
    if [ -n "$id" ] \
      && [ "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id" 2>/dev/null)" = healthy ] \
      && grep -qx celery-worker <<<"$running" \
      && grep -qx celery-beat <<<"$running" \
      && curl -fsS -m 5 "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}
