#!/usr/bin/env bash
# Atualiza o Securo no Pi com backup antes e rollback automático.
#
# Uso:
#   sudo update.sh --tag 0.25.0            imagens oficiais (fase 1): o checkout
#                                          vai para SECURO_DEPLOY_REF (origin/deploy),
#                                          que você deixou na release v0.25.0 + deploy/
#   sudo update.sh                         imagens do fork (fase 2, com
#                                          SECURO_TAG_FROM_COMMIT=true): origin/deploy
#                                          e a tag sha-<commit> que o workflow publicou
#   sudo update.sh --ref <commit|tag|branch> [--tag X]   outro ponto do repositório
#   --yes             não pede confirmação
#   --no-offsite      não envia o backup prévio ao R2 (só local)
#
# Passos: backup cifrado -> checkout do alvo -> pull das imagens novas (o app
# segue no ar) -> para o app -> pg_dump para rollback -> troca SECURO_TAG
# -> sobe (o migrate roda antes de tudo) -> espera ficar saudável.
# Se algo falhar depois de parar o app: volta checkout e tag, restaura o banco
# do pg_dump e sobe a versão anterior.
set -Eeuo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  print_header 19
  exit "${1:-0}"
}

PREV_COMMIT=""

back_to_prev_code() {
  g checkout --quiet --detach "$PREV_COMMIT"
}

main() {
  local ref tag="" assume_yes=0 offsite=1
  ref="$(env_get SECURO_DEPLOY_REF origin/deploy)"
  while [ $# -gt 0 ]; do
    case "$1" in
      --ref) ref="${2:?--ref precisa de um valor}"; shift ;;
      --tag) tag="${2:?--tag precisa de um valor}"; shift ;;
      --yes) assume_yes=1 ;;
      --no-offsite) offsite=0 ;;
      -h|--help) usage 0 ;;
      *) warn "opção desconhecida: $1"; usage 2 ;;
    esac
    shift
  done

  require_root
  take_lock
  local backup_dir stamp prev_tag from_commit target_commit free_gb answer
  backup_dir="$(env_get PI_BACKUP_DIR /var/backups/securo)"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  PREV_COMMIT="$(g rev-parse HEAD)"
  prev_tag="$(env_get SECURO_TAG)"
  from_commit="$(env_get SECURO_TAG_FROM_COMMIT false)"

  # --- Verificações, sem mexer em nada -------------------------------------
  [ -z "$(g status --porcelain --untracked-files=no)" ] \
    || die "há arquivos versionados alterados no Pi (git status). Faça as mudanças no repositório e dê push."
  free_gb="$(df --output=avail -BG / | tail -n 1 | tr -dc '0-9')"
  [ "${free_gb:-0}" -ge 3 ] || die "menos de 3 GB livres em /; apague imagens de versões antigas: sudo $SCRIPT_DIR/prune-images.sh"
  docker compose config -q || die "o compose atual não valida; corrija o .env antes"

  log "Buscando o repositório"
  g fetch --tags --prune origin
  target_commit="$(g rev-parse "${ref}^{commit}")" || die "ref não encontrado: $ref"
  if [ -z "$tag" ]; then
    if [ "$from_commit" = "true" ]; then
      tag="sha-$target_commit"
    else
      die "imagens oficiais: passe --tag com a versão da release (ex.: --tag 0.25.0)"
    fi
  fi
  # Fase 1: a tag das imagens oficiais tem de ser a release que está no alvo,
  # senão o compose de uma versão rodaria com as imagens de outra. Só contam
  # tags de release (v + número), não tags que você crie no fork.
  if [ "$from_commit" != "true" ]; then
    local release
    release="$(g describe --tags --abbrev=0 --match 'v[0-9]*' "$target_commit" 2>/dev/null || true)"
    if [ "${release#v}" != "$tag" ]; then
      warn "a release no alvo é ${release:-desconhecida}, mas --tag é $tag: compose e imagens seriam de versões diferentes."
      warn "Esqueceu o git merge vX.Y.Z no branch deploy (README, seção 8.1)?"
      [ "$assume_yes" -ne 1 ] || die "cancelado; rode sem --yes para confirmar mesmo assim"
      read -r -p "Seguir mesmo assim? [s/N] " answer
      case "$answer" in [sS]|[sS][iI][mM]) ;; *) die "cancelado" ;; esac
    fi
  fi
  if [ "$target_commit" = "$PREV_COMMIT" ] && [ "$tag" = "$prev_tag" ]; then
    log "Já está em $(g describe --tags --always "$target_commit") com SECURO_TAG=$tag. Nada a fazer."
    return 0
  fi

  echo
  echo "De:   $(g describe --tags --always "$PREV_COMMIT")  SECURO_TAG=$prev_tag"
  echo "Para: $(g describe --tags --always "$target_commit")  SECURO_TAG=$tag"
  echo "Commits novos (até 20):"
  g log --oneline -n 20 "$PREV_COMMIT..$target_commit" | sed 's/^/  /' || true
  echo
  if [ "$assume_yes" -ne 1 ]; then
    read -r -p "Leu as notas da release? Seguir com a atualização? [s/N] " answer
    case "$answer" in [sS]|[sS][iI][mM]) ;; *) die "cancelado" ;; esac
  fi

  # --- 1. Backup completo e cifrado, com o app ainda no ar -----------------
  log "Backup prévio"
  local backup_args=(--label pre-update)
  [ "$offsite" -eq 1 ] || backup_args+=(--no-upload)
  "$SCRIPT_DIR/backup.sh" "${backup_args[@]}" || die "o backup falhou; nada foi alterado"

  # --- 2. Código novo e imagens novas; o app continua rodando --------------
  log "Checkout de $target_commit"
  g checkout --quiet --detach "$target_commit"
  if [ ! -f "$DEPLOY_DIR/docker-compose.pi.yml" ]; then
    back_to_prev_code
    die "o alvo não tem deploy/raspberry-pi/. Use o branch deploy do seu fork (release + deploy), não a tag do upstream."
  fi
  log "Baixando as imagens com SECURO_TAG=$tag"
  if ! SECURO_TAG="$tag" docker compose config -q || ! SECURO_TAG="$tag" docker compose pull --quiet; then
    back_to_prev_code
    die "não consegui baixar as imagens da tag $tag (a tag existe? no modo fork, o workflow terminou e o pacote está público?). Nada foi alterado."
  fi

  # --- 3. Para o app e guarda um dump simples para o rollback --------------
  # Fica sem criptografia só durante a atualização (o rollback não pode
  # depender da chave privada) e é apagado ao fim, a não ser que o rollback
  # falhe e ele seja a cópia mais recente do banco.
  local dump="$backup_dir/pre-update/securo-$stamp.dump"
  install -d -m 700 "$backup_dir/pre-update"
  log "Parando o app"
  if ! stop_app; then
    back_to_prev_code
    docker compose up -d --remove-orphans || true
    die "não consegui parar o app; voltei ao código anterior. Nada foi alterado."
  fi
  log "pg_dump para rollback: $dump"
  if ! (umask 077; db_dump "$dump"); then
    back_to_prev_code
    docker compose up -d --remove-orphans || true
    die "pg_dump falhou; voltei ao código anterior e subi o app de novo. Nada foi alterado."
  fi
  cp -p "$ENV_FILE" "$backup_dir/pre-update/env-$stamp"

  # --- 4. Sobe a versão nova ------------------------------------------------
  env_set SECURO_TAG "$tag"
  log "Subindo a versão nova (o migrate roda primeiro)"
  if docker compose up -d --remove-orphans && wait_healthy 300; then
    log "Atualizado: $(g describe --tags --always HEAD), SECURO_TAG=$tag"
    # O dump e a cópia do .env só serviam ao rollback: não ficam no cartão sem
    # criptografia. Para voltar atrás depois, use o backup cifrado pre-update.
    rm -f "$dump" "$backup_dir/pre-update/env-$stamp"
    # Imagens de versões antigas saem do microSD; a anterior fica, para o
    # rollback manual dos primeiros dias não precisar baixar nada.
    log "Apagando imagens de versões antigas (a anterior, $prev_tag, fica)"
    "$SCRIPT_DIR/prune-images.sh" --keep "$prev_tag" || warn "a limpeza de imagens falhou; rode depois: sudo $SCRIPT_DIR/prune-images.sh"
    return 0
  fi

  # --- 5. Rollback ------------------------------------------------------------
  warn "a versão nova não subiu. Últimas linhas do migrate e do backend:"
  docker compose logs --no-color --tail 40 migrate backend >&2 || true
  warn "voltando para $(g describe --tags --always "$PREV_COMMIT") com SECURO_TAG=$prev_tag"
  stop_app || true
  back_to_prev_code
  env_set SECURO_TAG "$prev_tag"
  db_restore "$dump" \
    || die "ROLLBACK INCOMPLETO: o banco não foi restaurado e o app está parado. O dump está em $dump; o backup cifrado pre-update está em $backup_dir (README, seção 8.2)."
  if docker compose up -d --remove-orphans && wait_healthy 300; then
    rm -f "$dump" "$backup_dir/pre-update/env-$stamp"
    die "a atualização falhou e foi desfeita; o app está de volta em SECURO_TAG=$prev_tag."
  fi
  die "ROLLBACK INCOMPLETO: a versão anterior também não subiu. Veja: sudo docker compose logs --tail 100"
}

# `main "$@"; exit` numa linha só: o git checkout troca este arquivo durante a
# execução, e o bash nunca volta a ler dele depois de main terminar.
main "$@"; exit $?
