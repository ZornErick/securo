#!/usr/bin/env bash
# Apaga do Pi as imagens de versões antigas do Securo (oficiais e do fork) e do
# cloudflared, para liberar o microSD. Cada versão do Securo ocupa ~1,4 GB.
#
# Mantém sempre:
#   - a versão atual (SECURO_TAG e CLOUDFLARED_VERSION do .env);
#   - as versões passadas com --keep (o update.sh passa a que acabou de
#     substituir, para o rollback não precisar baixar nada);
#   - qualquer imagem usada por um container (o Docker se recusa a apagá-la);
#   - Redis e pgtools, que não são versionados por este deploy.
# Uma versão apagada que voltar a ser necessária é baixada de novo do GHCR.
#
# Uso: sudo prune-images.sh [--keep TAG]... [--dry-run]
#   --dry-run   só mostra o que seria apagado
set -Eeuo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  print_header 14
  exit "${1:-0}"
}

KEEP=()
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP+=("${2:?--keep precisa de uma tag}"); shift ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage 0 ;;
    *) warn "opção desconhecida: $1"; usage 2 ;;
  esac
  shift
done

require_root

# O `docker image ls` mostra imagens do Docker Hub sem o prefixo docker.io/
# (e as oficiais sem library/); compara tudo nessa forma curta.
short_repo() {
  local repo="${1#docker.io/}"
  printf '%s' "${repo#library/}"
}

current_tag="$(env_get SECURO_TAG)"
[ -n "$current_tag" ] || die "SECURO_TAG vazio no .env"
cloudflared_tag="$(env_get CLOUDFLARED_VERSION)"

# Repositórios do Securo: os configurados e os oficiais (que sobram ao passar
# para as imagens do fork, e vice-versa).
securo_repos=(
  "$(short_repo "$(env_get SECURO_BACKEND_IMAGE ghcr.io/securo-finance/securo-backend)")"
  "$(short_repo "$(env_get SECURO_FRONTEND_IMAGE ghcr.io/securo-finance/securo-frontend)")"
  "ghcr.io/securo-finance/securo-backend"
  "ghcr.io/securo-finance/securo-frontend"
)
cloudflared_repo="cloudflare/cloudflared"

in_list() {
  local item="$1"; shift
  local x
  for x in "$@"; do [ "$x" = "$item" ] && return 0; done
  return 1
}

keep_tags=("$current_tag" "${KEEP[@]}")
removed=0
skipped=0
while read -r ref; do
  repo="${ref%:*}"
  tag="${ref##*:}"
  [ "$tag" = "<none>" ] && continue
  if in_list "$repo" "${securo_repos[@]}"; then
    in_list "$tag" "${keep_tags[@]}" && continue
  elif [ "$repo" = "$cloudflared_repo" ]; then
    [ "$tag" = "$cloudflared_tag" ] && continue
  else
    continue
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    log "apagaria: $ref"
    removed=$((removed + 1))
  elif docker image rm "$ref" >/dev/null 2>&1; then
    log "apagada: $ref"
    removed=$((removed + 1))
  else
    log "mantida (em uso por um container): $ref"
    skipped=$((skipped + 1))
  fi
done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' | sort -u)

if [ "$DRY_RUN" -eq 1 ]; then
  log "Simulação: $removed imagem(ns) seria(m) apagada(s). Mantidas: Securo ${keep_tags[*]}, cloudflared ${cloudflared_tag:-?}."
  exit 0
fi

# Camadas que ficaram sem dono depois das remoções.
docker image prune -f >/dev/null 2>&1 || true
log "Pronto: $removed apagada(s), $skipped mantida(s) por estarem em uso."
docker system df --format '{{.Type}}: {{.Size}} ({{.Reclaimable}} recuperável)' 2>/dev/null | grep -i '^images' || true
