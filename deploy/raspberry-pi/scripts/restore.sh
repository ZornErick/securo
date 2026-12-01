#!/usr/bin/env bash
# Restaura um backup feito pelo backup.sh: banco e anexos (e o .env, se pedido).
# APAGA os dados atuais do banco (no Neon) e os anexos e põe os do backup.
#
# Uso: sudo restore.sh ARQUIVO.tar.age --identity CHAVE_AGE [--with-env] [--skip-db] [--yes]
#   --identity  chave PRIVADA do age. Traga-a só para a RAM do Pi e apague
#               depois:  scp chave.txt USUARIO@IP_DO_PI:/dev/shm/k.txt
#               e no fim  shred -u /dev/shm/k.txt
#   --with-env  também põe o .env do backup no lugar (funciona num Pi novo, sem
#               .env). Um .env existente vai antes para PI_BACKUP_DIR. O banco
#               restaurado é o da SECURO_DATABASE_URL desse .env.
#   --skip-db   não mexe no banco: só anexos (e o .env, com --with-env). Para
#               um Pi novo quando o banco no Neon continua intacto.
#   --yes       não pede confirmação.
#
# O código não muda aqui. Antes de restaurar um backup de outra versão, ponha o
# checkout no git_commit do metadata.txt do backup e a SECURO_TAG na versão dele
# (veja o README, seções 8.2 e 8.3).
set -Eeuo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  print_header 18
  exit "${1:-0}"
}

ARCHIVE=""
IDENTITY=""
WITH_ENV=0
SKIP_DB=0
ASSUME_YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --identity) IDENTITY="${2:?--identity precisa do caminho da chave}"; shift ;;
    --with-env) WITH_ENV=1 ;;
    --skip-db) SKIP_DB=1 ;;
    --yes) ASSUME_YES=1 ;;
    -h|--help) usage 0 ;;
    -*) warn "opção desconhecida: $1"; usage 2 ;;
    *) ARCHIVE="$1" ;;
  esac
  shift
done

[ -n "$ARCHIVE" ] || usage 2
ARCHIVE="$(abs_path "$ARCHIVE")"
[ -f "$ARCHIVE" ] || die "backup não encontrado: $ARCHIVE"
[ -n "$IDENTITY" ] || die "passe a chave privada com --identity"
IDENTITY="$(abs_path "$IDENTITY")"
[ -f "$IDENTITY" ] || die "chave não encontrada: $IDENTITY"
if [ "$WITH_ENV" -eq 1 ]; then
  require_root --no-env
else
  require_root
fi
take_lock
command -v age >/dev/null || die "instale o age: sudo apt install age"

BACKUP_DIR="$(env_get PI_BACKUP_DIR /var/backups/securo)"
umask 077
install -d -m 700 "$BACKUP_DIR"
WORK="$(mktemp -d "$BACKUP_DIR/.restore-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

log "Decifrando $ARCHIVE"
age -d -i "$IDENTITY" "$ARCHIVE" | tar -C "$WORK" -xf - \
  || die "não consegui decifrar (chave errada ou arquivo corrompido)"
for f in metadata.txt db.dump attachments.tar env; do
  [ -e "$WORK/$f" ] || die "o backup não tem $f"
done

echo
echo "Backup:"
sed 's/^/  /' "$WORK/metadata.txt"
BACKUP_TAG="$(sed -n 's/^securo_tag=//p' "$WORK/metadata.txt")"
if [ "$WITH_ENV" -eq 1 ]; then
  CURRENT_TAG="$(sed -n 's/^SECURO_TAG=//p' "$WORK/env" | tail -n 1)"
else
  CURRENT_TAG="$(env_get SECURO_TAG)"
fi
echo "Vai rodar: SECURO_TAG=${CURRENT_TAG:-?}, commit $(g rev-parse --short HEAD 2>/dev/null || echo '?')"
echo
if [ "$BACKUP_TAG" != "$CURRENT_TAG" ]; then
  warn "o backup é da tag $BACKUP_TAG e o Pi vai rodar ${CURRENT_TAG:-?}."
  warn "Se o backup for de uma versão MAIS NOVA, o app antigo não sobe com ele."
fi
if [ "$(sed -n 's/^git_commit=//p' "$WORK/metadata.txt")" != "$(g rev-parse HEAD 2>/dev/null)" ]; then
  warn "o checkout não está no git_commit do backup; confira se é a mesma versão."
fi

if [ "$ASSUME_YES" -ne 1 ]; then
  if [ "$SKIP_DB" -eq 1 ]; then
    what="os anexos atuais (o banco não é tocado)"
  else
    what="o banco e os anexos atuais"
  fi
  read -r -p "Isso APAGA $what. Digite RESTAURAR para seguir: " answer
  [ "$answer" = "RESTAURAR" ] || die "cancelado"
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
if [ "$WITH_ENV" -eq 1 ]; then
  if [ -f "$ENV_FILE" ]; then
    log "Guardando o .env atual em $BACKUP_DIR/env.before-restore-$STAMP (apague quando não precisar mais)"
    cp -p "$ENV_FILE" "$BACKUP_DIR/env.before-restore-$STAMP"
  fi
  log "Pondo o .env do backup no lugar"
  install -m 600 -o "$REPO_OWNER" "$WORK/env" "$ENV_FILE"
  log "Banco de destino (do .env restaurado): $(db_host)"
fi

log "Parando o app"
stop_app || true

if [ "$SKIP_DB" -eq 1 ]; then
  log "Banco mantido como está (--skip-db): $(db_host)"
else
  log "Restaurando o banco"
  db_restore "$WORK/db.dump" || die "falhou ao restaurar o banco; o app continua parado"
fi

log "Restaurando os anexos"
docker compose run --rm --no-deps -T --entrypoint sh backend \
  -c 'find /app/data/attachments -mindepth 1 -delete && tar -C /app/data -xf -' \
  < "$WORK/attachments.tar" || die "falhou ao restaurar os anexos; o app continua parado"

log "Subindo o app (o migrate atualiza o banco se ele for de versão anterior)"
docker compose up -d --remove-orphans || die "o app não subiu; veja: sudo docker compose logs migrate backend"
wait_healthy 300 || die "o app não ficou saudável; veja: sudo docker compose logs --tail 100 backend"
log "Restauração concluída."
