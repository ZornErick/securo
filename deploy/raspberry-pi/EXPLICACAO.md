# O deploy do Securo no Raspberry Pi, explicado

Este documento explica **por que** cada coisa do deploy existe e funciona do
jeito que funciona. Os comandos, na ordem de execução, estão no
[README.md](README.md); aqui está o raciocínio por trás deles.

1. [O objetivo e as restrições](#1-o-objetivo-e-as-restrições)
2. [A arquitetura em uma página](#2-a-arquitetura-em-uma-página)
3. [Cada peça e para que serve](#3-cada-peça-e-para-que-serve)
4. [Cada decisão, com o porquê e o que foi descartado](#4-cada-decisão-com-o-porquê-e-o-que-foi-descartado)
5. [Cada arquivo criado](#5-cada-arquivo-criado)
6. [O deploy do zero, passo a passo](#6-o-deploy-do-zero-passo-a-passo)
7. [Como o sistema funciona depois de pronto](#7-como-o-sistema-funciona-depois-de-pronto)
8. [As camadas de segurança](#8-as-camadas-de-segurança)
9. [Como o sistema poderia ser invadido](#9-como-o-sistema-poderia-ser-invadido)
10. [O que foi testado e o que só se valida em produção](#10-o-que-foi-testado-e-o-que-só-se-valida-em-produção)
11. [Riscos e limites conhecidos](#11-riscos-e-limites-conhecidos)
12. [Rotina de operação](#12-rotina-de-operação)
13. [Glossário](#13-glossário)

---

## 1. O objetivo e as restrições

**O que queremos:** o Securo rodando em casa, num Raspberry Pi 5, para três
pessoas, cada uma com a própria conta e os próprios dados, e os bancos
sincronizados sozinhos pelo Pluggy.

**As restrições que guiaram tudo:**

| Restrição | O que ela causou |
|---|---|
| Acessível de fora de casa, só pelas 3 pessoas | Cloudflare Tunnel + Cloudflare Access |
| Nenhuma porta aberta no roteador | O túnel sai do Pi para a Cloudflare; nada entra |
| Portas do app invisíveis até na rede local | Portas só em `127.0.0.1` |
| Segredos fora de arquivos versionados | `.env` só no Pi; o modelo versionado só tem placeholders |
| Nenhuma mudança no código do app | Tudo é configuração, scripts e documentação |
| Fork público, que pode ganhar código seu (Telegram, webhook) | Branch `deploy`, imagens arm64 pelo GitHub Actions, espaço para o webhook no Access |
| Poupar o microSD | Banco no Neon, Redis sem disco, logs com limite |
| Dados financeiros: nada pode se perder | Backup cifrado fora de casa e atualização com rollback |

---

## 2. A arquitetura em uma página

```
                 INTERNET
  ┌───────────┐
  │ Navegador │  (as 3 pessoas)
  └─────┬─────┘
        │ HTTPS
        ▼
  ┌──────────────────────────────┐
  │ CLOUDFLARE (borda)           │
  │ 1. DNS do seu domínio        │
  │ 2. HTTPS (o cadeado)         │
  │ 3. Access: só os 3 e-mails   │
  └─────┬────────────────────────┘
        │ pelo túnel (aberto PELO Pi)
════════╪══ roteador: nenhuma porta aberta ══
        ▼                       SUA CASA
  ┌──────────────────────────────┐
  │ RASPBERRY PI 5               │
  │ cloudflared                  │
  │   └▶ frontend (nginx)        │
  │        ├─ entrega o app      │
  │        └─ /api ▶ backend     │
  │ redis (só memória)           │
  │ celery-worker / celery-beat  │
  │ anexos (volume local)        │
  └─────┬───────────────┬────────┘
        │ SSL           │ HTTPS
        ▼               ▼
  ┌───────────┐   ┌────────────┐
  │ NEON      │   │ PLUGGY     │
  │ Postgres  │   │ (bancos)   │
  │ São Paulo │   └────────────┘
  └───────────┘
  backup diário ─▶ cifrado ─▶ R2
```

Quatro ideias resumem tudo:

1. **Nada entra; tudo sai.** O Pi abre as conexões (com a Cloudflare, o Neon, o
   Pluggy e o R2). Ninguém na internet consegue iniciar uma conexão com a sua
   casa.
2. **Duas portas de identidade antes dos dados:** o Access da Cloudflare e o
   login do próprio app.
3. **O Pi guarda pouco.** O banco está no Neon; no Pi ficam o app, os anexos e
   o `.env`. O cartão quase não é escrito.
4. **Tudo é reproduzível e reversível:** versões fixas, backup antes de
   qualquer mudança e rollback automático.

---

## 3. Cada peça e para que serve

### 3.1 O hardware e o sistema

| Peça | Por que está aqui |
|---|---|
| Raspberry Pi 5, 8 GB, ARM 64 bits | Liga 24 h gastando pouco. O app usa cerca de 1 GB |
| Raspberry Pi OS (Debian 13 "trixie") | Base estável, com correções de segurança do Debian |
| microSD de 64 GB | Guarda sistema, imagens, anexos e logs. Sem o banco, é pouco escrito |
| Kernel de páginas de 16K | O padrão do Pi 5, mantido (seção 4.26) |
| zram (2 GB) | Swap comprimida na RAM: não grava no cartão |
| Cabo de rede | Mais estável que Wi-Fi; Wi-Fi e Bluetooth ficam desligados |

### 3.2 Docker, containers e volumes

- **Imagem** é um pacote pronto e imutável com um programa dentro (o backend do
  Securo, o nginx, o Redis).
- **Container** é uma imagem rodando: um processo isolado, com os próprios
  arquivos. **Não é uma máquina virtual**: é o mesmo processo de sempre, só que
  separado do resto do sistema. Desempenho e escrita em disco são iguais aos de
  um programa instalado direto.
- **Volume** é uma pasta do disco do Pi, gerenciada pelo Docker, que sobrevive
  aos containers. "Container é efêmero" vale para os arquivos **dentro** dele;
  o que precisa durar mora num volume. Na atualização, os containers cuja
  imagem ou configuração mudou são apagados e recriados (os do app); os volumes
  continuam lá.
- **Docker Compose** descreve o sistema inteiro num arquivo: quais containers,
  em que ordem, com quais variáveis, redes e volumes.

O Securo é distribuído assim (imagens prontas no GHCR). O Pi não precisa de
Python, Node ou nginx instalados; atualizar é trocar a imagem, e voltar atrás é
voltar a imagem anterior.

### 3.3 Os containers que rodam no Pi

**`redis`: memória rápida e descartável.** Guarda:
- a **fila** do Celery (o beat e o backend põem tarefas, o worker as tira);
- os **contadores de tentativas** de login, 2FA e registro, por IP;
- dados de passagem do login com 2FA e caches curtos.

Aqui ele roda **sem gravar nada em disco**: se reiniciar, começa vazio e nada
de valor se perde.

**`migrate`: ajusta o esquema do banco e sai.** Cada versão do Securo pode
mudar a estrutura do banco; essas mudanças são as **migrations**, aplicadas
pelo **Alembic**. O `migrate` roda `alembic upgrade head` no Neon e termina.
Os outros serviços do app só sobem depois dele. Além disso, cada um confere, ao
subir, se o banco está exatamente na versão do código (`alembic current
--check-heads`) e se recusa a rodar se não estiver. Essa trava torna o rollback
seguro (seção 4.36).

**`backend`: a API.** Python (FastAPI, servido pelo uvicorn). Recebe os pedidos
do app, fala com o Neon e com o Redis e responde em `/api/health`. Publica a
porta 8000 só em `127.0.0.1`.

**`celery-worker`: o trabalho em segundo plano.** Sincroniza bancos, gera
recorrências, faz os backups agendados no app e avalia notificações. Roda 2
processos de trabalho.

**`celery-beat`: o relógio.** Não trabalha; só põe tarefas na fila no horário:

| Tarefa | Frequência |
|---|---|
| Sincronizar conexões bancárias | de hora em hora |
| Recorrências, faturas recorrentes, rendimento de ativos | de hora em hora |
| Backups agendados no app, avaliação de notificações | de hora em hora |
| Preços de mercado | 1× por dia |
| Câmbio | 2× por dia (sem chave da Open Exchange Rates, não faz nada) |

**`frontend`: o nginx, o proxy reverso** (seção 3.5). Entrega o app e repassa
`/api` ao backend. Escuta na porta 8080 dentro da rede Docker e é publicado no
Pi só em `127.0.0.1:3000`.

**`cloudflared`: o conector do túnel** (seção 3.4).

**`pgtools`: ferramentas do Postgres.** Não fica rodando. Os scripts de backup,
restauração e atualização criam um container dele para usar `pg_dump`,
`pg_restore` e `psql` contra o Neon, e ele some ao terminar.

**Desligados:**
- `db`: o Postgres local, substituído pelo Neon;
- `mcp-server`: agentes de IA;
- `plugins-runner` e `plugins-egress`: plugins.

Continuam descritos no compose, mas nunca sobem.

### 3.4 Cloudflare: Tunnel, Access e o cloudflared

**O que é o cloudflared.** Um **programa** da Cloudflare, de código aberto,
distribuído como um único executável; aqui roda como container. Ele faz quatro
coisas:

1. **Se identifica:** apresenta o token do túnel à Cloudflare ("sou o conector
   do túnel X da conta Y").
2. **Mantém as linhas abertas:** abre conexões de saída para a Cloudflare e as
   reabre sozinho se caírem.
3. **Atende os pedidos:** quando a Cloudflare manda um pedido por uma dessas
   linhas, ele o faz ao serviço configurado no painel (`http://frontend:8080`) e
   devolve a resposta pela mesma linha.
4. **Informa a saúde:** é isso que aparece como "Healthy" no painel.

Ele **não** guarda dados, **não** abre porta, **não** faz o HTTPS (isso é na
borda da Cloudflare) e **não** confere quem você é (isso é o Access).

**Como assim, "4 conexões de saída"?** Pense numa ligação telefônica.

- **Sem túnel:** alguém de fora teria de "ligar para a sua casa", o que exige
  um número público (porta aberta no roteador), e qualquer um no mundo poderia
  discar.
- **Com túnel:** o Pi liga para a Cloudflare e **fica na linha**. Quando um
  visitante chega à Cloudflare, ela fala o pedido pela linha já aberta, e o Pi
  responde por ela.

São 4 linhas ao mesmo tempo, com pelo menos 2 centrais diferentes da
Cloudflare: se uma cair, as outras atendem. É só redundância.

**Mas então a Cloudflare tem uma porta aberta?** Toda conexão tem duas pontas:

- **No Pi:** uma porta temporária, de saída, escolhida na hora.
- **Na Cloudflare:** a porta 7844, aberta **nos servidores dela**, que são
  públicos por natureza.

O seu roteador anota "conversa entre o Pi e a Cloudflare" e só deixa passar
pacotes **daquela conversa, daquele endereço**. É o mesmo que acontece quando
você abre qualquer site. Ninguém mais entra por ali. A consequência: tudo o que
a Cloudflare mandar pelo túnel chega ao nginx, então a segurança passa a
depender da sua conta da Cloudflare (seção 9).

**O que é o Access.** Pense num prédio:

- **Access** é o **porteiro na calçada** (fica na Cloudflare, longe da sua
  casa), com a lista dos 3 e-mails.
- **Tunnel** é um **corredor privado**, construído de dentro do apartamento
  até a portaria.

O caminho de um acesso:
1. O visitante chega à portaria (Cloudflare).
2. O porteiro pergunta: "tem crachá?" O crachá é um cookie assinado pela
   Cloudflare.
3. Sem crachá, ele pede o e-mail. Se não está na lista, a pessoa é barrada ali
   mesmo e o pedido **nunca chega ao Pi**.
4. Na lista, chega um código por e-mail. Com o código certo, a pessoa ganha o
   crachá, válido pelo tempo configurado.
5. Com crachá, o pedido segue pelo corredor até o Pi.

Por isso uma falha de segurança no app não é explorável por estranhos: eles nem
chegam à porta.

### 3.5 O que é um proxy reverso (o papel do nginx)

**Proxy** é um intermediário que faz pedidos em nome de outro.

- O **proxy comum** representa **quem pede**. Exemplo: o proxy de uma empresa
  por onde os funcionários acessam a internet; o site vê o proxy, não o
  funcionário.
- O **proxy reverso** representa **quem responde**. Você acha que fala com "o
  site", mas fala com um porteiro na frente dele, que decide qual servidor
  interno atende, repassa o pedido e devolve a resposta.

**Analogia:** o garçom de um restaurante.
1. Você pede ao garçom; nunca entra na cozinha.
2. Ele sabe para onde levar cada item: bebida para o bar, prato para a cozinha
   (**roteamento**).
3. O que já está pronto, como pão e água, ele traz na hora (**arquivos
   estáticos**).
4. Ele anota "mesa 5" no pedido (o cabeçalho `X-Forwarded-For`, seção 4.7).
5. Ele recusa pedidos fora do cardápio ou grandes demais (**limites**).

**O nginx não "chama o front que chama o back".** O front, em produção, não é
um programa rodando no Pi: é um pacote de arquivos (HTML, JavaScript e CSS), e
o React roda **no navegador** de quem usa.

1. **Abrir o app:** o navegador pede a página, e o nginx entrega os arquivos.
   Para qualquer endereço que não seja um arquivo (`/transacoes`), ele entrega
   o `index.html`, e o React decide o que mostrar.
2. **Usar o app:** o app, no navegador, pede `/api/...`; o nginx vê o `/api` e
   repassa ao backend.

**O que mais o nginx faz aqui:**
- aceita uploads de até 15 MB (o padrão dele é 1 MB);
- espera até 5 minutos na rota de retorno da conexão bancária, porque a
  primeira importação demora;
- manda o navegador nunca guardar o `index.html` em cache, para uma versão nova
  aparecer na hora;
- pede aos buscadores que não indexem as telas internas.

**Por que ter um:**
- um endereço só para o app e a API;
- o backend escondido;
- arquivos entregues rápido sem ocupar o Python;
- um lugar para regras de borda sem mexer no código.

**Há três "garçons" em fila:** a borda da Cloudflare (também um proxy reverso:
HTTPS, Access, proteção contra ataques), o cloudflared (repassa tudo para um
destino só) e o nginx (decide pelo caminho). Por isso o backend precisa contar
quantas anotações voltar para achar o IP real (seção 4.7).

**Proxy reverso × gateway.** "Gateway" tem três sentidos, e só um deles se
compara com proxy reverso:

1. **Na especificação do HTTP, são sinônimos.** A norma (RFC 9110) define
   "gateway (também chamado de proxy reverso)": um intermediário que, para o
   cliente, parece ser o servidor final.
2. **API gateway** (Kong, AWS API Gateway, Apigee) é um proxy reverso com
   funções a mais: confere chaves e tokens antes de deixar passar, limita
   pedidos por cliente ou plano, transforma pedidos, junta respostas de vários
   serviços e mede o uso para cobrança. Na analogia do restaurante, o proxy
   reverso é o garçom; o API gateway é o maître, que confere a reserva, limita
   os pedidos de cada mesa e anota o consumo. O Kong é literalmente isso: é
   construído em cima do nginx (OpenResty, o nginx com scripts em Lua) e soma
   plugins, configuração dinâmica e um cadastro de consumidores. Todo API
   gateway é um proxy reverso; nem todo proxy reverso é um API gateway.
3. **Gateway de rede** (gateway padrão) é o roteador de casa: liga a sua rede à
   internet e repassa **pacotes**, sem entender HTTP. É outra camada.

No deploy:
- o nginx é um proxy reverso simples;
- a borda da Cloudflare com o Access faz o papel de **gateway de segurança**
  (identidade antes de deixar passar, HTTPS, proteção);
- o roteador é o gateway de rede.

Um API gateway como o Kong não faria sentido aqui: uma aplicação, três
usuários, e o "porteiro" já é o Access. Cuidado com os nomes: o produto que a
Cloudflare chama de **"Gateway"** faz o contrário. Ele é um proxy **de saída**,
que filtra a navegação dos funcionários de uma empresa; o que protege o Securo é
o **Access**.

### 3.6 Neon: o banco de dados

O Neon é um Postgres **gerenciado**: a empresa cuida do servidor, do disco e
das cópias, e você recebe um endereço para conectar. No plano grátis:

- **Postgres 17**, no servidor de **São Paulo** (AWS sa-east-1): cada consulta
  vai e volta em poucos milissegundos;
- **1 GB de espaço**: para três pessoas, dura muitos anos;
- **dorme depois de 5 minutos sem consultas** e acorda com a próxima conexão,
  em cerca de 1 a 2 segundos;
- **100 horas de CPU por mês** ("CU-hours"), contadas só enquanto está
  acordado. Com o tamanho travado em 0,25 CU, uma hora acordado gasta 0,25;
- **6 horas de histórico** para voltar o banco no tempo pelo painel (útil para
  um erro recente; não substitui o backup).

**O que o Securo pede do banco**, conferido no código:
- duas extensões, `vector` e `pgcrypto`;
- só o schema `public`;
- todas as conexões passam pela mesma `DATABASE_URL`, então o SSL é só um
  `?ssl=require` na URL;
- cada conexão é testada antes de usar (`pool_pre_ping`), o que deixa o app
  reconectar sozinho quando o Neon dorme e fecha as conexões abertas.

**Quanto o Securo gasta (estimativa):**
- as tarefas de hora em hora acordam o banco por cerca de 5 minutos a cada
  hora: uns 16 CU-hours por mês;
- o uso de vocês soma outros 10 a 20;
- total de 20 a 40 das 100 horas.

**Duas coisas consomem mais:**
- uma aba do app aberta e **visível**: o sino de notificações consulta a API a
  cada minuto. Em segundo plano ela para, e o celular suspende abas;
- o futuro canal do Telegram, se mantiver a entrega a cada minuto (seção 4.8).

### 3.7 Pluggy e MeuPluggy

- **Open Finance:** o sistema regulado pelo Banco Central pelo qual um banco
  compartilha seus dados com quem você autorizar. É **somente leitura**:
  ninguém movimenta dinheiro por ele.
- **Pluggy:** um agregador que se conecta aos bancos e entrega os dados por uma
  API.
- **MeuPluggy** (meu.pluggy.ai): o app do Pluggy para pessoas físicas. Você
  conecta lá os seus bancos, e o Pluggy os atualiza uma vez por dia.
- **Conector MeuPluggy:** deixa a sua aplicação de desenvolvedor (o Securo) ler
  o que você autorizou no MeuPluggy. É o caminho gratuito para uso pessoal.

O caminho dos dados: **banco → Open Finance → Pluggy (MeuPluggy) → API do
Pluggy → Securo no Pi → Neon**. O Securo usa o Client ID e o Secret da
aplicação para pedir uma chave de API válida por 2 horas e, com ela, lê contas e
transações.

### 3.8 GitHub: o fork público

| Peça | Para que serve aqui |
|---|---|
| **Fork** [`ZornErick/securo`](https://github.com/ZornErick/securo) | Sua cópia pública do Securo |
| Branch **`main`** | Espelho do upstream; útil para mandar contribuições |
| Branch **`deploy`** | O que o Pi roda: release + pasta de deploy (+ suas mudanças) |
| **GitHub Actions** | Roda o workflow que builda as imagens do fork (fase 2) |
| **GHCR** | Depósito de imagens Docker: as oficiais e as do seu fork (públicas) |

### 3.9 A cadeia do backup

| Peça | Papel |
|---|---|
| `pg_dump` (no `pgtools`) | Copia o banco do Neon de forma consistente, mesmo com o app rodando |
| `tar` | Junta dump, anexos, `.env` e metadados num arquivo |
| **age** | Cifra com a chave **pública**; só a **privada**, guardada fora do Pi, abre |
| **rclone** | Envia o arquivo cifrado para o R2 |
| **R2** | Guarda as cópias fora de casa e apaga as com mais de 90 dias |
| **systemd timer** | Dispara o backup todo dia entre 03:30 e 03:50 |

### 3.10 As peças de segurança do Pi

| Peça | Papel |
|---|---|
| SSH só com chave, só da rede local | Ninguém entra por senha nem de fora de casa |
| UFW | Nega toda conexão de entrada, exceto SSH da sua rede |
| unattended-upgrades | Instala sozinho as correções de segurança do Debian |
| sudo com senha | Quem rouba a chave SSH ainda não vira root |
| `daemon.json` do Docker | Logs com limite, containers mantidos ao reiniciar o Docker, sem ganho de privilégios |
| Limite do journald | Os logs do sistema não crescem sem limite |
| `config.txt` | Rádios (Wi-Fi e Bluetooth) desligados |

---

## 4. Cada decisão, com o porquê e o que foi descartado

Formato: **decisão**, **por quê** e **descartado** (com o motivo).

### Acesso e rede

#### 4.1 Cloudflare Tunnel + Access
**Decisão:** sua, desde o início.

**Por quê:**
- nenhuma porta aberta, e o IP da casa não aparece;
- funciona atrás de CGNAT (comum nas operadoras brasileiras) e com IP dinâmico;
- o Access barra estranhos **antes** do app;
- deixa um caminho público para o futuro webhook do Pluggy.

**Custo honesto:** o HTTPS termina na Cloudflare, que tecnicamente vê o tráfego
em claro na borda dela.

**Descartado:**
- **abrir a porta 443 com um proxy reverso** (Caddy ou Traefik): expõe a casa e
  o login do app a robôs, exige DNS dinâmico e não funciona atrás de CGNAT;
- **VPN** (Tailscale ou WireGuard): a mais privada (criptografia de ponta a
  ponta), mas exige o app da VPN em cada aparelho e não recebe webhook. Fica
  como alternativa se a Cloudflare ver o tráfego incomodar;
- **só a rede local:** não serve fora de casa.

#### 4.2 Login do Access por código no e-mail
**Por quê:** nenhum provedor de identidade para configurar; cada pessoa usa o
próprio e-mail, e a senha do app continua sendo exigida depois. Desde junho de
2026, a Cloudflare não ativa mais o One-time PIN sozinho em organizações novas;
ele é adicionado à mão (README 3.2).

**Descartado:**
- **Cloudflare identity provider** (o padrão novo): por padrão só aceita
  membros da sua conta da Cloudflare;
- **login com Google:** exige criar um app OAuth; dá para trocar depois;
- **passkeys no Access** (disponíveis desde novembro de 2026): resistem a
  phishing e podem substituir o código por e-mail mais adiante, mas cada pessoa
  precisa cadastrar a sua. O código por e-mail é o caminho mais simples para
  começar.

#### 4.3 Access antes do hostname do túnel
**Por quê:** o registro DNS nasce com o hostname. Com o Access já criado, o
endereço nasce protegido; na ordem inversa, o app (e o `/setup`) ficaria
exposto por um tempo.

#### 4.4 Túnel gerenciado pelo painel, com token
**Por quê:** é o caminho recomendado pela Cloudflare. A configuração fica no
painel, e o Pi só guarda um segredo, o token.

**Descartado:** túnel local com `config.yml` e arquivo de credencial (mais
arquivos secretos, sem ganho para um único endereço).

#### 4.5 O cloudflared dentro do compose
Os containers vivem numa **rede interna** do Docker, como salas de um
escritório ligadas por um corredor. Dentro dela, um chama o outro pelo nome:
`frontend`, `backend`, `redis`.

- **cloudflared dentro do compose:** ele é mais uma sala desse corredor. Fala
  direto com `frontend:8080`, sem nenhuma porta aberta para fora. Sobe, para,
  atualiza e mostra logs junto com o resto, e roda endurecido: arquivos só de
  leitura, sem permissões especiais do kernel.
- **cloudflared instalado no sistema do Pi (descartado):** ele ficaria fora do
  prédio. Para alcançar o nginx, seria preciso publicar uma porta no Pi, e ele
  teria instalação e atualização separadas.

#### 4.6 Portas só em `127.0.0.1`
"Publicar uma porta" é ligar uma porta do Pi a um container.

- **`0.0.0.0:3000`** (o padrão) significa "em todos os endereços do Pi",
  inclusive o da rede local. Qualquer aparelho da casa abriria o app direto,
  **sem passar pelo Access**.
- **`127.0.0.1:3000`** é um endereço que só existe **dentro do próprio Pi**.
  Só programas do Pi alcançam essa porta.

**E o UFW?** O Docker grava regras próprias no firewall do Linux, avaliadas
**antes** das do UFW. Uma porta publicada pelo Docker fica aberta mesmo com o
UFW dizendo "bloqueie". A proteção, então, é não publicar na rede local.

**Por que manter a `127.0.0.1:3000`, em vez de nenhuma porta:**
- é por ela que o `update.sh` confere se o app está de pé;
- é o acesso de emergência se a Cloudflare cair:
  `ssh -L 3000:127.0.0.1:3000 USUARIO@IP_DO_PI` e `http://localhost:3000` no PC.

#### 4.7 O IP real do visitante: `TRUSTED_PROXY_HOPS=2`
**Para que serve o IP:** os limites de tentativas de login, 2FA e registro são
**por IP**, e o registro de ações de admin anota o IP. O app **não grava IP de
login**.

**O problema:** o backend nunca vê o visitante; vê o nginx. O IP real vem no
cabeçalho `X-Forwarded-For`.

**Analogia:** uma carta repassada por dois carteiros. Cada um anota no envelope
"recebi de X". O backend só vê quem entregou por último e lê as anotações **de
trás para frente**. O remetente pode escrever anotações falsas antes de postar;
por isso o backend só confia em anotações de **carteiros conhecidos** e volta
**exatamente 2**:

```
visitante 203.0.113.7
 └▶ Cloudflare anota o visitante: 203.0.113.7
     └▶ cloudflared repassa sem anotar
         └▶ nginx anota o cloudflared: 203.0.113.7, 172.30.10.8
             └▶ backend: veio do nginx (conhecido)
                 1 anotação atrás: 172.30.10.8, o cloudflared (conhecido)
                 2 anotações atrás: 203.0.113.7 = o visitante ✔
```

Se o visitante forjar `1.2.3.4`, a Cloudflare anota o IP real **depois** dele,
e o backend para no real. Isso foi testado.

**"Carteiros conhecidos"** são só a rede Docker `172.30.10.0/24`, fixada no
override para poder ser citada no `.env`. A sua rede local não entra.

**Descartado:**
- `HOPS=1`: todo mundo pareceria ser o cloudflared e dividiria um único limite
  de tentativas. Um invasor errando a senha bloquearia vocês três;
- manter as faixas privadas padrão: confiaria na sua rede local à toa;
- fazer o nginx ler o `CF-Connecting-IP`: exigiria mudar a imagem do frontend.

### Banco e dados

#### 4.8 Banco no Neon
**Por quê:** o Postgres é, de longe, quem mais escreve no cartão. Ele grava o
tempo todo (registros de transação, checkpoints, limpeza automática), até com o
app parado. Tirá-lo do Pi elimina a maior parte das gravações no microSD e o
risco de o banco corromper numa queda de luz. O Neon foi escolhido porque:

- tem servidor em **São Paulo** (rápido);
- é um **Postgres puro**: backup, restauração e rollback funcionam exatamente
  como foram testados;
- aceita **conexão direta**, com folga de conexões;
- tem 1 GB grátis.

**O custo:**
- os dados passam a morar numa empresa (na AWS em São Paulo), protegidos por
  senha e SSL, e não mais em casa;
- a primeira tela depois de um tempo parado demora 1 ou 2 segundos;
- o limite de 100 horas de CPU por mês. Se acabar, o banco fica suspenso até o
  mês seguinte.

**O Telegram e o Neon.** Hoje nenhum canal de notificação fora do app existe,
e o deploy não roda tarefa de entrega. Quando um canal é registrado (o Telegram
do fork), o Securo passa a entregar assim:
1. a notificação nasce (na avaliação de hora em hora, ou quando uma
   sincronização muda o estado de uma conexão);
2. vira um registro de entrega pendente no banco;
3. uma tarefa **a cada minuto**, agendada pelo `worker.py` só quando há um
   canal registrado, pergunta ao banco "tem entrega pendente?" e envia.

O passo 3 acordaria o banco a cada minuto, mesmo quando a resposta fosse "não":
cerca de 180 horas por mês, quase o dobro da cota. No fork, junto com o canal do
Telegram, uma de três saídas:

| Saída | Uso extra no Neon | Atraso |
|---|---|---|
| **1. Entregar na hora em que nasce** (recomendada) | ~0 | imediato |
| 2. "Campainha" no Redis | ~0 | até 1 min |
| 3. Entregar de hora em hora | 0 | até 1 h |

1. **Na hora em que nasce:** quando a notificação é gravada, o código dispara a
   tarefa de entrega, e o agendamento de cada minuto sai do `worker.py`. As novas
   tentativas depois de uma falha são agendadas para o horário certo. O banco
   só acorda quando há o que enviar, e nesse momento já está acordado. O
   cuidado: disparar só depois que a transação for confirmada.
2. **Campainha no Redis:** a tarefa de cada minuto olha primeiro uma marca no
   Redis e só consulta o banco se houver entrega pendente. Como o Redis não
   grava em disco, a marca some se ele reiniciar; uma varredura de hora em hora
   cobre isso.
3. **De hora em hora:** troca o "a cada 60 segundos" por "uma vez por hora,
   logo depois da avaliação". É uma linha, mas a notificação pode atrasar até
   uma hora.

**Descartado:**
- **Postgres num container no microSD:** a maior fonte de escrita e de risco de
  corrupção;
- **SSD:** resolveria, mas custa de R$ 700 a R$ 1.000;
- **Supabase:** também tem São Paulo e fica sempre ligado. Mas no plano grátis a
  conexão IPv4 só passa por um pooler que aceita 15 conexões por padrão, e o
  banco vem com schemas e papéis próprios, que complicam backup e restauração.
  A API automática dele pode ser desligada, mas não era o problema;
- **Aiven:** o plano grátis não deixa escolher a região, então o banco ficaria
  longe e lento.

#### 4.9 Conexão direta com o Neon, sem o pooler
**Por quê:** o endereço "pooled" do Neon passa por um PgBouncer em modo
transação, que atrapalha o driver do app (comandos preparados e um parâmetro de
inicialização que o Securo usa). A conexão direta é um Postgres comum, e o
Securo abre poucas conexões. A URL leva `?ssl=require`, que é o jeito do driver
`asyncpg` de exigir SSL.

#### 4.10 Redis sem gravação em disco
**Por quê:** por padrão, o Redis tira "fotos" da memória e as grava em disco de
tempos em tempos. Aqui ele guarda só fila, contadores e caches, tudo
descartável. Com `--save ""` e `--appendonly no`, não grava nada; se reiniciar,
começa vazio. Testado: nenhum arquivo em disco.

#### 4.11 Anexos continuam no Pi
**Por quê:** são poucos e raros (uma foto de recibo de vez em quando), então
quase não gastam o cartão, e ficam em casa. O Securo suportaria guardá-los no R2
(`STORAGE_PROVIDER=s3`), mas eles passariam a morar na Cloudflare e precisariam
de um backup à parte.

### Segredos e contas

#### 4.12 `SECRET_KEY` própria, com `REQUIRE_SECRET_KEY=true`
**O que é:** a chave que assina as sessões e deriva a chave que cifra
credenciais salvas no banco.

**Por quê:** sem ela, o Securo gera uma e a guarda **no próprio banco**
(ADR 0048). Isso tem dois problemas:
1. a chave mora ao lado do que ela protege: um dump vazado traria tudo junto;
2. se a variável sumir, o app sobe com outra chave sem avisar: todo mundo é
   deslogado.

Com `REQUIRE_SECRET_KEY=true`, o app se recusa a subir sem a chave, e o erro
aparece na hora.

#### 4.13 Registro fechado desde a primeira subida
**Por quê:** o registro vem aberto por padrão, e não é preciso abri-lo:
- a primeira conta sai do `/setup` e vira administradora;
- o admin cria as outras em Admin → Usuários, cada uma com o próprio workspace.

**Cuidado:** o `/setup` fica aberto a quem chegar primeiro até a primeira conta
existir. O Access garante que só vocês chegam, e o checklist manda criar a
conta logo na primeira subida.

#### 4.14 Sem recuperação de conta (decidido)
Com o e-mail desligado não há "esqueci minha senha". O admin não pode redefinir
senha nem 2FA de ninguém (ADR 0042: "a senha pertence só à pessoa que ela
autentica"), o 2FA não tem códigos de recuperação e não há comando para isso.
**Decisão:** aceito. Cada pessoa guarda a senha num gerenciador de senhas.

#### 4.15 Credenciais do Pluggy no `.env`
**Por quê:** um lugar só para a configuração, que vai junto no backup cifrado.
Salvar no painel do app também funcionaria (fica no banco, cifrado com a
`SECRET_KEY`).

#### 4.16 `BANK_SYNC_MIN_INTERVAL_HOURS=1`
**Por quê:** o MeuPluggy atualiza uma vez por dia e recusa o pedido de
atualização imediata; sincronizar de hora em hora só **relê** dados, o que é
barato, e faz os lançamentos aparecerem em 1 a 2 horas, em vez de até 5.

**Por que 1 a 2 horas, e não 1:** o beat verifica de hora em hora e só
sincroniza o que for **mais velho** que o intervalo. Uma conexão sincronizada às
10:00:30 ainda não tem 1 h às 11:00:00 e espera até as 12:00.

#### 4.17 Recursos opcionais desligados
Agentes de IA, plugins, SimpleFIN, Enable Banking e e-mail não foram pedidos e
ficam sem container nem tarefa. Tesouro Direto e índices ficam ligados: só
fazem chamadas quando alguém usa.

### Configuração e versões

#### 4.18 Não usar o `install.sh`
**Por quê:** ele sobe tudo na hora, puxa `latest`, não liga `REQUIRE_SECRET_KEY`
e clona o repositório oficial, não o seu fork.

#### 4.19 Override em vez de editar o compose de produção
**Por quê:** o `docker-compose.prod.yml` é do upstream e muda a cada release;
editado, viraria conflito a cada atualização. Com o override, o Compose junta os
dois, e o arquivo do upstream fica intocado. O override usa `!override` para
**trocar** listas inteiras (como "de quem este serviço depende") em vez de
juntá-las; isso exige Compose 2.24.4 ou mais novo.

#### 4.20 `COMPOSE_FILE` no `.env`
**Por quê:** com ele, um simples `docker compose ps` já usa os dois arquivos.
Esquecer um `-f` derrubaria o cloudflared ou trocaria as versões.

#### 4.21 Versões fixas, nunca `latest`
**Por quê:**
- **reprodutível:** reiniciar sobe exatamente o mesmo código;
- **reversível:** o rollback sabe para onde voltar;
- **combina com o compose:** a imagem `0.24.0` vai com o compose da `0.24.0`.

Sem `SECURO_TAG`, o Compose se recusa a rodar.

#### 4.22 Fork público, com o branch `deploy`
**Por quê fork público:** foi a sua escolha. Nada da pasta de deploy é segredo;
os valores da sua rede e do seu usuário ficam como placeholders.

**Por quê um branch `deploy`:** o Pi usa duas coisas que precisam ser da mesma
versão: o compose (do repositório) e as imagens (o código que roda). Imagens
oficiais só existem para releases, e o `main` do upstream anda à frente delas.
Então:
- o `main` do fork espelha o upstream (útil para mandar contribuições, como o
  canal do Telegram);
- o `deploy` é a release + a pasta de deploy;
- atualizar é `git merge vX.Y.Z` no `deploy`.

```
upstream: ... ─ v0.24.0 ─●─●─ ... ─●  main
                   │
deploy:            └─ "deploy/raspberry-pi" ─ (Telegram, webhook)
                            ↑ o Pi roda isto
```

#### 4.23 Imagens do fork: GitHub Actions arm64 + GHCR público
**Por quê:**
- **runner arm64 nativo:** grátis em repositório público. O workflow oficial
  emula ARM, o que é muito mais lento;
- **tag `sha-<commit>`:** imagem e compose sempre do mesmo commit;
- **imagem pública:** o código já é público e a imagem não leva segredo (os
  segredos ficam no `.env` do Pi). Pública, o Pi baixa sem token para guardar
  nem renovar. Uma imagem privada não esconderia nada, porque qualquer um
  builda a mesma a partir do código.

**Descartado:**
- buildar no Pi: compila no cartão a cada atualização;
- buildar no PC com emulação: lento e depende do PC ligado;
- Docker Hub: limite de repositórios e um registro a mais para cuidar.

#### 4.24 Workflows do upstream desligados no fork
**Por quê:** em forks eles começam desligados. Ao ligar as Actions para o
"Pi images", os outros voltariam, e o CI do upstream rodaria a cada
sincronização do `main`.

#### 4.25 Clone por HTTPS, sem chave
**Por quê:** o fork é público; ler não exige credencial. O Pi não guarda nada
que dê acesso ao seu GitHub.

### O Pi

#### 4.26 Kernel de 16K mantido
**O que são páginas:** a memória é dividida em blocos ("páginas"), e o
processador guarda um índice deles num cache pequeno (o TLB). Com páginas de
16K, o índice fica 4 vezes menor, o processador acerta mais o cache, e certas
tarefas ficam alguns por cento mais rápidas.

**O custo:** um pouco mais de memória desperdiçada, e programas compilados
contando com 4K podem quebrar (o alocador jemalloc e alguns binários).

**Decisão:** sua, manter 16K. Sem o Postgres local, sobram Redis, Python, nginx
e cloudflared, que devem rodar bem. Se algum container cair com `Unsupported
system page size`, a troca para 4K está no README (seção 10).

#### 4.27 microSD, sem SSD
**Por quê:** com o banco no Neon, o Redis sem disco e os logs limitados, o
cartão quase não é escrito. O SSD (de R$ 700 a R$ 1.000) deixou de ser
necessário. O risco que sobra é corrupção do sistema por queda de luz: use a
fonte oficial e, se puder, um nobreak. Se o cartão morrer, o banco está inteiro
no Neon, e o resto volta com o backup (README 8.3).

#### 4.28 Wi-Fi e Bluetooth desligados
**Por quê:** o Pi está no cabo. Rádio sem uso é superfície de ataque.

#### 4.29 SSH: só chave, só a rede local, só o seu usuário
**Por quê:**
- **sem senha:** robôs adivinham senhas; não adivinham chaves;
- **só rede local:** quem roubar a chave ainda precisa estar na sua rede.
  Ressalva: o jeito mais comum de roubar a chave é infectar o seu computador,
  que **já está** na rede. Daí a senha na chave e o `sudo` com senha;
- **`AllowUsers`:** nenhum outro usuário do sistema entra.

**`AllowTcpForwarding local`, explicado.** O SSH cria túneis de dois tipos:
- **Local (`-L`):** "uma porta do **meu computador** leva a uma porta do lado do
  Pi". O `ssh -L 3000:127.0.0.1:3000` faz o `localhost:3000` do seu PC abrir o
  app do Pi, cifrado pelo SSH. É o acesso de emergência.
- **Remoto (`-R`):** "abra uma porta **no Pi** que leva ao meu computador".
  Serve para criar portas de entrada escondidas no Pi.

`local` libera o primeiro e bloqueia o segundo.

**O prefixo `10-`, explicado.**
- O SSH lê os arquivos de `/etc/ssh/sshd_config.d/` em ordem alfabética, e
  **vale o primeiro valor encontrado** de cada opção.
- O sistema pode criar sozinho um `50-cloud-init.conf` com
  `PasswordAuthentication yes`.
- Um arquivo nosso chamado `99-...` seria lido depois e perderia: o login por
  senha continuaria ligado sem você perceber. Com `10-`, o nosso vence.

Testado num Debian trixie com esse `50-` permissivo: o resultado efetivo foi
`passwordauthentication no`.

**Descartado:** SSH de fora de casa (desnecessário). Se um dia precisar, use o
Cloudflare Access para SSH ou o Tailscale; nunca abra a porta 22.

#### 4.30 sudo pedindo senha
**Por quê:** o Raspberry Pi OS costuma dar `sudo` sem senha. Aí a chave SSH
sozinha vira root; com senha, são dois fatores.

#### 4.31 UFW: nega entrada, SSH só da rede local, com limite
**Por quê:**
- nega toda entrada por padrão;
- SSH só da sua rede, com `limit` (bloqueia mais de 6 conexões em 30 s);
- link-local IPv6 (`fe80::/10`), porque às vezes `raspberry.local` resolve
  para um endereço desses;
- saída livre: Cloudflare, Neon, Pluggy, R2 e apt precisam sair.

O script confere, antes de aplicar, se a sua sessão SSH atual viria de uma rede
permitida, para você não se trancar fora.

**Descartado:** fail2ban (com SSH só na rede local e só por chave, não há o que
pegar).

#### 4.32 Atualizações automáticas só de segurança
**Por quê:** correções de segurança do Debian são pequenas e seguras de aplicar
sozinhas. Kernel, firmware e Docker pedem reinício e ficam para uma rotina
mensal.

#### 4.33 `daemon.json` do Docker
| Opção | Por quê |
|---|---|
| `"log-driver": "local"`, `10m` × 3 | Sem limite, os logs crescem para sempre no cartão |
| `"live-restore": true` | Reiniciar o Docker não derruba os containers |
| `"no-new-privileges": true` | Nenhum processo num container ganha privilégios |

#### 4.34 Fora do grupo `docker`
**Por quê:** quem está no grupo `docker` controla o Docker sem senha, e
controlar o Docker é ser root. O guia usa `sudo docker`.

### Backup, atualização e restauração

#### 4.35 Backup da instância inteira, cifrado, no R2
**Por que um backup próprio:** o backup do app é **por workspace** e não inclui
contas, senhas, 2FA, configurações nem a `SECRET_KEY`.

**O que vai no arquivo:**

| Item | Por quê |
|---|---|
| `db.dump` | O banco inteiro, copiado do Neon pelo `pg_dump` |
| `attachments.tar` | Os anexos, que ficam no Pi |
| `env` | `SECRET_KEY`, URL do Neon e demais credenciais |
| `metadata.txt` | Commit, versão, servidor do banco (sem senha) e revisão do banco |

**Por que age com chave pública:** o Pi só tem a chave que **cifra**. Quem
roubar o Pi ou o token do R2 não abre nenhum backup.

**Por que R2:** fora de casa, 10 GB grátis, e você já usa a Cloudflare. A
retenção remota (90 dias) é uma regra do bucket.

**Retenção local de 7 dias:** para recuperar rápido um erro recente.

**O Neon não substitui o backup:** ele guarda um histórico curto para
restaurar, mas o backup próprio protege contra a conta ou o projeto sumirem e
leva junto os anexos e o `.env`.

**Descartado:**
- criptografia com senha: a senha teria de morar no Pi;
- PC/NAS ou disco USB: ficam na mesma casa.

#### 4.36 Atualização por script, com rollback que restaura o banco
**Por que um script:** atualizar tem sete passos, e errar um é perder dados.

**Por que o rollback restaura o banco:** a versão nova altera o banco (as
migrations), e a antiga **se recusa** a rodar com um banco mais novo. Desfazer
migrations (`alembic downgrade`) é arriscado, porque nem toda migration volta
limpa. O script restaura o dump feito segundos antes, com o app parado.

**Como restaura no Neon:**
1. apaga o schema `public` inteiro e o recria;
2. aplica o dump;
3. tudo **numa transação só**.

Apagar o schema inteiro, e não só as tabelas do dump, remove também as tabelas
que a migration da versão nova tinha criado; sem isso, a próxima atualização
tropeçaria nelas. A transação única garante que, se algo falhar no meio, o
banco fica exatamente como estava. Os dois pontos foram testados.

**Por que baixar as imagens antes de parar o app:** se o download falhar, nada
mudou, e o app fica fora do ar só nos segundos da troca.

**Por que dois backups:**
- o **cifrado** vai para o R2, protege contra o pior e é o que se usa para
  voltar atrás dias depois;
- o **dump simples** (local, só do root, sem criptografia) deixa o rollback
  automático acontecer sem trazer a chave privada para o Pi.

O dump simples existe só durante a atualização: o script o apaga no fim, com ou
sem rollback. Ele só fica se o próprio rollback falhar, porque aí é a cópia mais
recente do banco. Assim o cartão não guarda o banco em claro.

**A tag confere com a release:** na fase 1, o script verifica se a `--tag`
pedida é a release que está no `deploy`. Se você esquecer o `git merge`, ele
avisa antes de mexer em qualquer coisa, em vez de rodar o compose de uma versão
com as imagens de outra.

#### 4.37 Restauração separada, com a chave só na RAM
A chave **privada** do age abre **todos** os backups. Se ela morasse no cartão
do Pi, quem roubasse o Pi levaria os backups e a chave juntos.

Então ela só vai ao Pi na hora de restaurar, para `/dev/shm`: uma pasta que
existe **só na memória RAM**, nunca grava no cartão e some ao desligar. No fim,
o arquivo é apagado. O script pede para digitar `RESTAURAR` porque ele
**apaga** os dados atuais antes de repor os do backup.

**`--skip-db`:** se o Pi morrer e o banco no Neon estiver inteiro, restaurar o
banco do backup **apagaria** o que foi lançado depois dele. Com `--skip-db`,
voltam só os anexos (e o `.env`, com `--with-env`).

**`--with-env`:** traz o `.env` do backup, e funciona num Pi novo, que ainda
não tem `.env`. Se já existir um, ele vai antes para a pasta de backups
(`env.before-restore-...`, só do root); apague a cópia quando não precisar
mais.

**A versão importa:** o script não muda o código. Antes de restaurar um backup
de outra versão, ponha o checkout no `git_commit` do `metadata.txt` e a
`SECURO_TAG` na versão do backup (README 8.2 e 8.3). Ele avisa quando o
checkout ou a tag não batem com o backup.

### Roteador e fuso

#### 4.38 Roteador
- sem redirecionamento de porta nem DMZ;
- **UPnP desligado** (aparelhos da casa abririam portas sozinhos);
- WPS desligado, senha forte, sem administração remota, firmware em dia;
- reserva de DHCP para o Pi.

#### 4.39 Fuso em Admin Settings
**Por quê:** nenhum compose repassa `TZ` aos containers. O Securo usa o fuso
salvo em Admin Settings para virar o dia de saldos, orçamentos e vencimentos.

---

## 5. Cada arquivo criado

Todos em `deploy/raspberry-pi/`, mais um workflow em `.github/workflows/`.
Nenhum arquivo do app foi alterado.

### 5.1 [docker-compose.pi.yml](docker-compose.pi.yml): o override
| Bloco | O que faz |
|---|---|
| `x-securo-backend-image` | O nome da imagem do backend com a versão fixa |
| `x-securo-database` | A `DATABASE_URL` vinda do `.env` (o Neon) |
| `db` com perfil `local-db` | O Postgres local nunca sobe |
| `redis` | Sem gravação em disco |
| `migrate`, `backend`, `celery-*`, `mcp-server` | Imagem fixa, banco do Neon e `depends_on` sem o `db` |
| `frontend` | Imagem do frontend na mesma versão |
| `cloudflared` | O túnel: versão fixa, token por variável, sem portas, endurecido |
| `pgtools` (perfil `tools`) | `pg_dump`, `pg_restore` e `psql` para os scripts; só roda quando chamado |
| `networks.default.ipam` | A rede fixa `172.30.10.0/24`, a "rede de carteiros conhecidos" |

### 5.2 [.env.pi.example](.env.pi.example): o modelo do `.env`
Cópia comentada do `.env` final, só com placeholders. As seções:

1. Compose
2. De onde vem o código (`SECURO_DEPLOY_REF`)
3. Imagens
4. Banco (URL do Neon e imagem das ferramentas)
5. Segredo do app
6. Endereço público
7. Portas
8. IP real
9. Túnel
10. Registro
11. Pluggy
12. Opcionais
13. Backup

O `.env` real nasce no Pi, com `chmod 600`, e nunca vai para o git.

### 5.3 [scripts/lib.sh](scripts/lib.sh): funções comuns
| Função | Para que serve |
|---|---|
| Variáveis de caminho + `cd` | Acham a raiz do repositório e rodam todo `docker compose` nela |
| `abs_path` | Converte caminhos digitados pela pessoa em absolutos |
| `require_root`, `take_lock` | Exigem `sudo` e uma operação por vez |
| `env_get`, `env_set` | Leem e trocam chaves do `.env` **sem executá-lo** |
| `g` | `git` como o dono do repositório |
| `db_url_libpq`, `db_host` | Convertem a URL do app para a das ferramentas; mostram o servidor sem a senha |
| `db_url_parts` | Tira a senha da URL e a separa, para nunca virar argumento de um processo (argumentos aparecem no `ps` do Pi) |
| `pg_tools` | Roda um comando no `pgtools`, com a URL sem senha (`PGURL`) e a senha (`PGPASSWORD`) só em variáveis de ambiente |
| `db_wait_ready` | Espera o Neon acordar |
| `db_dump`, `db_revision`, `db_restore` | Copiar, consultar a versão e restaurar o banco (4.36) |
| `stop_app`, `wait_healthy` | Parar o app e conferir que ele voltou de verdade |

### 5.4 [scripts/backup.sh](scripts/backup.sh)
```
trava ▶ pg_dump do Neon ▶ tar dos anexos ▶ .env + metadados
  ▶ tar | age (chave pública) ▶ /var/backups/securo
  ▶ apaga locais com mais de 7 dias ▶ rclone para o R2
```

Os anexos saem por um container descartável, então funciona até com o app
parado. Tudo é criado só para o root, numa pasta temporária apagada no fim.

### 5.5 [scripts/restore.sh](scripts/restore.sh)
```
decifra ▶ confere os 4 arquivos ▶ mostra metadados ▶ avisa versão diferente
  ▶ pede "RESTAURAR" ▶ (--with-env: troca o .env)
  ▶ para o app ▶ restaura o banco (a não ser com --skip-db)
  ▶ repõe os anexos ▶ sobe ▶ espera ficar saudável
```

Ele não troca a versão do app. Um backup mais velho que o app funciona (o
`migrate` atualiza); um mais novo exige **avançar** o código e a tag até os do
backup, como faz o README 8.3. Com `--with-env`, funciona num Pi sem `.env`.

### 5.6 [scripts/update.sh](scripts/update.sh)
```
verificações ▶ git fetch ▶ calcula a tag ▶ confere tag × release
  ▶ mostra commits ▶ confirma
 1. backup cifrado (app no ar)
 2. checkout de origin/deploy + pull das imagens (app no ar)
 3. para o app + pg_dump para rollback
 4. troca SECURO_TAG + sobe + espera saudável
 5. se falhar: volta código e tag, restaura o banco, sobe a anterior
 6. apaga o pg_dump (a não ser que o rollback falhe)
 7. se deu certo: apaga imagens de versões antigas, mantendo a anterior
```

| Onde falha | Estado final |
|---|---|
| Tag diferente da release no `deploy` | Nada mudou (pede confirmação; com `--yes`, para) |
| Verificações, fetch ou backup | Nada mudou |
| Alvo sem a pasta de deploy | Nada mudou |
| Download das imagens | Nada mudou; o app nem parou |
| Parar o app ou fazer o dump | Versão anterior, no ar |
| A versão nova não sobe | Versão anterior, no ar, com os dados de antes da atualização |
| O rollback também falha | App parado; o script diz onde está o dump |

O `git checkout` troca o próprio script enquanto ele roda; por isso o script
inteiro fica numa função chamada na última linha (`main "$@"; exit $?`), que o
bash lê inteira antes de executar.

### 5.6.1 [scripts/prune-images.sh](scripts/prune-images.sh)
Cada versão do Securo ocupa ~1,4 GB no microSD, e o Docker guarda todas as que
baixou. O script apaga as imagens do Securo (oficiais e do fork) e do
cloudflared que não sejam a versão atual nem uma passada com `--keep`. O
`update.sh` o chama no fim de cada atualização bem-sucedida, com
`--keep <versão anterior>`: a anterior fica para um rollback manual dos
primeiros dias, e as mais velhas saem. O `--dry-run` só mostra o que sairia.

Por segurança, ele não usa `docker image prune -a`, que apagaria qualquer
imagem sem container, inclusive a do `pgtools`, que só roda durante os backups.
Ele apaga uma a uma, sem forçar: o Docker recusa apagar uma imagem em uso por
um container, e o script a mantém.

### 5.7 [host/](host/): arquivos do sistema
| Arquivo | Vai para | Função |
|---|---|---|
| `daemon.json` | `/etc/docker/` | Logs com limite, `live-restore`, `no-new-privileges` |
| `sshd-hardening.conf` | `/etc/ssh/sshd_config.d/10-securo-hardening.conf` | SSH só com chave; o `sed` da instalação troca `SEU_USUARIO` pelo seu |
| `journald-securo.conf` | `/etc/systemd/journald.conf.d/` | Logs do sistema até 200 MB e 1 mês |
| `ufw.sh` | Executado uma vez, com a sua rede como argumento | Regras do firewall |
| `securo-backup.service` / `.timer` | `/etc/systemd/system/` | O backup diário entre 03:30 e 03:50 (o serviço define `HOME=/root`, sem o qual o rclone não acha a configuração) |

### 5.8 [../../.github/workflows/pi-images.yml](../../.github/workflows/pi-images.yml)
A cada push no `deploy`, num runner ARM. O botão "Run workflow" não aparece,
porque ele só existe para workflows do branch padrão (o `main`, que espelha o
upstream); a primeira build sai de um push, mesmo vazio, e para repetir usa-se
"Re-run jobs":
1. só roda fora do repositório oficial;
2. builda backend e frontend em paralelo;
3. passa ao frontend a versão da release, para o app mostrar a versão certa;
4. publica `ghcr.io/zornerick/securo-*:sha-<commit>` (o dono em minúsculas);
5. guarda cache entre builds.

---

## 6. O deploy do zero, passo a passo

Cada passo: **o que** fazer, **por que** e **como saber que deu certo**. Os
comandos estão no README, na seção indicada entre parênteses.

### Fase A: contas (fora do Pi)
1. **Domínio na Cloudflare** (3.1). O túnel e o Access funcionam por domínio.
2. **2FA nas contas** da Cloudflare, do Neon, do GitHub e do registro do
   domínio. Elas são as chaves do reino (seção 9 deste documento).
3. **Access com os 3 e-mails** (3.2), antes do túnel (decisão 4.3).
4. **Túnel e hostname `securo` → `frontend:8080`** (3.3). Guarde o token.
5. **Projeto no Neon** em São Paulo, Postgres 17, 0,25 CU, banco `securo`,
   conexão direta (4). Guarde a URL convertida.
6. **Aplicação no Pluggy**, e cada pessoa conecta os bancos no MeuPluggy (5).
7. **Chave age no PC** (6.1): a pública vai para o `.env`, a privada para o
   gerenciador de senhas.
8. **Bucket no R2**, regra de 90 dias e token (6.2).

### Fase B: o fork (no seu PC)
9. **Fork e branch `deploy` = release + deploy** (0). Deu certo quando o GitHub
   mostra o commit de deploy logo em cima da release.
10. **Ativar as Actions e desligar os workflows do upstream** (0).

### Fase C: o Pi
11. **Sistema, firmware e fuso** (1.1).
12. **Sem Wi-Fi e Bluetooth** (1.2).
13. **Pacotes** (1.3).
14. **Clone do `deploy` em `/opt/securo`** (1.4).
15. **SSH só com chave** (1.5). Deu certo quando uma segunda sessão entra sem
    senha e o `sshd -T` mostra `passwordauthentication no`.
16. **sudo com senha** (1.6).
17. **UFW** (1.7). Deu certo quando `ufw status` mostra só as duas regras do
    SSH (sua rede e link-local IPv6).
18. **Atualizações automáticas e journald** (1.8, 1.9).
19. **Docker**: Compose ≥ 2.24.4, `daemon.json`, grupo (1.10).
20. **Roteador** (2).
21. **rclone como root** (6.3). Deu certo quando `sudo rclone ls` roda sem erro.

### Fase D: primeira subida (README 7)
22. **`.env`** (7.1): gerar a `SECRET_KEY`, preencher o resto e validar com
    `docker compose config`. A validação confirma que cada variável chega aos
    containers antes de existir qualquer dado.
23. **Subir** (7.2). O `migrate` "Exited (0)" prova que o Pi chegou ao Neon e
    criou as tabelas; o cloudflared registra as conexões; o registro aparece
    fechado.
24. **Criar a sua conta pelo `/setup`, imediatamente** (decisão 4.13).
25. **Fuso em Admin Settings** (decisão 4.39).
26. **Criar as outras duas contas**; cada pessoa troca a senha.
27. **Cada pessoa conecta o MeuPluggy** (7.4).
28. **Validar a sincronização** horas depois (7.4).
29. **Validar o IP real** (7.5): a chave no Redis termina com o seu IP público.
30. **Validar o backup**: rodar um, ver no Pi e no R2, testar a restauração no
    PC (7.6).
31. **Ligar o timer** (6.4).

A partir daqui está em produção.

---

## 7. Como o sistema funciona depois de pronto

### 7.1 Alguém abre o app
1. O DNS responde que `securo.example.com` é a Cloudflare.
2. A Cloudflare apresenta o certificado HTTPS.
3. O Access procura o crachá (cookie). Sem ele, pede o e-mail e o código.
4. O pedido desce pelo túnel até o cloudflared, que o entrega ao nginx.
5. O nginx entrega o app ou repassa `/api` ao backend, anotando o IP.
6. O backend consulta o Neon. Se ele estava dormindo, acorda em 1 ou 2
   segundos.
7. O app pede login. O backend conta as tentativas por IP no Redis.
8. Com o login feito, cada pedido leva o token da sessão (24 h) e o workspace
   atual. Cada pessoa só vê o próprio workspace.

### 7.2 Os bancos sincronizam sozinhos
1. Uma vez por dia, o Pluggy atualiza o MeuPluggy de cada pessoa.
2. De hora em hora, o beat põe "sincronizar conexões" na fila do Redis.
3. O worker pega a tarefa e, para cada conexão com mais de 1 h desde a última
   sincronização:
   1. pede ao Pluggy uma chave de API;
   2. pede uma atualização imediata, que o MeuPluggy recusa (esperado);
   3. lê contas, saldos e transações;
   4. grava no Neon o que é novo, aplica as regras e avalia notificações.
4. Uns 5 minutos depois, o Neon volta a dormir.

### 7.3 O backup diário
Entre 03:30 e 03:50, o systemd roda o `backup.sh` como root:
1. `pg_dump` do Neon (que acorda para isso);
2. anexos, `.env` e metadados;
3. tudo cifrado com age, guardado em `/var/backups/securo` e enviado ao R2.

### 7.4 Uma atualização
1. Sai uma release. O app avisa: o navegador consulta o GitHub a cada 6 horas.
   Leia as notas.
2. No PC: `git fetch upstream --tags`, `git merge vX.Y.Z` no `deploy` e
   `git push`.
3. No Pi: `sudo .../update.sh --tag X.Y.Z`. O app fica fora do ar de 20 a 60
   segundos. Se falhar, ele volta sozinho.

Na fase 2, o push dispara o workflow, e o `update.sh` roda sem `--tag`.

### 7.5 Quando algo dá muito errado
| Situação | Caminho |
|---|---|
| Atualização falhou | O `update.sh` já desfez |
| Problema descoberto dias depois | Voltar código e tag e restaurar o backup `pre-update` (README 8.2) |
| Dados apagados por engano | Restaurar o backup da madrugada (perde o que veio depois) |
| Cartão ou Pi perdido, Neon inteiro | Pi novo + `restore.sh --skip-db` (README 8.3) |
| Projeto do Neon perdido | Projeto novo + `restore.sh` completo (README 8.4) |
| Cloudflare fora do ar | `ssh -L 3000:127.0.0.1:3000 ...` pela rede local |

---

## 8. As camadas de segurança

De fora para dentro, cada camada assume que a anterior pode falhar:

| # | Camada | Protege contra |
|---|---|---|
| 1 | Roteador sem portas, UPnP desligado | Varreduras da internet |
| 2 | Borda da Cloudflare | Escuta no caminho e ataques de volume |
| 3 | Access com 3 e-mails | Qualquer pessoa fora da lista, mesmo explorando falhas do app |
| 4 | Login do app, com limite por IP | E-mail vazado; robôs adivinhando senha |
| 5 | Workspaces separados | Uma pessoa vendo os dados de outra |
| 6 | UFW + SSH só com chave e na rede local + sudo com senha | Alguém na sua rede tentando entrar no Pi |
| 7 | Portas do app só em `127.0.0.1` | Aparelhos da rede chegando ao app sem o Access |
| 8 | Neon só com SSL e senha forte | Escuta e acesso ao banco sem credencial |
| 9 | Segredos só no `.env` do Pi (600); `REQUIRE_SECRET_KEY` | Vazamento por git; chave sumindo em silêncio |
| 10 | Backups cifrados com chave fora do Pi | Roubo do Pi ou do token do R2 |
| 11 | Atualizações de segurança automáticas | Falhas conhecidas sem correção |

---

## 9. Como o sistema poderia ser invadido

Do mais provável para o menos provável:

1. **Conta da Cloudflare invadida.** Quem entra nela desliga o Access, põe o
   próprio e-mail ou desvia o túnel. Proteja com senha forte e 2FA (de
   preferência passkey). Vale o mesmo para o registro do domínio.
2. **Conta do Neon invadida.** Dá acesso direto a todos os dados. 2FA.
3. **E-mail de um de vocês invadido.** Passa pelo Access (o código chega no
   e-mail); ainda precisa da senha do Securo. O 2FA no app é o que segura este
   cenário.
4. **Phishing:** uma página falsa que captura e-mail, código e senha. As passkeys
   não funcionam em sites falsos.
5. **Conta do GitHub invadida:** um commit malicioso no `deploy`, que você
   instalaria na próxima atualização. 2FA no GitHub, e leia os commits que o
   `update.sh` mostra antes de confirmar.
6. **Release maliciosa do upstream ou de uma dependência.** Não atualize no dia
   da release e leia as notas.
7. **Roubo do Pi ou do cartão.** O cartão não é cifrado. Quem o leva tem o
   `.env`: a **URL do Neon com a senha**, o token do túnel e a chave do Pluggy.
   O banco do Neon é alcançável pela internet com essa senha, e com o token a
   pessoa pode ligar um cloudflared próprio e receber parte do tráfego. Se o Pi
   sumir, troque nesta ordem:
   1. a senha do banco no Neon (Roles → Reset password);
   2. o token do túnel;
   3. o segredo do Pluggy;
   4. o token do R2.
8. **Vírus num aparelho da sua rede.** Não alcança o app (portas só em
   `127.0.0.1`), e o SSH só aceita chave. A exceção é o computador onde está a
   sua chave SSH: ele já está na rede, então um vírus nele tem chave e acesso
   (decisão 4.29). Daí a senha na chave e o `sudo` com senha.
9. **Root no Pi apagando os backups do R2.** A trava do bucket resolve.
10. **As próprias empresas** (Cloudflare e Neon) têm acesso técnico aos dados.
    É uma questão de confiança.

Consolo: o Open Finance é **somente leitura**. No pior caso, o risco é de
vazamento de dados, não de dinheiro movimentado.

---

## 10. O que foi testado e o que só se valida em produção

### Testado (neste PC, com Docker, em pilhas isoladas)
| Teste | Resultado |
|---|---|
| `docker compose config` com o compose da `v0.23.0` e do `main` | Sem `db`; só `DATABASE_URL` muda; dependências e Redis certos; sem a URL, recusa |
| Imagens para arm64 (backend, frontend, cloudflared, redis) | Existem |
| shellcheck e actionlint | Sem apontamentos |
| Subida contra um "Neon" simulado: Postgres 17 que exige SSL, app com usuário sem superpoderes | App conecta com SSL; sem SSL é recusado; extensões criadas; Redis sem arquivos em disco |
| `backup.sh` | Cifra, conteúdo, envio, trava; metadados sem a senha |
| Senha do banco fora da linha de comando | O `pg_dump` roda com a URL sem senha; a senha está só no ambiente do processo |
| `restore.sh` duas vezes seguidas | Desfaz o que veio depois do backup; a segunda restauração, sobre o schema recriado, também funciona |
| `restore.sh --with-env --skip-db` num "Pi novo" sem `.env` | `.env` do backup no lugar (600), anexos de volta, banco intocado: o que foi lançado depois do backup continua lá |
| `restore.sh` de um backup `0.22.0` sobre a `0.23.0` | Avisa versão e commit diferentes; o `migrate` atualiza o banco restaurado |
| `update.sh` `0.22.0` → `0.23.0` com backend quebrado | 4 migrations aplicadas e desfeitas: as tabelas novas somem, banco na revisão anterior, dados preservados, nenhum dump sem criptografia sobra |
| `update.sh` `0.22.0` → `0.23.0` normal | Ok, dados preservados, nenhum dump sem criptografia sobra |
| `update.sh` com `--tag` diferente da release do `deploy` | Avisa e, com `--yes`, para antes de qualquer backup ou checkout |
| `prune-images.sh` com imagens falsas do Securo e do cloudflared | Apaga as versões antigas, mantém a atual e as de `--keep`, funciona no modo fork, e mantém uma imagem em uso por um container |
| `update.sh` com tag inexistente, alvo sem deploy, arquivo alterado, sem `--tag`, modo fork | Param antes de mexer no app |
| IP real com cloudflared simulado e IP forjado | IP certo; o forjado é ignorado |
| SSH e UFW no Debian trixie | Configuração vence o `50-cloud-init.conf`; comandos válidos |

Para rodar sem root no WSL, a cópia de teste teve três ajustes: sem checagem de
root, a trava em outra pasta e sem `docker image prune`.

### Só se valida em produção
| Item | Onde é conferido | Se falhar |
|---|---|---|
| O Neon de verdade (permissões, acordar, URL) | `migrate` "Exited (0)" na primeira subida | Nada sobe; corrigir a URL |
| Containers em páginas de 16K | Primeira subida | Trocar para 4K (README 10) |
| Túnel e Access | README 3.3 | App inacessível, nunca exposto |
| IP real pelo cloudflared verdadeiro | README 7.5 | Só o limite de tentativas fica compartilhado |
| Scripts como root (o `git` rodando como dono do repositório, a trava em `/run`) | Primeiro `sudo backup.sh` | O backup só lê |
| Backup disparado pelo systemd (`HOME=/root` para o rclone) | `systemctl start securo-backup.service` (README 6.4) | Só o envio ao R2 falha; o backup local fica |
| Pluggy, R2, workflow do fork | README 7.4, 7.6 e 9.1 | Nada no app é afetado |

---

## 11. Riscos e limites conhecidos

1. **Cloudflare e Neon** veem ou guardam os dados (4.1, 4.8). Alternativas:
   Tailscale e banco local.
2. **Limite de horas do Neon:** se acabar, o app para até o mês seguinte.
   Acompanhe Usage, não deixe abas abertas e visíveis o dia todo, e adapte a
   entrega de notificações antes de ligar o Telegram (4.8).
3. **Sem recuperação de conta** (4.14).
4. **Um Pi só:** se cair, o app cai. Atualizações tiram o app do ar por 20 a 60
   segundos.
5. **Sem internet, sem app**, até em casa, porque o banco está fora.
6. **A chave privada do age:** sem ela, nenhum backup abre. Duas cópias, em
   lugares diferentes.
7. **MeuPluggy:** dados uma vez por dia, possível limite de conexões, e o plano
   grátis pode mudar.
8. **O 2FA não é obrigatório no app.**
9. **Sessão do Access expirando** com o app aberto: recarregue a página.
10. **Atualizações não são automáticas**, de propósito.
11. **Chamadas externas:**
    - do Pi: Cloudflare (túnel e R2), Neon, Pluggy, GitHub (o `git fetch` do
      `update.sh` e as imagens no GHCR), Docker Hub (Redis, cloudflared e
      `pgtools`) e o apt. Quando alguém usa ativos: as cotações (Yahoo Finance,
      Banco Central, Ipeadata) e o Tesouro Direto;
    - do navegador de cada pessoa: o widget do Pluggy e a verificação de nova
      versão no GitHub (dá para desligar no app).

---

## 12. Rotina de operação

| Quando | O quê |
|---|---|
| Todo dia (automático) | Backup entre 03:30 e 03:50; atualizações de segurança do Debian |
| Toda semana | Conferir o backup de ontem (`systemctl status securo-backup.service` e o R2) |
| Todo mês | `apt full-upgrade` + firmware + reinício; consumo de horas no Neon |
| A cada release | Ler as notas, fazer o merge no `deploy` e rodar o `update.sh` |
| A cada 3 meses | Testar uma restauração no PC; ver se há cloudflared mais novo |
| Uma vez por ano | Revisar a lista de e-mails do Access e o 2FA das contas |

Comandos úteis no Pi (em `/opt/securo`):

```bash
sudo docker compose ps -a                                # todos os serviços, inclusive os que pararam
sudo docker compose logs --tail 100 backend              # logs da API
sudo docker compose logs --since 3h celery-worker        # sincronizações
sudo docker stats --no-stream                            # memória e CPU
systemctl list-timers securo-backup.timer                # próximo backup
sudo ls -lh /var/backups/securo                          # backups locais
```

---

## 13. Glossário

| Termo | Significado |
|---|---|
| **aarch64 / arm64** | A arquitetura do processador do Pi |
| **age** | Ferramenta de criptografia: cifra com a chave pública, decifra com a privada |
| **Alembic / migration** | A ferramenta e as mudanças versionadas na estrutura do banco |
| **Branch** | Uma linha de desenvolvimento num repositório git (`main`, `deploy`) |
| **Celery** | Tarefas em segundo plano: o worker executa, o beat agenda |
| **CGNAT** | IP público dividido entre vários clientes; impede abrir portas |
| **Cold start** | O tempo que o Neon leva para acordar |
| **Container / imagem / volume** | Programa rodando / pacote imutável / pasta que sobrevive aos containers |
| **CU-hours** | Horas de CPU do Neon (tamanho × tempo acordado) |
| **Fork** | Sua cópia de um repositório do GitHub |
| **Gateway (API)** | Proxy reverso com autenticação, limites e medição de uso (ex.: Kong) |
| **Gateway (de rede)** | O roteador que liga a rede local à internet |
| **GHCR** | O depósito de imagens Docker do GitHub |
| **Health check** | Teste periódico que diz se um serviço está de pé |
| **iptables** | O firewall do Linux por baixo do UFW, que o Docker também altera |
| **Kong** | Um API gateway construído sobre o nginx (OpenResty) |
| **Neon** | Postgres gerenciado, com plano grátis e servidor em São Paulo |
| **nginx** | Servidor web; aqui entrega o app e repassa `/api` |
| **Open Finance** | Compartilhamento regulado de dados bancários, só leitura |
| **Página de memória** | O tamanho dos blocos em que o kernel divide a memória (4K ou 16K) |
| **Passkey** | Login por biometria ou PIN do aparelho, resistente a phishing |
| **pg_dump / pg_restore** | Copiar um banco Postgres para um arquivo e de volta |
| **Pooler (PgBouncer)** | Intermediário que compartilha conexões com o banco |
| **Proxy reverso** | Intermediário que recebe os pedidos em nome dos servidores |
| **R2** | Armazenamento de arquivos da Cloudflare |
| **Rate limit** | Limite de tentativas por intervalo; aqui, por IP |
| **Redis** | Banco em memória, usado como fila e para contadores |
| **Rollback** | Voltar à versão anterior depois de uma atualização que falhou |
| **Schema** | Uma "pasta" de tabelas dentro do banco; o Securo usa só a `public` |
| **SSL/TLS** | A criptografia das conexões (o cadeado) |
| **Transação** | Um conjunto de mudanças no banco que acontece inteiro ou não acontece |
| **Tunnel / Access** | O corredor do Pi até a Cloudflare / o porteiro na calçada |
| **UFW** | Interface simples para o firewall do Linux |
| **Upstream** | O repositório original do Securo |
| **X-Forwarded-For** | Cabeçalho onde cada proxy anota de quem recebeu o pedido |
| **zram** | Swap comprimida dentro da RAM |
