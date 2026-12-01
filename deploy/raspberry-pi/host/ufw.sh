#!/usr/bin/env bash
# Firewall do Pi: nega toda entrada e libera SSH só a partir da rede local.
# Saída continua livre (o cloudflared, o Pluggy e o apt precisam dela).
#
# Uso: sudo ./ufw.sh SUB-REDE          ex.: sudo ./ufw.sh 192.168.0.0/24
#   A sub-rede é a da sua casa: veja o IP do Pi com `ip -4 -br addr` (por
#   exemplo 192.168.0.9/24) e troque o último número por 0.
#
# Atenção: o Docker escreve regras próprias no iptables, e uma porta publicada
# por ele passa por fora do UFW. Por isso o compose do Pi não publica nada fora
# de 127.0.0.1; o UFW protege o resto do sistema (SSH e qualquer outro serviço).
set -Eeuo pipefail

LAN="${1:?informe a sub-rede da sua casa, ex.: sudo $0 192.168.0.0/24}"
[ "$(id -u)" -eq 0 ] || { echo "rode com sudo" >&2; exit 1; }
python3 -c 'import ipaddress,sys; ipaddress.ip_network(sys.argv[1], strict=False)' "$LAN" 2>/dev/null \
  || { echo "sub-rede inválida: $LAN" >&2; exit 1; }
command -v ufw >/dev/null || apt-get install -y ufw

# Para não se trancar fora: toda sessão SSH aberta agora precisa vir da LAN
# (ou de link-local IPv6, que é como o ".local" às vezes resolve).
peers="$(ss -Htn state established '( sport = :22 )' | awk '{print $4}' | sed -E 's/^\[?([^]]*)\]?:[0-9]+$/\1/' | sort -u)"
for peer in $peers; do
  if ! python3 - "$peer" "$LAN" <<'EOF'
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
if getattr(ip, "ipv4_mapped", None):
    ip = ip.ipv4_mapped
ok = ip in ipaddress.ip_network(sys.argv[2]) or ip in ipaddress.ip_network("fe80::/10")
sys.exit(0 if ok else 1)
EOF
  then
    echo "Há uma sessão SSH vinda de $peer, fora de $LAN. Ela seria bloqueada; nada foi alterado." >&2
    echo "Rode de novo passando a sub-rede certa: sudo $0 <sub-rede>" >&2
    exit 1
  fi
done

# Primeiro as regras que liberam o SSH, depois o resto: o UFW pode já estar ativo.
ufw limit proto tcp from "$LAN" to any port 22 comment 'SSH da rede local'
ufw limit proto tcp from fe80::/10 to any port 22 comment 'SSH IPv6 link-local'

# Regras genéricas que abririam o SSH para qualquer origem (se existirem).
for rule in 22 22/tcp ssh OpenSSH; do
  ufw delete allow "$rule" >/dev/null 2>&1 || true
done

ufw default deny incoming
ufw default allow outgoing
ufw default deny routed
ufw logging low
ufw --force enable

echo
ufw status verbose
echo
echo "Confira acima se sobrou alguma regra ALLOW que você não reconhece (sudo ufw status numbered; sudo ufw delete N)."
