# Securo no Raspberry Pi 5

Guia de produção para o Securo num Pi 5 (8 GB, Raspberry Pi OS trixie,
aarch64), para três pessoas, cada uma com a própria conta e o próprio
workspace. O acesso é só pela Cloudflare (Tunnel + Access), sem porta aberta no
roteador e sem porta do app visível na rede local. O banco de dados fica no
Neon (Postgres gerenciado, em São Paulo), para poupar o microSD.

Este é o roteiro de comandos. O porquê de cada peça e decisão está no
[EXPLICACAO.md](EXPLICACAO.md).

```
Navegador ─HTTPS─▶ Cloudflare (Access: só os 3 e-mails)
                     │ túnel aberto pelo Pi
                     ▼
Pi: cloudflared ─▶ frontend (nginx) ─/api─▶ backend
                                       │
             redis · celery-worker · celery-beat
                                       │ SSL
                                       ▼
                       Neon (Postgres, São Paulo)
```

Este diretório é público: o fork é <https://github.com/ZornErick/securo>, e nada
aqui pode ter segredo. Onde aparecer `USUARIO` (seu usuário no Pi), `IP_DO_PI`,
`SUA_REDE/24` ou `securo.example.com`, use os seus valores.

| Arquivo | O que é |
|---|---|
| `docker-compose.pi.yml` | Override do `docker-compose.prod.yml`: banco no Neon, Redis sem disco, tags fixas, cloudflared, sub-rede fixa, ferramentas de backup |
| `.env.pi.example` | Modelo comentado do `.env` (só placeholders) |
| `scripts/backup.sh` | Banco + anexos + `.env`, cifrados com age, guardados no Pi e enviados ao R2 |
| `scripts/restore.sh` | Restaura um backup (inteiro, ou só anexos e `.env`) |
| `scripts/update.sh` | Atualiza com backup antes e rollback automático |
| `scripts/prune-images.sh` | Apaga do microSD as imagens de versões antigas (o `update.sh` já chama) |
| `host/` | `daemon.json` do Docker, regras do UFW, SSH, journald, timer do backup |
| `../../.github/workflows/pi-images.yml` | Imagens arm64 do seu fork no GHCR (fase 2) |
| `EXPLICACAO.md` | O porquê de tudo |

## O que roda no Pi e quanto consome

| Serviço | Papel | RAM (estimativa) |
|---|---|---|
| `redis` | Fila do Celery, limites de tentativas, caches; nada em disco | ~10 MB |
| `migrate` | Aplica as migrations no banco e sai | 0 depois de sair |
| `backend` | API | 200–350 MB |
| `celery-worker` | Sincronização dos bancos, recorrências, notificações (2 processos) | 400–700 MB |
| `celery-beat` | Agenda as tarefas | ~150 MB |
| `frontend` | nginx com o app e proxy de `/api` | ~10 MB |
| `cloudflared` | O túnel | 30–60 MB |
| `pgtools` | Só durante backup, restauração ou atualização | 0 parado |

Cerca de 1 GB dos 8 GB (estimativa; confira com `sudo docker stats --no-stream`).
O Postgres, que mais escreveria no cartão, roda no Neon. Ficam desligados, sem
container nem tarefa: agentes de IA, plugins, SimpleFIN, Enable Banking e e-mail.

---

## 0. O fork (no seu PC)

O `main` do fork espelha o upstream. O Pi roda o branch **`deploy`**: a última
release do Securo + esta pasta (+ as suas mudanças, no futuro). Nunca o `main`
do upstream, que anda à frente das releases e pode não combinar com as
imagens publicadas.

1. O fork já existe: <https://github.com/ZornErick/securo>. Ele nasce só com o
   `main`; o `deploy` é criado aqui.
2. Neste clone (`/home/zorn/projects/securo`, que hoje tem o repositório
   oficial como `origin`):

   ```bash
   # O oficial vira "upstream" (só leitura) e o seu fork vira "origin"
   git remote rename origin upstream
   git remote set-url --push upstream NAO_ENVIAR    # nunca dar push no upstream por engano
   git remote add origin https://github.com/ZornErick/securo.git
   git fetch upstream --tags

   # O deploy nasce da release, com a pasta de deploy dentro
   git switch -c deploy v0.24.0                     # a release mais recente (troque pela atual)
   git add deploy/raspberry-pi .github/workflows/pi-images.yml
   git commit -m "chore(deploy): Raspberry Pi"

   # Envia o branch e as tags para o fork
   git push -u origin deploy
   git push origin --tags
   ```

   - Os arquivos de deploy não se perdem no `git switch`: eles não existem na
     release, então continuam na pasta e entram no commit.
   - O push pede login: por HTTPS, use um token pessoal do GitHub como senha.
     Com chave SSH cadastrada no GitHub, use
     `git@github.com:ZornErick/securo.git` no lugar da URL.
   - Deu certo quando o branch `deploy` aparece no GitHub com um commit em cima
     da release.
   - O `main` do fork se mantém igual ao do upstream pelo botão **Sync fork**
     do GitHub. **Use o Sync fork só no `main`.** No `deploy`, ele junta o
     `main` do oficial, que anda à frente das releases, e o `deploy` deixa de
     ser "release + deploy". O `deploy` só recebe releases, com
     `git merge vX.Y.Z` (seção 8.1).

3. Em forks, os workflows ficam desligados até você ativá-los. Em
   <https://github.com/ZornErick/securo/actions>, ative as Actions e desligue
   os do upstream: o CI rodaria a cada sincronização do `main`, e os outros não
   fazem sentido num fork. Pelo site, em cada workflow da lista: "..." →
   **Disable workflow**. Com o GitHub CLI (`gh`) instalado:

   ```bash
   for wf in ci.yml fast-lane.yml release.yml prepare-release.yml stale-queue.yml \
             downloads-badge.yml label-guard.yml pr-labels.yml approve-fork-runs.yml; do
     gh workflow disable "$wf" -R ZornErick/securo
   done
   ```

   O "Pi images (arm64)" só aparece na lista depois da primeira execução, que é
   assunto da fase 2 (seção 9.1).

4. Ative a verificação em duas etapas (2FA) na sua conta do GitHub. Quem entrar
   nela pode publicar código no branch que o Pi instala.

---

## 1. Preparar o Pi

Tudo pelo SSH, a partir da rede local.

### 1.1 Sistema, firmware e fuso

```bash
sudo apt update && sudo apt full-upgrade -y
sudo rpi-eeprom-update -a
sudo timedatectl set-timezone America/Sao_Paulo
sudo reboot
```

### 1.2 Sem Wi-Fi e sem Bluetooth

O Pi está no cabo; rádio sem uso é superfície de ataque.

```bash
sudo cp /boot/firmware/config.txt /boot/firmware/config.txt.bak
sudo tee -a /boot/firmware/config.txt >/dev/null <<'EOF'

[all]
# Pi no cabo: sem rádio.
dtoverlay=disable-wifi
dtoverlay=disable-bt
EOF
sudo reboot
```

O kernel de páginas de 16K, padrão do Pi 5, fica como está. Se um container
cair com `Unsupported system page size`, veja a seção 10.

### 1.3 Pacotes

```bash
sudo apt install -y ufw age rclone unattended-upgrades apt-listchanges git curl
```

O UFW mais novo para o seu sistema é o do repositório do Debian, e ele vem com
o `full-upgrade`. Não instale o UFW de outra fonte.

### 1.4 Clonar o fork

O fork é público: o clone não precisa de chave nem de senha.

```bash
sudo install -d -o "$USER" -g "$USER" /opt/securo
git clone -b deploy https://github.com/ZornErick/securo.git /opt/securo
cd /opt/securo && git describe --tags --match 'v[0-9]*'   # ex.: v0.24.0-8-g...: a release + os commits do deploy
```

Os scripts acham a pasta sozinhos; só o serviço do backup
(`host/securo-backup.service`) e os comandos deste guia usam `/opt/securo`. Em
outro lugar, ajuste os dois.

### 1.5 SSH só com chave

No **PC**, crie uma chave só para o Pi (se `ssh-copy-id` disser "No identities
found", é porque ainda não existe nenhuma). Este guia a chama de `pi`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/pi -C "pc -> pi"    # defina uma senha para a chave
ssh-copy-id -i ~/.ssh/pi.pub USUARIO@IP_DO_PI         # pede a senha do usuário do Pi uma última vez
```

O SSH só oferece sozinho chaves de nome padrão (`id_ed25519`, `id_rsa`...).
Para ele usar a `pi`, crie uma entrada em `~/.ssh/config`, que também encurta o
comando para `ssh pi`:

```bash
cat >> ~/.ssh/config <<'EOF'
Host pi
  HostName IP_DO_PI
  User USUARIO
  IdentityFile ~/.ssh/pi
  IdentitiesOnly yes
EOF
chmod 600 ~/.ssh/config
ssh -o PasswordAuthentication=no pi 'echo chave ok'    # tem de funcionar só com a chave
```

- A senha da chave protege o arquivo se alguém copiá-lo do PC. Para não
  digitá-la a cada conexão: `eval "$(ssh-agent -s)" && ssh-add ~/.ssh/pi`, uma
  vez por sessão do terminal.
- A `pi.pub` é pública e pode ficar onde está (dá para recriá-la com
  `ssh-keygen -y -f ~/.ssh/pi`). A `pi`, privada, não pode se perder: sem senha
  no SSH, ela é o único jeito de entrar. Guarde uma cópia no gerenciador de
  senhas.
- Uma chave criada no WSL não serve ao PowerShell do Windows, e vice-versa.

Só depois de ver `chave ok`, no Pi. **Copie os comandos exatamente como
estão:** `SEU_USUARIO` é o texto que existe no arquivo, e o `$USER` o próprio
shell troca pelo seu usuário. Não substitua nenhum dos dois.

```bash
cd /opt/securo
sed "s/SEU_USUARIO/$USER/" deploy/raspberry-pi/host/sshd-hardening.conf \
  | sudo tee /etc/ssh/sshd_config.d/10-securo-hardening.conf >/dev/null
sudo sshd -t && sudo systemctl reload ssh
sudo sshd -T | grep -Ei '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|allowusers) '
```

A última linha tem de mostrar `allowusers` seguido do **seu** usuário. Se
mostrar `allowusers SEU_USUARIO`, ninguém consegue abrir sessão nova: **não
feche a sessão atual** e corrija nela mesma:

```bash
sudo sed -i "s/^AllowUsers SEU_USUARIO$/AllowUsers $USER/" /etc/ssh/sshd_config.d/10-securo-hardening.conf
sudo sshd -t && sudo systemctl reload ssh
```

Teste numa **segunda** sessão (`ssh pi 'echo chave ok'`) antes de fechar a
primeira. No roteador, reserve um IP fixo para o Pi (reserva de DHCP).

### 1.6 sudo pedindo senha (recomendado)

O Raspberry Pi OS costuma dar `sudo` sem senha ao primeiro usuário: aí quem
pegar a sua chave SSH vira root. Confirme que você sabe a senha (`passwd` para
trocar) e, com uma sessão root aberta à parte (`sudo -i`):

```bash
sudo grep -rl NOPASSWD /etc/sudoers.d/
sudo visudo -f /etc/sudoers.d/<arquivo encontrado>   # troque "NOPASSWD: ALL" por "ALL"
```

Teste em outra sessão com `sudo -k; sudo true`: tem de pedir a senha.

### 1.7 UFW

Descubra a sua rede: `ip -4 -br addr` mostra algo como `eth0 UP 192.168.0.9/24`,
e a rede é `192.168.0.0/24` (o último número vira 0).

```bash
sudo /opt/securo/deploy/raspberry-pi/host/ufw.sh SUA_REDE/24
```

O script nega toda entrada, libera SSH (com limite de tentativas) só da sua
rede e do link-local IPv6, e mantém a saída livre. Ele se recusa a rodar se você
estiver numa sessão SSH vinda de fora dessa rede.

O Docker grava regras próprias no iptables, e uma porta publicada por ele
**passa por fora do UFW**. Por isso o `.env` do Pi publica o frontend e o
backend só em `127.0.0.1`. Nunca use `0.0.0.0` neles.

### 1.8 Atualizações automáticas de segurança

```bash
sudo dpkg-reconfigure -plow unattended-upgrades    # responda Sim
```

Isso cobre o repositório de segurança do Debian. Kernel, firmware e pacotes da
Raspberry Pi e do Docker ficam para uma rotina mensal:
`sudo apt update && sudo apt full-upgrade -y && sudo rpi-eeprom-update -a`,
seguida de `sudo reboot`.

### 1.9 Poupar o microSD

```bash
sudo install -D -m 644 /opt/securo/deploy/raspberry-pi/host/journald-securo.conf \
  /etc/systemd/journald.conf.d/securo.conf
sudo systemctl restart systemd-journald
grep -E '\s/\s' /etc/fstab        # a linha de / deve ter noatime
```

O swap já é zram (na RAM). Com o banco no Neon e o Redis sem disco, sobram
poucas gravações: logs (com limite) e o sistema. Use a fonte oficial de 27 W e,
se puder, um nobreak: queda de energia é a causa mais comum de cartão corrompido.

### 1.10 Docker

O Docker já está instalado. Confira:

```bash
docker --version; docker compose version
dpkg -l | grep -E 'docker|containerd|podman' | awk '{print $2, $3}'
sudo docker ps -a
```

- **Compose 2.24.4 ou mais novo é obrigatório**: o override usa `!override`.
  Se a versão for menor ou o `docker compose` não existir, instale o Docker do
  repositório oficial:

  ```bash
  sudo apt remove -y docker.io docker-compose docker-doc podman-docker containerd runc || true
  sudo install -m 0755 -d /etc/apt/keyrings
  sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  sudo chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    | sudo tee /etc/apt/sources.list.d/docker.list
  sudo apt update
  sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  ```

- **Logs e privilégios:** rotação de logs, `live-restore` e
  `no-new-privileges`. Se já existir um `/etc/docker/daemon.json`
  (`sudo cat /etc/docker/daemon.json`), não o substitua: junte as chaves à mão,
  mantendo a rotação de logs que ele já tiver. Uma linha `"dns"` apontando para
  um serviço que não existe mais (um Pi-hole desinstalado, por exemplo) deve
  sair: sem ela, os containers usam o mesmo DNS do Pi.

  ```bash
  sudo install -m 644 /opt/securo/deploy/raspberry-pi/host/daemon.json /etc/docker/daemon.json
  sudo systemctl restart docker
  sudo docker info --format '{{.LoggingDriver}} live-restore={{.LiveRestoreEnabled}}'   # local live-restore=true
  ```

- **Grupo docker:** quem está nele é root sem senha. Os scripts e este guia
  usam `sudo docker`. Se `groups` listar `docker`, considere
  `sudo gpasswd -d $USER docker`.

- **Restos de testes:** este deploy se chama `securo`, como qualquer teste
  anterior com o compose do Securo. Volumes e rede de um teste seriam
  **reaproveitados** (os anexos de teste apareceriam na produção, e uma rede
  `securo_default` com outra faixa de endereços impede a subida). Se o
  comando abaixo listar algo e for só teste, apague antes da primeira subida:

  ```bash
  sudo docker volume ls -q | grep '^securo_'; sudo docker network ls --format '{{.Name}}' | grep '^securo_'
  sudo docker volume ls -q | grep '^securo_' | xargs -r sudo docker volume rm
  sudo docker network rm securo_default securo_plugins 2>/dev/null || true
  ```

---

## 2. Roteador e rede

- Nenhum redirecionamento de porta e nenhuma DMZ: o túnel não precisa.
- **UPnP desligado**: com ele, qualquer aparelho da casa abre portas sozinho.
- WPS desligado, senha de administrador forte, administração remota desligada,
  firmware atualizado.
- Reserva de DHCP para o Pi.
- Se houver rede de convidados, ponha nela os aparelhos IoT (TV, câmeras).
- Depois da primeira subida, de outro computador da rede: `nmap -p- IP_DO_PI`
  deve mostrar **só a 22**.

---

## 3. Cloudflare

Ative o 2FA na conta da Cloudflare (de preferência com passkey) e na do
registro do domínio: quem entra nelas desliga o Access. Os nomes dos menus
mudam com o tempo; os passos continuam.

### 3.1 Domínio

Registre o domínio (o Cloudflare Registrar cobra o preço de custo; `.com.br` é
no registro.br, apontando os nameservers para a Cloudflare depois) e adicione o
site no plano Free. Ajustes:

- SSL/TLS → Edge Certificates: **Always Use HTTPS** e **Minimum TLS 1.2**.
  HSTS só depois que tudo estiver funcionando.
- Speed → Optimization: **Rocket Loader desligado** (ele reescreve o JavaScript
  e pode quebrar o app).
- DNS: nenhum registro A/AAAA para o IP da sua casa. O túnel cria o CNAME.

### 3.2 Access primeiro, túnel depois

O Access é criado **antes** do hostname do túnel: assim o endereço nunca fica
no ar sem proteção.

1. Zero Trust (one.dash.cloudflare.com): escolha o nome da equipe e o plano Free.
2. **Adicione o One-time PIN.** Desde junho de 2026, organizações novas não vêm
   com ele: o login padrão é o "Cloudflare identity provider", que por padrão
   só aceita membros da sua conta da Cloudflare, e não é o caso do seu irmão
   nem da sua namorada. Vá em **Integrations → Identity providers → Add new
   identity provider → One-time PIN** e salve. (Em organizações antigas, ficava
   em Settings → Authentication.)
3. **Access controls → Applications → Create new application → Public DNS**
   (o endereço público no seu DNS). As outras opções servem a outros casos:
   "Private destinations" é rede privada pelo app WARP, "Workers" protege apps
   do Cloudflare Workers e "Service auth" é acesso de máquinas por token. Em
   painéis anteriores, a mesma escolha se chamava "Self-hosted and private" ou
   "Self-hosted":
   - nome `Securo`, domínio `securo.example.com`, caminho vazio;
   - duração da sessão: 24 h a 1 semana. O app pede login a cada 24 h de
     qualquer jeito;
   - policy `Família`: Action **Allow**, Include → **Emails** → os 3 e-mails.
     **Não** use "Login Methods → One-time PIN" como regra de inclusão: ela
     libera qualquer pessoa que receba um código, ou seja, qualquer e-mail;
   - Authentication → Identity:
     - "Accept all available identity providers": **desligado**;
     - "Choose available identity providers": **só One-time PIN**;
     - "Apply instant authentication": opcional. Com um só método, ele pula a
       tela de escolha e leva direto ao campo de e-mail;
     - "Authenticate with Cloudflare One Client": **desligado** (é para quem
       usa o app WARP em cada aparelho);
     - a aba MFA fica como está.

### 3.3 Túnel

1. Networks → Tunnels → **Create a tunnel** → Cloudflared → nome `securo-pi`.
2. Em "Install connector", escolha **Docker** e guarde só o token (o texto
   depois de `--token`): ele vai para `CLOUDFLARED_TUNNEL_TOKEN` quando você
   montar o `.env` (7.1). Não rode o comando do painel: o cloudflared sobe pelo
   compose.
3. Public hostname: subdomínio `securo`, domínio `example.com`, caminho vazio,
   Service **HTTP**, URL **`frontend:8080`**.
4. Depois da subida (seção 7), o túnel aparece como **Healthy**.

Teste numa janela anônima: o endereço deve pedir o e-mail da Cloudflare antes
de mostrar o Securo.

---

## 4. Banco de dados no Neon

1. Crie a conta em <https://neon.com> e ative o 2FA. A conta do Neon dá acesso
   a todos os dados.
2. **New project**: nome `securo`, **Postgres 17**, região **AWS São Paulo
   (sa-east-1)**.
3. No branch principal → Computes → Edit: tamanho mínimo e máximo **0,25 CU**.
   Isso trava o consumo de horas de CPU do plano grátis (100 por mês).
4. Databases → **New database** `securo`, com o dono padrão (`neondb_owner`).
5. **Connect**: escolha o banco `securo` e **desligue "Connection pooling"**. A
   conexão direta evita o PgBouncer, que no modo do Neon atrapalha o driver do
   app. Copie a string:

   ```
   postgresql://neondb_owner:npg_xxx@ep-xxx.sa-east-1.aws.neon.tech/securo?sslmode=require&channel_binding=require
   ```

   Para o `.env` (que você monta na 7.1), troque o começo por
   `postgresql+asyncpg://` e o final por `?ssl=require`:

   ```
   SECURO_DATABASE_URL=postgresql+asyncpg://neondb_owner:npg_xxx@ep-xxx.sa-east-1.aws.neon.tech/securo?ssl=require
   ```

6. No primeiro mês, acompanhe o consumo em Usage. O banco dorme depois de 5
   minutos parado e acorda na primeira conexão; a primeira tela depois de um
   tempo parado demora 1 ou 2 segundos a mais. Uma aba do app aberta e
   **visível** consulta a API a cada minuto e mantém o banco acordado (abas em
   segundo plano param).

---

## 5. Pluggy (MeuPluggy)

1. Em <https://dashboard.pluggy.ai>, crie a conta, habilite o conector
   **MeuPluggy** e crie uma aplicação de desenvolvimento. Guarde o Client ID e
   o Client Secret: eles vão para `PLUGGY_CLIENT_ID` e `PLUGGY_CLIENT_SECRET`
   no `.env` (7.1). Uma aplicação serve às três pessoas.
2. Cada pessoa cria a própria conta em <https://meu.pluggy.ai> e conecta lá os
   próprios bancos. Uma fonte de terceiros fala em até 5 conexões grátis por
   pessoa: confira no MeuPluggy.
3. No Securo, cada pessoa, no **próprio** workspace: Contas → Conectar banco →
   Pluggy → **MeuPluggy**, entrando com a conta do meu.pluggy.ai.

O MeuPluggy atualiza os dados uma vez por dia e recusa o refresh sob demanda.
O Securo só relê o que o Pluggy já tem, e no log do worker aparece
`Pluggy refresh rejected for item ...` em nível INFO. É esperado.

---

## 6. Backups: age + Cloudflare R2

O backup do app (menu do usuário) é **por workspace** e não inclui contas,
senhas, 2FA, configurações nem a `SECRET_KEY`. O `backup.sh` guarda a
instância inteira: banco (copiado do Neon), anexos e `.env`, num arquivo
cifrado.

### 6.1 Chave age (no PC, não no Pi)

```bash
sudo apt install -y age                  # no Ubuntu/WSL; versões 1.x são compatíveis entre si
age-keygen -o securo-backup-key.txt      # mostra "Public key: age1..."
```

Guarde o **conteúdo** do arquivo (a linha `AGE-SECRET-KEY-...` é a chave
privada) no seu gerenciador de senhas, e uma segunda cópia offline. Depois
apague o arquivo do PC com `shred -u securo-backup-key.txt`. Só a chave
**pública** (`age1...`; para vê-la de novo, `age-keygen -y securo-backup-key.txt`)
vai para `PI_BACKUP_AGE_RECIPIENT` no `.env` (7.1). Sem a chave privada não há
restauração. Quando um passo deste guia usar `securo-backup-key.txt`, recrie o
arquivo a partir do gerenciador de senhas e apague-o de novo ao terminar.

### 6.2 Bucket no R2

1. Cloudflare → R2: ative (pode pedir um meio de pagamento; o uso fica na
   franquia grátis) e crie o bucket `securo-backups`.
2. Bucket → Settings → Object lifecycle rules → nova regra:
   - prefixo `raspberry-pi/` (com a barra);
   - **Delete uploaded objects after** 90 dias;
   - **Abort incomplete multipart uploads after** 7 dias;
   - **Transition to Infrequent Access** desmarcado: essa classe cobra leitura
     e fica fora da franquia grátis.
3. Token: Storage & databases → R2 → Overview → **API Tokens** (ou
   "{} API" → **Manage API tokens**) → **Create Account API token**:
   - permissão **Object Read & Write**;
   - **Apply to specific buckets only** → `securo-backups`;
   - TTL **Forever**, sem filtro de IP (o IP de casa muda).

   A tela final mostra o **Access Key ID**, o **Secret Access Key** (só
   aparece uma vez) e o endpoint `https://<ACCOUNT_ID>.r2.cloudflarestorage.com`.
   Guarde os três no gerenciador de senhas; eles vão para o `rclone.conf` (6.3),
   não para o `.env`.
4. Opcional: uma trava do bucket (bucket lock) impede que alguém com acesso ao
   Pi apague os backups antes do prazo.

### 6.3 rclone no Pi (como root, que é quem roda o backup)

```bash
sudo install -d -m 700 /root/.config/rclone
sudo tee /root/.config/rclone/rclone.conf >/dev/null <<'EOF'
[r2-securo]
type = s3
provider = Cloudflare
access_key_id = COLE_AQUI
secret_access_key = COLE_AQUI
endpoint = https://ACCOUNT_ID.r2.cloudflarestorage.com
region = auto
acl = private
no_check_bucket = true
EOF
sudo chmod 600 /root/.config/rclone/rclone.conf
sudo rclone ls r2-securo:securo-backups      # sem erro = credenciais certas
```

### 6.4 Timer diário (depois da primeira subida)

**Pule esta seção por enquanto e volte a ela no fim da 7.6.** O backup precisa
do `.env` preenchido, do banco no Neon e do app no ar. Rodado antes, ele fica
um tempo tentando falar com o banco ou baixando imagens e depois falha. Se você
já rodou e ele está demorando: `sudo systemctl stop securo-backup.service` e
`sudo systemctl disable --now securo-backup.timer`.

```bash
sudo install -m 644 /opt/securo/deploy/raspberry-pi/host/securo-backup.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now securo-backup.timer
systemctl list-timers securo-backup.timer
sudo systemctl start securo-backup.service          # um backup agora, pelo systemd
journalctl -u securo-backup -n 30 --no-pager        # deve terminar em "Pronto:", sem erro de envio
```

O timer roda todo dia entre 03:30 e 03:50 (o minuto é sorteado). O teste pelo
systemd importa: é um ambiente diferente do `sudo` no terminal.

---

## 7. Primeira subida: checklist

### 7.1 `.env`

```bash
cd /opt/securo
cp deploy/raspberry-pi/.env.pi.example .env && chmod 600 .env
sed -i "s|^SECRET_KEY=.*|SECRET_KEY=$(openssl rand -hex 32)|" .env
nano .env
```

Preencha `SECURO_DATABASE_URL`, `FRONTEND_URL`, `CLOUDFLARED_TUNNEL_TOKEN`,
`PLUGGY_CLIENT_ID`, `PLUGGY_CLIENT_SECRET` e `PI_BACKUP_AGE_RECIPIENT`.
Confira `SECURO_TAG` contra `git describe --tags --match 'v[0-9]*'` (`v0.24.0-...` → `0.24.0`) e
se há cloudflared mais novo que `CLOUDFLARED_VERSION`. Depois:

```bash
grep -nE '^[^#].*(PREENCHER|GERAR_NO_PI|example\.com)' .env   # não pode sobrar nada
grep -qE '^SECURO_DATABASE_URL=postgresql\+asyncpg://[^?]+\?ssl=require$' .env \
  && echo "URL do banco ok" \
  || echo "URL do banco fora do formato: postgresql+asyncpg://...?ssl=require (sem sslmode, sem channel_binding)"
sudo docker compose config -q && echo "compose ok"
sudo docker compose config --services       # sem "db": o banco é o Neon
sudo docker compose config | grep -E 'TRUSTED_PROXY_|REGISTRATION_ENABLED|BANK_SYNC|REQUIRE_SECRET_KEY|FRONTEND_URL|image:'
```

### 7.2 Subir

```bash
sudo docker compose pull
sudo docker compose up -d
sudo docker compose ps -a                  # migrate "Exited (0)" = chegou ao Neon; o resto running/healthy
sudo docker compose logs cloudflared | grep -i 'registered tunnel connection'
curl -s http://127.0.0.1:3000/api/health
curl -s http://127.0.0.1:3000/api/admin/registration-status    # {"enabled":false}
sudo docker stats --no-stream
```

Se o `migrate` falhar, veja `sudo docker compose logs migrate`: em geral é a
`SECURO_DATABASE_URL` (começo `postgresql+asyncpg://`, final `?ssl=require`,
endereço sem `-pooler`).

### 7.3 Contas

1. **Sem demora**, abra `https://securo.example.com`. Sem nenhuma conta, o app
   leva à configuração inicial (`/setup`), aberta a quem chegar primeiro; o
   Access garante que só vocês chegam. Crie a sua conta (vira admin), com idioma
   pt-BR e moeda BRL.
2. Admin Settings: fuso **America/Sao_Paulo** (o `TZ` do `.env` não chega aos
   containers). O registro aparece desligado; não precisa mexer.
3. Admin → Usuários → adicionar as outras duas contas, **não** admin, com senha
   temporária (`openssl rand -base64 18`) enviada por mensagem temporária.
4. Cada pessoa entra e troca a senha. Não existe recuperação de acesso nesta
   configuração (e-mail desligado; o admin não redefine senha nem 2FA de
   ninguém): cada um guarda a senha num gerenciador de senhas.

### 7.4 Bancos e sincronização

1. Cada pessoa conecta o MeuPluggy (seção 5).
2. Contas e transações aparecem logo depois de conectar.
3. A sincronização automática roda a cada 1–2 h. Horas depois, a data da última
   sincronização da conexão deve mudar, e
   `sudo docker compose logs --since 3h celery-worker | grep -iE 'pluggy|sync'`
   deve mostrar as rodadas sem erro (fora o `refresh rejected` esperado).

### 7.5 O IP real chega ao backend

O app não grava IP de login. O IP resolvido serve aos limites de tentativas e
ao registro de ações de admin. Para testar:

1. Veja o seu IP público (por exemplo, em <https://ifconfig.me>).
2. Faça login pela Cloudflare e, no Pi, logo em seguida:

   ```bash
   sudo docker compose exec redis redis-cli --scan --pattern 'rate_limit:*'
   ```

   A chave do login termina com **o seu IP público**. Se terminar com
   `172.30.10.x` ou `unknown`, os valores de `TRUSTED_PROXY_HOPS` e
   `TRUSTED_PROXY_NETWORKS` não batem com a cadeia. Pelo túnel SSH (porta local
   `127.0.0.1:3000`) a chave sai `unknown`, e isso é o esperado.
3. Repita pelo 4G do celular: aparece outra chave, com outro IP.

### 7.6 Backup e restauração de teste

```bash
sudo /opt/securo/deploy/raspberry-pi/scripts/backup.sh
sudo ls -lh /var/backups/securo
sudo rclone ls r2-securo:securo-backups/raspberry-pi
```

Teste a restauração **no PC**, nunca em cima da produção (precisa de Docker no
PC). Baixe o arquivo pelo painel da Cloudflare (R2 → `securo-backups` →
`raspberry-pi/` → o arquivo → Download): ele está cifrado, então baixá-lo não
expõe nada. Recrie `securo-backup-key.txt` a partir do gerenciador de senhas e:

```bash
mkdir teste && age -d -i securo-backup-key.txt securo-XXXX.tar.age | tar -C teste -xf -
cat teste/metadata.txt
docker run -d --name securo-restore-test -e POSTGRES_PASSWORD=teste pgvector/pgvector:pg17
sleep 10
docker exec securo-restore-test createdb -U postgres securo
docker exec -i securo-restore-test pg_restore -U postgres -d securo --no-owner --no-privileges < teste/db.dump
docker exec securo-restore-test psql -U postgres -d securo -c 'select count(*) from users; select count(*) from transactions;'
docker rm -f securo-restore-test && rm -rf teste securo-backup-key.txt
```

Repita de vez em quando: backup sem restauração testada é só esperança. Por
fim, ative o timer (seção 6.4).

---

## 8. Atualizar e voltar atrás

**Nunca dê `git pull` nem `docker compose pull` direto no Pi.** O `update.sh`
mantém o código, as imagens e o banco em sincronia.

### 8.1 Fase 1: imagens oficiais

Leia as notas da release (<https://github.com/securo-finance/securo/releases>).
No PC:

```bash
git fetch upstream --tags
git switch deploy
git merge v0.25.0          # a release nova; deploy continua sendo release + pasta de deploy
git push origin deploy && git push origin --tags    # a tag também: o update.sh confere a versão por ela
```

Não use o "Sync fork" do GitHub no `deploy`: ele traz o `main` do oficial, não
a release.

No Pi:

```bash
sudo /opt/securo/deploy/raspberry-pi/scripts/update.sh --tag 0.25.0
```

O script:
1. Faz um backup cifrado com o app no ar.
2. Faz checkout do `origin/deploy` e baixa as imagens novas, ainda com o app no
   ar. Se falhar aqui, nada mudou.
3. Confere se a `--tag` é a release que está no `deploy`. Se você esqueceu o
   merge, ele avisa antes de mexer em qualquer coisa.
4. Para o app e faz um `pg_dump` local, sem criptografia, só para o rollback.
5. Troca `SECURO_TAG` e sobe. O `migrate` atualiza o banco antes de tudo.
6. Espera o backend ficar healthy, o worker e o beat rodando e o `/api/health`
   responder pelo nginx.
7. Se a versão nova não subir: volta o checkout e a tag, **restaura o banco**
   (recria o schema `public` a partir do dump, numa transação só) e sobe a
   versão anterior.
8. No fim, com ou sem rollback, apaga o dump sem criptografia. Ele só fica se o
   próprio rollback falhar, porque aí é a cópia mais recente do banco.
9. Depois de uma atualização bem-sucedida, apaga as imagens de versões antigas
   (`prune-images.sh`) e mantém a atual e a anterior, para um rollback manual
   nos primeiros dias não precisar baixar nada.

O Pi fica com `HEAD` destacado (detached) no commit implantado. É normal.

Para atualizar o cloudflared, troque `CLOUDFLARED_VERSION` no `.env` e rode
`sudo docker compose up -d cloudflared`. A imagem antiga sai na próxima limpeza.

### Liberar espaço: imagens de versões antigas

Cada versão do Securo ocupa ~1,4 GB no microSD. O `update.sh` já limpa depois
de cada atualização, mas você pode rodar a limpeza quando quiser (por exemplo,
depois da primeira subida, para apagar a 0.23.0 que o backup de teste baixou):

```bash
sudo /opt/securo/deploy/raspberry-pi/scripts/prune-images.sh --dry-run   # só mostra o que sairia
sudo /opt/securo/deploy/raspberry-pi/scripts/prune-images.sh             # apaga
sudo docker system df                                                    # espaço usado pelas imagens
```

Ele apaga só imagens do Securo (oficiais e do fork) e do cloudflared que não
sejam a versão atual (`SECURO_TAG`, `CLOUDFLARED_VERSION`) nem uma passada com
`--keep TAG`. Imagens em uso por um container nunca saem; Redis e `pgtools`
ficam. Uma versão apagada que voltar a ser necessária é baixada de novo do GHCR.

### Antes de qualquer restauração: a chave e o backup no Pi

A chave privada vai só para a RAM do Pi (`/dev/shm`) e é apagada no fim. Do
PC, depois de recriar `securo-backup-key.txt` a partir do gerenciador de
senhas:

```bash
scp securo-backup-key.txt pi:/dev/shm/k.txt && rm securo-backup-key.txt
```

Os backups locais ficam em `/var/backups/securo` por 7 dias. Para um mais
antigo, ou num Pi novo, baixe-o pelo painel do R2 e copie para o Pi:
`scp securo-XXXX.tar.age pi:/tmp/`.

### 8.2 Voltar atrás dias depois de uma atualização

Use o backup `-pre-update` daquela atualização. Isso perde o que foi lançado
depois dele:

```bash
cd /opt/securo
sudo docker compose stop frontend celery-beat celery-worker backend
git checkout --detach <commit anterior>       # git_commit no metadata.txt do backup pre-update
sed -i 's|^SECURO_TAG=.*|SECURO_TAG=<tag anterior>|' .env
sudo deploy/raspberry-pi/scripts/restore.sh /var/backups/securo/securo-<data>-pre-update.tar.age --identity /dev/shm/k.txt
shred -u /dev/shm/k.txt
```

### 8.3 Pi novo (o banco no Neon continua inteiro)

Prepare o Pi (seções 1 e 6.3) e clone o fork. Com a chave em `/dev/shm/k.txt` e
o backup mais recente em `/tmp`, ponha o código na versão do backup e restaure
o `.env` e os anexos. O banco não é tocado:

```bash
cd /opt/securo
age -d -i /dev/shm/k.txt /tmp/securo-XXXX.tar.age | tar -xO metadata.txt     # veja git_commit
git checkout --detach <git_commit>
sudo deploy/raspberry-pi/scripts/restore.sh /tmp/securo-XXXX.tar.age --identity /dev/shm/k.txt --with-env --skip-db
shred -u /dev/shm/k.txt && rm /tmp/securo-XXXX.tar.age
```

Depois, ligue de novo o timer do backup (seção 6.4).

### 8.4 Banco perdido (projeto do Neon apagado ou corrompido)

Crie um projeto novo (seção 4) e ponha a nova URL em `SECURO_DATABASE_URL` no
`.env`. Com a chave em `/dev/shm/k.txt`, restaure o último backup, sem
`--skip-db`:

```bash
cd /opt/securo
sudo deploy/raspberry-pi/scripts/restore.sh /var/backups/securo/securo-XXXX.tar.age --identity /dev/shm/k.txt
shred -u /dev/shm/k.txt
```

---

## 9. Futuro

### 9.1 Imagens do seu fork (fase 2)

O workflow `.github/workflows/pi-images.yml` builda backend e frontend para
arm64 num runner arm64 nativo a cada push no branch `deploy` e publica
`ghcr.io/zornerick/securo-{backend,frontend}:sha-<commit>` (o GHCR usa o nome em minúsculas).

1. Dispare a primeira build com um push no `deploy` (com as Actions já
   ativadas, seção 0). Se não houver mudança para enviar, um commit vazio
   serve:

   ```bash
   git switch deploy && git commit --allow-empty -m "ci: imagens do Pi" && git push origin deploy
   ```

   O botão "Run workflow" não aparece: ele só existe para workflows que estão
   no branch padrão do fork (o `main`). Para repetir uma build, use "Re-run
   jobs" na execução.
2. Em Packages, abra `securo-backend` e `securo-frontend` → Package settings →
   **Change visibility → Public**. O código já é público e a imagem não leva
   segredo; pública, o Pi baixa sem token.
3. No `.env` do Pi (o nome vai em minúsculas, `zornerick`, porque o GHCR não
   aceita maiúsculas):

   ```
   SECURO_BACKEND_IMAGE=ghcr.io/zornerick/securo-backend
   SECURO_FRONTEND_IMAGE=ghcr.io/zornerick/securo-frontend
   SECURO_TAG_FROM_COMMIT=true
   ```

4. A partir daí: push no `deploy` → workflow verde → `sudo .../update.sh`, sem
   `--tag`.

### 9.2 Webhook do Pluggy

O endpoint entra pelo mesmo túnel e pelo nginx (`/api/...`). No Access, crie uma
**segunda aplicação** só para aquele caminho. Duas opções, a decidir quando o
endpoint existir:

- **Service Auth:** a aplicação aceita um service token do Access, que o Pluggy
  envia pelo campo `headers` do webhook (`CF-Access-Client-Id` e
  `CF-Access-Client-Secret`).
- **Bypass** só naquele caminho, com um header secreto validado pelo app.

Nas duas, o app também valida o header secreto.

### 9.3 Telegram (com o Neon)

Hoje não há canal de notificação fora do app, e por isso nenhuma tarefa de
entrega roda. Quando um canal é registrado (o Telegram do fork), o Securo passa
a agendar uma tarefa que roda **a cada minuto** e consulta o banco. Com o Neon,
isso manteria o banco sempre acordado e estouraria as 100 horas do plano
grátis. No fork, ao criar o canal, dispare a entrega na hora em que a
notificação é criada, depois de a transação ser confirmada, e tire do
`worker.py` o agendamento de cada minuto (detalhes na seção 4.8 do
EXPLICACAO.md). As variáveis novas (token do bot) precisam ser repassadas no
`x-backend-env` do compose do fork, com os valores no `.env`.

---

## 10. Problemas comuns

| Sintoma | Causa provável e o que fazer |
|---|---|
| Erro 1033/502 da Cloudflare | Túnel ou app parado: `sudo docker compose ps -a` e `sudo docker compose logs --tail 50 cloudflared frontend backend` |
| `migrate` sai com erro | `sudo docker compose logs migrate`. Quase sempre a `SECURO_DATABASE_URL` (seção 4, passo 5). O erro mais comum: terminar em `?sslmode=require` (a forma que o Neon mostra) em vez de `?ssl=require`. O backup funciona com qualquer uma das duas; o app só com `ssl=` |
| Primeira tela lenta depois de um tempo parado | O Neon estava dormindo; acorda em 1 ou 2 segundos. Normal |
| App todo com erro de banco no fim do mês | Acabaram as horas do Neon. Veja Usage no painel. Abas do app abertas e visíveis o dia todo consomem, e, no futuro, um canal de notificação com a entrega a cada minuto (seção 9.3) |
| `pg_dump: server version mismatch` no backup | O Postgres do Neon é mais novo que `PI_PG_CLIENT_IMAGE`; use a mesma versão principal (ex.: `postgres:18-alpine`) |
| O app aberto há horas começa a dar erro de rede | A sessão do Access expirou; recarregue a página |
| "Instalar app" (PWA) não aparece | Pode ser o Access bloqueando o `manifest.json`, que o navegador busca sem cookies. Não testado; uma aplicação Bypass só para `/manifest.json` e os ícones resolve |
| Chave `rate_limit:...:unknown` ou `172.30.10.x` num login pela Cloudflare | Saltos ou rede de proxies errados. Confira a sub-rede: `sudo docker network inspect securo_default --format '{{(index .IPAM.Config 0).Subnet}}'` |
| Container cai com `Unsupported system page size` | Algum programa não aceita páginas de 16K. Troque para o kernel de 4K: acrescente `kernel=kernel8.img` na seção `[all]` de `/boot/firmware/config.txt`, reinicie e confirme `getconf PAGESIZE` = `4096` |
| `required variable ... is missing` | Falta um valor no `.env` (`SECURO_TAG`, `SECURO_DATABASE_URL`, `CLOUDFLARED_*`) |
| Backup falha no envio | `sudo rclone ls r2-securo:securo-backups` e `systemctl status securo-backup.service` |
| Pi inacessível pela Cloudflare | Pela rede local: `ssh -L 3000:127.0.0.1:3000 pi` e abra `http://localhost:3000` no PC |
