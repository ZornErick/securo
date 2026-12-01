#!/usr/bin/env bash
# Backup da instância inteira: banco (pg_dump do Neon), anexos e o .env (que
# tem a SECRET_KEY e a URL do banco), num único arquivo cifrado com age.
#
# Fica em PI_BACKUP_DIR e é copiado para PI_BACKUP_RCLONE_REMOTE (R2). Só a
# chave pública mora no Pi: quem rouba o Pi não abre os backups.
#
# Uso: sudo backup.sh [--no-upload] [--label TEXTO]
# Roda todo dia pelo timer securo-backup.timer; o update.sh também o chama.
set -Eeuo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  print_header 9
  exit "${1:-0}"
}

UPLOAD=1
LABEL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-upload) UPLOAD=0 ;;
    --label) LABEL="-${2:?--label precisa de um texto}"; shift ;;
    -h|--help) usage 0 ;;
    *) warn "opção desconhecida: $1"; usage 2 ;;
  esac
  shift
done

require_root
take_lock
command -v age >/dev/null || die "instale o age: sudo apt install age"

BACKUP_DIR="$(env_get PI_BACKUP_DIR /var/backups/securo)"
KEEP_DAYS="$(env_get PI_BACKUP_KEEP_DAYS 7)"
RECIPIENT="$(env_get PI_BACKUP_AGE_RECIPIENT)"
REMOTE="$(env_get PI_BACKUP_RCLONE_REMOTE)"

case "$RECIPIENT" in
  age1*) ;;
  *) die "PI_BACKUP_AGE_RECIPIENT no .env não é uma chave pública age (age1...)" ;;
esac

umask 077
install -d -m 700 "$BACKUP_DIR"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="securo-${STAMP}${LABEL}.tar.age"
WORK="$(mktemp -d "$BACKUP_DIR/.tmp-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

log "Banco (pg_dump de $(db_host))"
db_dump "$WORK/db.dump" || die "pg_dump falhou; confira SECURO_DATABASE_URL e se o Neon responde"

log "Anexos"
# `run` cria um container descartável com os mesmos volumes do backend, então
# funciona até com o backend parado (como no update.sh).
docker compose run --rm --no-deps -T --entrypoint tar backend \
  -C /app/data -cf - attachments > "$WORK/attachments.tar" \
  || die "não consegui copiar os anexos"

log "Configuração e metadados"
cp "$ENV_FILE" "$WORK/env"
{
  echo "created_utc=$STAMP"
  echo "git_commit=$(g rev-parse HEAD 2>/dev/null || echo desconhecido)"
  echo "git_describe=$(g describe --tags --always 2>/dev/null || echo desconhecido)"
  echo "securo_tag=$(env_get SECURO_TAG)"
  echo "backend_image=$(env_get SECURO_BACKEND_IMAGE)"
  echo "database=$(db_host)"
  echo "alembic_revision=$(db_revision || echo desconhecida)"
} > "$WORK/metadata.txt"

log "Cifrando para $BACKUP_DIR/$NAME"
tar -C "$WORK" -cf - metadata.txt db.dump attachments.tar env \
  | age -r "$RECIPIENT" -o "$BACKUP_DIR/$NAME"
[ -s "$BACKUP_DIR/$NAME" ] || die "o arquivo cifrado saiu vazio"

log "Retenção local: apagando backups com mais de $KEEP_DAYS dias"
find "$BACKUP_DIR" -maxdepth 1 -name 'securo-*.tar.age' -mtime +"$KEEP_DAYS" -delete

if [ "$UPLOAD" -eq 1 ] && [ -n "$REMOTE" ]; then
  command -v rclone >/dev/null || die "instale o rclone: sudo apt install rclone"
  log "Enviando para $REMOTE"
  # A retenção remota é uma regra de ciclo de vida do bucket, não deste script.
  rclone copy "$BACKUP_DIR/$NAME" "$REMOTE/" \
    || die "envio ao R2 falhou; o backup local está em $BACKUP_DIR/$NAME"
elif [ "$UPLOAD" -eq 1 ]; then
  warn "PI_BACKUP_RCLONE_REMOTE vazio: o backup ficou só no Pi"
fi

log "Pronto: $NAME ($(du -h "$BACKUP_DIR/$NAME" | cut -f1))"
