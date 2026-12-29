#!/bin/bash
# ============================================================
# setup.sh — Gerencia o Dashboard Chrome/VPN neste host
#
# Ações:
#   install      Instala/atualiza o painel (Node, Docker, npm, systemd,
#                nginx, Let's Encrypt e swap) — o instalador original.
#   uninstall    Para e remove o serviço, o vhost do painel, a cópia de
#                /opt/chrome-vpn-dashboard e (se pedido) o banco de dados.
#                Docker/Node/nginx/certbot do host ficam de fora.
#   port         Troca a porta local do painel (unit systemd + proxy_pass
#                do nginx). O acesso de fora continua pelo domínio.
#   password     Troca a senha do painel: grava o novo hash no banco e
#                atualiza o unit (o seed só cria o login na 1ª arranque).
#   status       Mostra unit, porta, domínio e estado do nginx.
#
#   ./setup.sh install
#   ./setup.sh install --domain exemplo.com --port 8080
#   ./setup.sh port 8080
#   ./setup.sh password
#   ./setup.sh uninstall --keep-data
# ============================================================

set -e

# --- Constantes do projeto (sobrescrevíveis por ambiente) ----------
SERVICE_NAME="${SERVICE_NAME:-chrome-vpn-dashboard}"
APP_DIR="${APP_DIR:-/opt/chrome-vpn-dashboard}"
# Checkout onde o setup.sh vive: fonte do catálogo de navegadores quando o
# painel ainda não foi instalado em /opt (ver install_browsers).
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
NGINX_SITE="/etc/nginx/sites-available/dashboard"
LOG_FILE="/var/log/chrome-vpn-dashboard.log"

# --- Validadores ------------------------------------------------------
# Domínio: rótulos com letras/números/hífen, separados por ponto, com pelo
# menos um ponto e uma extensão de 2+ letras. Nada de http://, barras,
# espaços ou ponto final (o certificado do Let's Encrypt recusaria).
valid_domain() {
  printf '%s' "$1" | grep -Eq '^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'
}

valid_email() {
  printf '%s' "$1" | grep -Eq '^[^@[:space:]]+@([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'
}

# Usuário do painel: 3 a 32 caracteres, começando por letra/número (evita
# nomes que confundem o systemd ou o formulário de login).
valid_user() {
  printf '%s' "$1" | grep -Eq '^[a-zA-Z0-9][a-zA-Z0-9._-]{2,31}$'
}

# Porta TCP do painel: 1–65535, só dígitos, sem zero à esquerda (senão
# `08080` passaria e o systemd/Node receberiam um valor ambíguo).
valid_port() {
  case "$1" in
    ''|*[!0-9]*|0*|*[[:space:]]*) return 1 ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# Senha do painel: 8+ caracteres, sem espaços (a `Environment=` do systemd
# é delimitada por espaço e o `read -r` não aceitaria bem o resto). `:` é
# permitido: a primeira `=` separa a chave do valor e systemd só quebra no
# espaço. O unit e o `.env` recebem o valor literal, sem interpretação.
valid_pass() {
  case "$1" in
    *[[:space:]]*) return 1 ;;
  esac
  [ ${#1} -ge 8 ]
}

# Token da página /admin/: 12+ caracteres de [A-Za-z0-9._-], sem espaços, `=`
# nem aspas. Vai em `Environment=` do systemd e na URL (?token=), por isso
# nada de caractere especial.
valid_admin_token() {
  [ ${#1} -ge 12 ] || return 1
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._-]+$'
}

# --- Utilitários ------------------------------------------------------
# Tudo aqui mexe em apt, systemd e nginx: sem root o script para no meio.
require_root() {
  if [ "$(id -u)" != "0" ]; then
    echo "❌ Rode como root (ex.: sudo -i, depois ./setup.sh ...)."
    echo "   O script instala pacotes, cria o serviço systemd e configura o nginx."
    exit 1
  fi
}

# Lê uma `Environment=CHAVE=valor` do unit. Vazio se o unit não existir.
unit_env() {
  [ -f "$UNIT_FILE" ] || return 1
  sed -n "s/^Environment=$1=//p" "$UNIT_FILE" | head -1
}

# Troca só o valor de `Environment=CHAVE=` no unit (sem recriar o resto).
set_unit_env() {
  [ -f "$UNIT_FILE" ] || { echo "❌ Unit não encontrado: $UNIT_FILE"; return 1; }
  if grep -q "^Environment=$1=" "$UNIT_FILE"; then
    # Senha pode ter / & \ — escapeia o valor antes de o pôr na substituição.
    local esc="${2//\\/\\\\}"
    esc="${esc//&/\\&}"
    sed -i "s|^Environment=$1=.*|Environment=$1=$esc|" "$UNIT_FILE"
  else
    sed -i "/^\[Service\]/a Environment=$1=$2" "$UNIT_FILE"
  fi
}

# Porta atual do painel: unit (fonte da verdade) e, se não houver unit,
# o proxy_pass do vhost raiz.
current_port() {
  local p
  p=$(unit_env PORT)
  if [ -n "$p" ]; then echo "$p"; return 0; fi
  if [ -f "$NGINX_SITE" ]; then
    grep -oE 'proxy_pass http://localhost:[0-9]+' "$NGINX_SITE" | head -1 | grep -oE '[0-9]+$'
    return 0
  fi
  return 1
}

current_domain() {
  local d
  d=$(unit_env DOMAIN)
  if [ -n "$d" ]; then echo "$d"; return 0; fi
  if [ -f "$NGINX_SITE" ]; then
    grep -oE 'server_name [^;]+' "$NGINX_SITE" | head -1 | awk '{print $2}'
    return 0
  fi
  return 1
}

# Leitura sem eco para senhas; só funciona com terminal. Sem terminal,
# cai para a flag --admin-pass.
read_password_twice() {
  # stdout é o canal de retorno: só o printf final pode escrever nele. Tudo
  # o mais (prompts de erro, quebras de linha) tem de ir para stderr, senão
  # `ADMIN_PASS=$(read_password_twice)` captura o lixo e a validação falha
  # (espaços iniciais -> valid_pass rejeita). O `read -s -p` já imprime o
  # prompt no stderr.
  local senha1 senha2
  while true; do
    if ! read -r -s -p "   Senha (8+ caracteres): " senha1; then
      echo >&2
      echo "❌ Entrada encerrada sem senha informada." >&2
      exit 1
    fi
    echo >&2
    if ! valid_pass "$senha1"; then
      echo "   ✗ Senha curta demais (mínimo 8) ou com espaço." >&2
      continue
    fi
    if ! read -r -s -p "   Repita a senha: " senha2; then
      echo >&2
      echo "❌ Entrada encerrada sem senha informada." >&2
      exit 1
    fi
    echo >&2
    if [ "$senha1" != "$senha2" ]; then
      echo "   ✗ As senhas não conferem. Vamos de novo." >&2
      continue
    fi
    printf '%s' "$senha1"
    return 0
  done
}

# Atualiza o hash da senha no banco. O seed do dashboard só cria o login
# na primeira arranque, por isso trocar só o unit não mudaria a senha em
# uso. O banco fica em $APP_DIR/data/dashboard.db (DATABASE_PATH ou
# produção). Roda o Node do host sobre o node_modules já instalado.
update_password_in_db() {
  local db="$APP_DIR/data/dashboard.db" nova_senha="$1"
  if [ ! -f "$db" ]; then
    echo "ℹ️  Banco ainda não existe ($db) — a senha nova entra no primeiro arranque."
    return 0
  fi
  if ! command -v node >/dev/null 2>&1; then
    echo "⚠️  Node não encontrado: o unit foi atualizado, mas o banco não."
    echo "    Rode ./setup.sh password de novo após instalar o Node."
    return 1
  fi
  DATABASE_PATH="$db" node -e '
    const Database = require("better-sqlite3");
    const bcrypt = require("bcryptjs");
    const db = new Database(process.env.DATABASE_PATH);
    const user = process.env.ADMIN_USER || "admin";
    const next = process.argv[1];
    const hash = bcrypt.hashSync(next, 10);
    const changed = db.prepare("UPDATE users SET password_hash = ? WHERE username = ?").run(hash, user);
    if (changed.changes === 0) {
      console.log(`[setup] usuário ${user} ainda não existe no banco — o seed vai criá-lo com a senha nova.`);
    } else {
      console.log(`[setup] senha de ${user} atualizada no banco.`);
    }
    db.close();
  ' "$nova_senha"
}

# ============================================================
# install
# ============================================================
do_install() {
  BASE_DOMAIN="${BASE_DOMAIN:-}"
  PORT_ARG=""
  EMAIL_ARG=""
  ADMIN_USER_ARG=""
  ADMIN_PASS_ARG=""
  ADMIN_TOKEN_ARG=""
  SENHA_GERADA=0
  ASSUME_YES="${ASSUME_YES:-0}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --domain)    BASE_DOMAIN="${2:-}"; shift 2 2>/dev/null || shift ;;
      --domain=*)  BASE_DOMAIN="${1#*=}"; shift ;;
      --port)      PORT_ARG="${2:-}"; shift 2 2>/dev/null || shift ;;
      --port=*)    PORT_ARG="${1#*=}"; shift ;;
      --email)     EMAIL_ARG="${2:-}"; shift 2 2>/dev/null || shift ;;
      --email=*)   EMAIL_ARG="${1#*=}"; shift ;;
      --admin-user)    ADMIN_USER_ARG="${2:-}"; shift 2 2>/dev/null || shift ;;
      --admin-user=*)  ADMIN_USER_ARG="${1#*=}"; shift ;;
      --admin-pass)    ADMIN_PASS_ARG="${2:-}"; shift 2 2>/dev/null || shift ;;
      --admin-pass=*)  ADMIN_PASS_ARG="${1#*=}"; shift ;;
      --admin-token)   ADMIN_TOKEN_ARG="${2:-}"; shift 2 2>/dev/null || shift ;;
      --admin-token=*) ADMIN_TOKEN_ARG="${1#*=}"; shift ;;
      --yes|-y)    ASSUME_YES=1; shift ;;
      --no-browsers) NO_BROWSERS=1; shift ;;
      --no-browsers=*) NO_BROWSERS="${1#*=}"; shift ;;
      -*) echo "Opção desconhecida: $1 (use ./setup.sh install --help)"; exit 1 ;;
      *)  EMAIL_ARG="$1"; shift ;;   # compatibilidade: 1º argumento era o email
    esac
  done

  require_root

  if [ -z "$BASE_DOMAIN" ]; then
    if [ ! -t 0 ]; then
      echo "❌ Domínio não informado. Use: BASE_DOMAIN=exemplo.com $0 install  (ou --domain exemplo.com)"
      exit 1
    fi
    echo "🌐 Domínio do painel"
    echo "   O painel fica neste domínio e cada instância ganha um subdomínio"
    echo "   (chrome1.<domínio>, chrome2.<domínio>…). O DNS já precisa de apontar"
    echo "   para este servidor — o certificado do Let's Encrypt é pedido agora."
    echo
    while true; do
      if ! read -r -p "   Domínio (ex: exemplo.com): " BASE_DOMAIN; then
        echo
        echo "❌ Entrada encerrada sem domínio informado."
        exit 1
      fi
      if valid_domain "$BASE_DOMAIN"; then break; fi
      echo "   ✗ Domínio inválido. Escreva só o domínio — sem http://, sem barras, sem espaços."
    done
  fi
  if ! valid_domain "$BASE_DOMAIN"; then
    echo "❌ Domínio inválido: \"$BASE_DOMAIN\""
    exit 1
  fi

  # Porta HTTP do painel (onde o vhost raiz do nginx faz proxy_pass). É só
  # uma porta de LOOPBACK: quem entra de fora usa o domínio (80/443 do nginx),
  # nunca esta porta diretamente. Precedência: --port > PORT do ambiente >
  # pergunta (com terminal) > 3001.
  if [ -n "$PORT_ARG" ]; then
    PORT="$PORT_ARG"
  elif [ -n "${PORT:-}" ]; then
    PORT="$PORT"
  else
    PORT=""
    if [ -t 0 ]; then
      echo "🔌 Porta do painel"
      echo "   Porta local onde o dashboard escuta (o nginx faz proxy para ela)."
      echo "   Porta livre no host, entre 1 e 65535 — o acesso de fora continua"
      echo "   pelo domínio (80/443), não por esta porta."
      while true; do
        if ! read -r -p "   Porta [3001]: " resposta_porta; then
          echo
          echo "❌ Entrada encerrada sem porta informada."
          exit 1
        fi
        PORT="${resposta_porta:-3001}"
        if valid_port "$PORT"; then break; fi
        echo "   ✗ Porta inválida (1–65535, só números). A porta $PORT não pode ser usada."
      done
    else
      PORT=3001
    fi
  fi
  if ! valid_port "$PORT"; then
    echo "❌ Porta inválida: \"$PORT\" (use um número entre 1 e 65535)"
    exit 1
  fi
  DASHBOARD_PORT="$PORT"

  BASE_PORT="${BASE_PORT:-4001}"
  PROXY_INJECTOR_BASE_PORT="${PROXY_INJECTOR_BASE_PORT:-8150}"

  EMAIL="${EMAIL_ARG:-${EMAIL:-}}"
  if [ -z "$EMAIL" ]; then
    sugestao="admin@$BASE_DOMAIN"
    if [ -t 0 ]; then
      echo
      echo "📧 Email do certificado (o Let's Encrypt avisa aqui antes de expirar)"
      while true; do
        if ! read -r -p "   Email [$sugestao]: " resposta_email; then
          echo
          echo "❌ Entrada encerrada sem email informado."
          exit 1
        fi
        EMAIL="${resposta_email:-$sugestao}"
        if valid_email "$EMAIL"; then break; fi
        echo "   ✗ Email inválido."
      done
    else
      EMAIL="$sugestao"
    fi
  fi

  ADMIN_USER="${ADMIN_USER_ARG:-${ADMIN_USER:-}}"
  if [ -z "$ADMIN_USER" ]; then
    ADMIN_USER="admin"
    if [ -t 0 ]; then
      echo
      echo "👤 Login do painel"
      while true; do
        if ! read -r -p "   Usuário [$ADMIN_USER]: " resposta_user; then
          echo
          echo "❌ Entrada encerrada sem usuário informado."
          exit 1
        fi
        ADMIN_USER="${resposta_user:-$ADMIN_USER}"
        if valid_user "$ADMIN_USER"; then break; fi
        echo "   ✗ Usuário inválido (3–32 caracteres: letras, números, . _ -)."
      done
    fi
  fi
  if ! valid_user "$ADMIN_USER"; then
    echo "❌ Usuário inválido: \"$ADMIN_USER\""
    exit 1
  fi

  # Senha: digitada duas vezes e sem eco. Sem terminal (CI, cloud-init) é
  # gerada uma aleatória — melhor do que deixar `admin123` num servidor exposto.
  ADMIN_PASS="${ADMIN_PASS_ARG:-${ADMIN_PASS:-}}"
  if [ -z "$ADMIN_PASS" ]; then
    if [ -t 0 ]; then
      ADMIN_PASS=$(read_password_twice)
    else
      ADMIN_PASS="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)"
      SENHA_GERADA=1
    fi
  fi
  if ! valid_pass "$ADMIN_PASS"; then
    echo "❌ Senha inválida: use 8+ caracteres, sem espaços."
    exit 1
  fi

  # Token da página /admin/ (instâncias, proxies e versões, sem login). É
  # digitado, nunca gerado: quem tem ele entra direto, por isso não pode ser o
  # valor fixo que vivia no código. Precedência: --admin-token > ADMIN_PAGE_TOKEN
  # do ambiente > pergunta (com terminal). Sem terminal e sem flag, para.
  ADMIN_PAGE_TOKEN="${ADMIN_TOKEN_ARG:-${ADMIN_PAGE_TOKEN:-}}"
  if [ -z "$ADMIN_PAGE_TOKEN" ]; then
    if [ -t 0 ]; then
      echo
      echo "🔑 Token da página /admin/ (versões, instâncias e proxies)"
      echo "   Escreva um token que só você saiba (12+ caracteres, letras, números, . _ -)."
      echo "   Entre com: https://$BASE_DOMAIN/admin/?token=<token>"
      while true; do
        if ! read -r -p "   Token: " resposta_token; then
          echo
          echo "❌ Entrada encerrada sem token informado."
          exit 1
        fi
        if valid_admin_token "$resposta_token"; then
          ADMIN_PAGE_TOKEN="$resposta_token"
          break
        fi
        echo "   ✗ Token inválido (12+ caracteres: letras, números, . _ -)."
      done
    else
      echo "❌ Token da /admin/ não informado. Use: ADMIN_PAGE_TOKEN=<token> $0 install --yes  (ou --admin-token <token>)"
      exit 1
    fi
  fi
  if ! valid_admin_token "$ADMIN_PAGE_TOKEN"; then
    echo "❌ Token inválido: 12+ caracteres (letras, números, . _ -)."
    exit 1
  fi

  echo "🚀 Dashboard Chrome/VPN - Instalação e Deploy"
  echo "================================================"
  echo "   Domínio : $BASE_DOMAIN"
  echo "   Email   : $EMAIL"
  echo "   Painel  : porta $PORT  |  instâncias: $BASE_PORT+id"
  echo "   Login   : $ADMIN_USER / $ADMIN_PASS"
  echo "   /admin/ : https://$BASE_DOMAIN/admin/?token=$ADMIN_PAGE_TOKEN"
  if [ "$SENHA_GERADA" = "1" ]; then
    echo "   ⚠️  Senha gerada agora — guarde-a: não é mostrada outra vez."
  fi
  echo

  if [ "$ASSUME_YES" != "1" ] && [ -t 0 ]; then
    read -r -p "   Continuar? [S/n] " resposta || true
    case "$resposta" in
      n|N|nao|não|Não|NAO|NÃO) echo "Cancelado."; exit 0 ;;
    esac
  fi

  if ! command -v node &> /dev/null; then
    echo "📦 Instalando Node.js 20..."
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
    apt-get install -y nodejs
  fi
  echo "✅ Node.js $(node --version)"

  # Toolchain p/ compilar módulos nativos (better-sqlite3). O npm usa o
  # prebuild quando ele existe; sem toolchain o build via node-gyp falha
  # silenciosamente (exit 0, só que sem o binário) e o servidor morre no
  # arranque com "Could not locate the bindings file".
  if ! command -v make &> /dev/null || ! command -v g++ &> /dev/null || ! command -v python3 &> /dev/null; then
    echo "📦 Instalando build-essential + python3 (node-gyp)..."
    apt-get update -qq && apt-get install -y build-essential python3
  fi

  # Docker: o dashboard cria containers (navegador, gluetun) e fala com o
  # Docker do HOST — sem ele o painel sobe, mas nenhuma instância é criada.
  if command -v docker &> /dev/null && docker info &> /dev/null; then
    echo "✅ Docker $(docker --version | cut -d' ' -f3 | tr -d ',')"
  else
    echo "📦 Instalando Docker..."
    if curl -fsSL https://get.docker.com | sh; then
      systemctl enable --now docker >/dev/null 2>&1 || true
      sleep 3
      if docker info &> /dev/null; then
        echo "✅ Docker $(docker --version | cut -d' ' -f3 | tr -d ',')"
      else
        echo "⚠️  Docker instalado, mas o daemon não responde: verifique 'systemctl status docker'."
      fi
    else
      echo "⚠️  Não consegui instalar o Docker automaticamente."
      echo "    Instale à mão (https://docs.docker.com/engine/install/) e rode este script de novo."
    fi
  fi

  sudo mkdir -p "$APP_DIR"
  sudo cp -r . "$APP_DIR/"
  cd "$APP_DIR"

  # better-sqlite3 é nativo: sem o binário, o servidor falha no arranque.
  # Se a saída falhar, ou se o .node não existir depois, a instalação não
  # pode ser declarada pronta — melhor parar aqui com o erro visível.
  echo "📦 Instalando dependências npm..."
  if ! npm install --omit=dev --no-audit --no-fund --no-progress; then
    echo "❌ npm install falhou — verifique o log acima e rode de novo."
    exit 1
  fi
  # `require` sozinho não prova nada: o pacote carrega com `new Database()`
  # falhando ("Could not locate the bindings file") quando o binário nativo
  # falta. Abre uma base :memory: — só passa se o .node existir e funcionar.
  if ! node -e "const m=require('better-sqlite3'); const db=new m(':memory:'); db.exec('CREATE TABLE t (x INTEGER)'); db.prepare('INSERT INTO t VALUES (42)').run(); if (db.prepare('SELECT x FROM t').get().x !== 42) process.exit(1);"; then
    echo "❌ better-sqlite3 sem binário nativo após o npm install."
    echo "   Faltou toolchain (build-essential/python3) ou a rede do prebuild."
    echo "   Reconstruindo com a toolchain..."
    if npm rebuild better-sqlite3 --build-from-source && node -e "const m=require('better-sqlite3'); new m(':memory:').exec('CREATE TABLE t (x INTEGER)');"; then
      echo "✅ better-sqlite3 reconstruído a partir do fonte."
    else
      echo "❌ A reconstrução falhou — instale e rode de novo:"
      echo "   apt-get install -y build-essential python3"
      exit 1
    fi
  fi
  mkdir -p "$APP_DIR/data"

  # Matar processos anteriores se existirem (só do próprio dashboard)
  pkill -f "$APP_DIR.*node src/server.js" 2>/dev/null || true
  sleep 1

  # Arquivo de ambiente (referência; a fonte da verdade é o systemd — o
  # dashboard NÃO lê .env, só process.env). Mantido para documentar as
  # variáveis; o unit carrega os mesmos valores via Environment=.
  if [ ! -f "$APP_DIR/.env" ]; then
    cat > "$APP_DIR/.env" << EOF
DOMAIN=$BASE_DOMAIN
PORT=$PORT
BASE_PORT=$BASE_PORT
MAX_INSTANCES=${MAX_INSTANCES:-20}
JWT_SECRET=${JWT_SECRET:-$(openssl rand -hex 32)}
SESSION_EXPIRY=${SESSION_EXPIRY:-86400}
ADMIN_USER=${ADMIN_USER:-admin}
ADMIN_PASS=${ADMIN_PASS:-admin123}
ADMIN_PAGE_TOKEN=$ADMIN_PAGE_TOKEN
NGINX_ENABLED=true
PROXY_INJECTOR_BASE_PORT=$PROXY_INJECTOR_BASE_PORT
CERTBOT_EMAIL=$EMAIL
# CloakBrowser (antidetect). Imagem oficial + imagem derivada local com
# KasmVNC e áudio (ver deploy/browser-image/). A FREE usa a imagem ANTIGA
# (v146 / tag 0.5.12) — o binário vem dentro e não pede chave; o :latest é
# a imagem nova, que baixa o binário no primeiro arranque e exige chave.
CLOAKBROWSER_IMAGE_FREE=cloakhq/cloakbrowser:0.5.12
CLOAKBROWSER_IMAGE_PRO=cloakhq/cloakbrowser:latest
CLOAKBROWSER_IMAGE=cloakhq/cloakbrowser:latest
BROWSER_IMAGE=chrome-vpn-dashboard-browser:latest
KASM_PORT=9225
# Áudio do container: taxa e canais do PCM que vai para o cliente web
# (24000 x 1 canal ≈ 48 kB/s). Ver deploy/browser-image/audio-bridge.py.
AUDIO_RATE=24000
AUDIO_CHANNELS=1
# Envio de ficheiros para o perfil: 0 = SEM teto (o limite é o disco).
MAX_UPLOAD_BYTES=0
EOF
    echo "⚠️  Edite $APP_DIR/.env (referência) e o JWT_SECRET no unit systemd!"
    chmod 600 "$APP_DIR/.env"
  fi

  echo ""
  echo "🌐 Configurando Nginx + HTTPS..."
  apt-get install -y nginx certbot python3-certbot-nginx openssl curl

  # Serviço systemd (fonte da verdade do ambiente: o dashboard lê
  # process.env, NÃO .env — daí as variáveis irem em Environment=).
  echo "⚙️ Criando serviço systemd ($SERVICE_NAME)..."
  sudo tee "/etc/systemd/system/${SERVICE_NAME}.service" > /dev/null << EOF
[Unit]
Description=Chrome VPN Dashboard ($BASE_DOMAIN)
Documentation=https://github.com/faizalsalato/Chrome-VPN-Dashboard
After=network.target docker.service
Wants=docker.service

[Service]
Type=simple
WorkingDirectory=$APP_DIR
Environment=PORT=$PORT
Environment=DOMAIN=$BASE_DOMAIN
Environment=BASE_PORT=$BASE_PORT
Environment=MAX_INSTANCES=${MAX_INSTANCES:-20}
Environment=JWT_SECRET=${JWT_SECRET:-change-this-secret}
Environment=SESSION_EXPIRY=${SESSION_EXPIRY:-86400}
Environment=ADMIN_USER=${ADMIN_USER:-admin}
Environment=ADMIN_PASS=${ADMIN_PASS:-admin123}
Environment=ADMIN_PAGE_TOKEN=$ADMIN_PAGE_TOKEN
Environment=NGINX_ENABLED=true
Environment=PROXY_INJECTOR_BASE_PORT=$PROXY_INJECTOR_BASE_PORT
Environment=CERTBOT_EMAIL=$EMAIL
# CloakBrowser / KasmVNC (tela + áudio) e envio de ficheiros
Environment=CLOAKBROWSER_IMAGE_FREE=cloakhq/cloakbrowser:0.5.12
Environment=CLOAKBROWSER_IMAGE_PRO=cloakhq/cloakbrowser:latest
Environment=CLOAKBROWSER_IMAGE=cloakhq/cloakbrowser:latest
Environment=BROWSER_IMAGE=chrome-vpn-dashboard-browser:latest
Environment=KASM_PORT=9225
# Qualidade/ritmo da tela do KasmVNC (sobem sem reconstruir a imagem; o
# default do Dockerfile é 30/4/7/6 — os valores abaixo espelham esse default).
Environment=KASM_FRAME_RATE=30
Environment=KASM_QUALITY_MIN=4
Environment=KASM_QUALITY_MAX=7
Environment=KASM_VIDEO_QUALITY=6
Environment=AUDIO_RATE=24000
Environment=AUDIO_CHANNELS=1
Environment=MAX_UPLOAD_BYTES=0
ExecStart=/usr/bin/node src/server.js
Restart=always
RestartSec=3
StandardOutput=append:/var/log/chrome-vpn-dashboard.log
StandardError=append:/var/log/chrome-vpn-dashboard.log

[Install]
WantedBy=multi-user.target
EOF

  # O unit carrega o JWT e a senha do painel em Environment=: fica 600 (só root).
  sudo chmod 600 "/etc/systemd/system/${SERVICE_NAME}.service"
  sudo systemctl daemon-reload
  sudo systemctl enable "$SERVICE_NAME"
  sudo systemctl restart "$SERVICE_NAME"

  echo "📝 Criando configuração Nginx..."
  cat > /etc/nginx/sites-available/dashboard <<EOF
server {
    listen 80;
    server_name $BASE_DOMAIN;

    # Envio de ficheiros para o perfil da instância (botão ⬆ Enviar): SEM teto de
    # corpo — o padrão do nginx é 1 MB, que barrava até fotos. O pedido também
    # não é bufferizado: o ficheiro passa direto para o dashboard, que o grava
    # em streaming (o limite real é o espaço em disco).
    client_max_body_size 0;

    location / {
        proxy_pass http://localhost:$DASHBOARD_PORT;
        proxy_request_buffering off;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
EOF

  ln -sf /etc/nginx/sites-available/dashboard /etc/nginx/sites-enabled/dashboard
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  systemctl reload nginx
  echo "✅ Nginx configurado (HTTP)"

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    echo "ℹ️  ufw ativo — confirme que 80 e 443 estão liberados:"
    echo "    ufw allow 80/tcp && ufw allow 443/tcp"
  fi

  obter_certificado "$BASE_DOMAIN" "$EMAIL"

  # Swap (uma vez: repetir o install não recria o ficheiro)
  if ! swapon --show | grep -q '/swapfile'; then
    if [ ! -f /swapfile ]; then
      sudo fallocate -l "${SWAP_SIZE:-12G}" /swapfile
      sudo chmod 600 /swapfile
      sudo mkswap /swapfile
    fi
    sudo swapon /swapfile
  fi
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab > /dev/null

  # Imagens dos navegadores + gluetun: sem isto a primeira instância fica a
  # baixar GB de registry e a construir derivadas no meio da criação — e o
  # operador só descobre quando a instância demora. Pré-carrega aqui (ou
  # depois, com ./setup.sh browsers). Não aborta a instalação se falhar:
  # o painel sobe de qualquer forma, e a página /admin/ oferece instalar.
  if [ "${NO_BROWSERS:-0}" != "1" ]; then
    # O install sem --yes é interativo: a escolha dos navegadores também é.
    # Com --yes (CI/cloud-init) ou sem terminal, pré-carrega tudo.
    if [ "${ASSUME_YES:-0}" = "1" ] || ! [ -t 0 ]; then
      install_browsers "--all" || echo "⚠️  Pré-carregamento das imagens falhou (o painel já está a rodar). Rode ./setup.sh browsers de novo."
    else
      # Não capturar em $(): o menu precisa do terminal real. O resultado
      # volta em $GLOB_REPLY (ver ask_browser_menu).
      if ask_browser_menu; then
        install_browsers "$GLOB_REPLY" || echo "⚠️  Pré-carregamento das imagens falhou (o painel já está a rodar). Rode ./setup.sh browsers de novo."
      fi
    fi
  fi

  echo ""
  echo "✅ Dashboard instalado e rodando na porta $PORT!"
  echo "📍 https://$BASE_DOMAIN"
  echo ""
  echo "Comandos úteis:"
  echo "  systemctl status $SERVICE_NAME      # Ver status"
  echo "  systemctl restart $SERVICE_NAME     # Reiniciar"
  echo "  tail -f $LOG_FILE                   # Ver logs"
  echo ""
  echo "🔐 Login do painel: ${ADMIN_USER} / ${ADMIN_PASS}"
  echo "   /admin/   : https://$BASE_DOMAIN/admin/?token=$ADMIN_PAGE_TOKEN"
  echo "   /versões  : https://$BASE_DOMAIN/admin/versoes?token=$ADMIN_PAGE_TOKEN"
  echo "   Para trocar a senha depois: ./setup.sh password"
  echo "   Para trocar o token depois: ./setup.sh token"
  echo "   Para trocar a porta depois: ./setup.sh port <nova-porta>"
  echo "   Para instalar os navegadores depois: ./setup.sh browsers"
}

# Certificado do painel (o wildcard por subdomínio não é coberto aqui — cada
# instância pede o seu cert quando é criada pelo dashboard).
obter_certificado() {
  local BASE_DOMAIN="$1" EMAIL="$2"
  echo "🔒 Obtendo certificado SSL..."
  # Sem --account, o certbot --non-interactive recusa-se a escolher quando o
  # host já tem mais de uma conta registada ("Please choose an account") — foi o
  # que parou esta instalação. A escolha é feita lendo os diretórios de contas
  # (accounts/<servidor>/<caminho>/<conta>/regr.json): prefere a conta cujo
  # "contact" contém o email informado; senão, a mais recente (maior "created").
  # Sem nenhuma conta, o certbot cria a primeira e o -m volta a valer.
  #
  # O regr.json NÃO tem campo "email": o contacto vai em "contact": ["mailto:…"]
  # (o que o `certbot accounts list` mostra como "Email"). Procurar por "email"
  # nunca acertaria e o fallback "mais recente" mascarava o erro.
  #
  # Se a busca não achar nenhuma conta (path do certbot diferente), o instalador
  # diz isso em vez de cair no -m e morrer de novo no "Please choose an account".
  CERTBOT_ACCOUNT=""
  # `find` em vez de glob com profundidade fixa: a profundidade real de
  # /etc/letsencrypt/accounts varia entre versões do certbot, e um glob errado
  # achava ZERO contas e caía no -m (o "Please choose an account" voltava).
  CERTBOT_REGR_FILES=()
  while IFS= read -r -d '' regr; do
    CERTBOT_REGR_FILES+=("$regr")
  done < <(find /etc/letsencrypt/accounts -name regr.json -print0 2>/dev/null)
  CERTBOT_FOUND=${#CERTBOT_REGR_FILES[@]}
  # ${array[@]:-} em vez de ${array[@]}: com set -u e array vazio, a expansão
  # falha no bash antigo. Sem isto, host sem contas nem chegaria ao ramo de -m.
  for regr in "${CERTBOT_REGR_FILES[@]:-}"; do
    [ -n "$regr" ] || continue
    if grep -qF "\"mailto:$EMAIL\"" "$regr" 2>/dev/null; then
      CERTBOT_ACCOUNT=$(basename "$(dirname "$regr")")
      break
    fi
  done
  if [ -z "$CERTBOT_ACCOUNT" ] && [ "$CERTBOT_FOUND" -gt 0 ]; then
    latest_ts=""
    for regr in "${CERTBOT_REGR_FILES[@]:-}"; do
      [ -n "$regr" ] || continue
      # grep -oE em vez de sed com .* guloso: o formato real do regr.json varia
      # (pretty-printed, minificado, "created" aninhado) e o sed antigo não
      # extraía nada de nenhum ficheiro real — foi o "nenhuma é utilizável".
      ts=$(grep -oE '"created"[[:space:]]*:[[:space:]]*"[^"]+"' "$regr" 2>/dev/null | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
      if [ -n "$ts" ] && [ "$ts" \> "$latest_ts" ]; then
        latest_ts="$ts"
        CERTBOT_ACCOUNT=$(basename "$(dirname "$regr")")
      fi
    done
  fi
  if [ -z "$CERTBOT_ACCOUNT" ] && [ "$CERTBOT_FOUND" -gt 0 ]; then
    # Nenhum `created` legível: a conta mais recente pelo mtime do regr.json
    # (quando o certbot a criou), que não depende do formato do JSON.
    latest_mtime=0
    for regr in "${CERTBOT_REGR_FILES[@]:-}"; do
      [ -n "$regr" ] || continue
      mtime=$(stat -c %Y "$regr" 2>/dev/null || echo 0)
      if [ "$mtime" -gt "$latest_mtime" ]; then
        latest_mtime="$mtime"
        CERTBOT_ACCOUNT=$(basename "$(dirname "$regr")")
      fi
    done
  fi
  if [ -n "$CERTBOT_ACCOUNT" ]; then
    echo "   Certbot: usando a conta já registada $CERTBOT_ACCOUNT ($CERTBOT_FOUND conta(s) no host)"
    # A conta já tem email registado: -m só serviria para criar uma nova, e um
    # email diferente do da conta faz o certbot recusar.
    certbot --nginx -d "$BASE_DOMAIN" --non-interactive --agree-tos --redirect --account "$CERTBOT_ACCOUNT"
  elif [ "$CERTBOT_FOUND" -eq 0 ]; then
    echo "   Certbot: nenhuma conta encontrada em /etc/letsencrypt/accounts/ — criando a primeira com -m $EMAIL"
    certbot --nginx -d "$BASE_DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
  else
    echo "   Certbot: contas encontradas, mas nenhuma é utilizável — diagnóstico:"
    for regr in "${CERTBOT_REGR_FILES[@]:-}"; do
      [ -n "$regr" ] || continue
      echo "     $regr"
      grep -oE '"(contact|created)"[[:space:]]*:[[:space:]]*(\[[^]]*\]|"[^"]*")' "$regr" 2>/dev/null | head -2 | sed 's/^/       /'
    done
    exit 1
  fi
}

# ============================================================
# browsers — instala as imagens que as instâncias precisam
#
# As imagens derivadas (Chromium sem --test-type, CloakBrowser com KasmVNC)
# NÃO existem em registry: só a base é baixada, e a derivada é construída
# localmente a partir do Dockerfile de deploy/. Por isso o `docker pull`
# sozinho não chega. A fonte da verdade é o browser-catalog.service do app
# (o mesmo que a página /admin/ usa) — o script só o chama, com os envs
# do unit, para não divergir de CLOAKBROWSER_IMAGE/CHROMIUM_IMAGE.
# ============================================================
install_browsers() {
  local browsers_list="$1"

  # Fonte do catálogo: a cópia de /opt (painel já instalado) tem precedência,
  # senão o checkout onde o setup.sh roda. Instalar navegadores não exige
  # painel instalado — mas exige os Dockerfiles de deploy/ e o node_modules
  # para carregar o catálogo. APP_DIR continua sendo o destino do install,
  # nunca a fonte quando o script roda do checkout.
  # O catálogo só usa dockerode (deps de runtime, não better-sqlite3): dá
  # para gerar um node_modules mínimo só com o que é preciso, em vez de um
  # `npm install` completo — e é exatamente o que falta num checkout fresco.
  local app_src=""
  for candidato in "$APP_DIR" "${SCRIPT_DIR:-$PWD}"; do
    if [ -f "$candidato/src/services/browser-catalog.service.js" ] \
       && [ -f "$candidato/deploy/chromium-image/Dockerfile" ] \
       && [ -f "$candidato/deploy/browser-image/Dockerfile" ] \
       && [ -f "$candidato/package.json" ]; then
      app_src="$candidato"
      break
    fi
  done
  if [ -z "$app_src" ]; then
    echo "❌ Catálogo não encontrado: nem em $APP_DIR, nem no checkout do setup.sh."
    echo "   Rode ./setup.sh install primeiro, ou, no checkout, faça npm install."
    return 1
  fi

  if [ ! -d "$app_src/node_modules/dockerode" ]; then
    if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
      echo "❌ node/npm ausentes e $app_src sem node_modules. Rode ./setup.sh install primeiro."
      return 1
    fi
    echo "📦 Instalando as dependências do catálogo em $app_src (só o que os navegadores precisam)..."
    # --omit=dev --ignore-scripts: sem Jest e sem o build nativo do better-sqlite3,
    # que o catálogo nem usa — mas sem --ignore-scripts o install trava em hosts sem toolchain.
    (cd "$app_src" && npm install --omit=dev --ignore-scripts --no-audit --no-fund) || {
      echo "❌ npm install falhou em $app_src. Rode './setup.sh install' ou tente de novo."
      return 1
    }
    if [ ! -d "$app_src/node_modules/dockerode" ]; then
      echo "❌ node_modules gerado, mas dockerode não apareceu em $app_src."
      return 1
    fi
  fi

  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "❌ Docker não responde. Instale o Docker e rode de novo."
    return 1
  fi

  # Os defaults espelham o que o unit/systemd carrega (ver do_install). A
  # free é a imagem ANTIGA (v146 / 0.5.12, binário dentro, sem chave) — o
  # `baseImage('free')` do serviço já usa essa tag por defeito, mas passá-la
  # aqui deixa o build explícito mesmo com o `CLOAKBROWSER_IMAGE=:latest`
  # no ambiente herdado do shell.
  local cloak_img="${CLOAKBROWSER_IMAGE_FREE:-cloakhq/cloakbrowser:0.5.12}"
  local chromium_img="${CHROMIUM_BASE_IMAGE:-lscr.io/linuxserver/chromium:latest}"
  local browser_img="${BROWSER_IMAGE:-chrome-vpn-dashboard-browser:latest}"
  local chromium_derived="${CHROMIUM_IMAGE:-chrome-vpn-dashboard-chromium:latest}"

  # `--all` é o padrão; com uma lista, instala só esses. CloakBrowser
  # instala só a edição free — a Pro precisa de chave e fica para /admin/.
  local resultado
  # O nome da escolha viaja por env (SETUP_BROWSERS), não por process.argv:
  # `node -e '...' --all` faz o Node interpretar `--all` como opção própria
  # e morrer com "bad option" — o 0 do menu é o único caminho que passa
  # por aqui com `--all`. `--` não resolve: desloca o argv[1] e a lista
  # viraria undefined.
  resultado=$(cd "$app_src" && SETUP_BROWSERS="${browsers_list:---all}" \
    CLOAKBROWSER_IMAGE_FREE="$cloak_img" CHROMIUM_BASE_IMAGE="$chromium_img" \
    BROWSER_IMAGE="$browser_img" CHROMIUM_IMAGE="$chromium_derived" \
    node -e '
      const catalog = require("./src/services/browser-catalog.service");
      (async () => {
        const names = process.env.SETUP_BROWSERS || "--all";
        const wanted = names === "--all" ? null : names.split(",");
        const results = wanted ? [] : await catalog.ensureAll();
        if (wanted) {
          for (const name of wanted) {
            if (name === "gluetun") results.push(await catalog.ensureGluetun());
            else results.push(await catalog.ensureBrowser(name));
          }
        }
        for (const r of results) {
          console.log(`[setup] ${r.browser}: ${r.image}${r.built ? " (derivada construída)" : ""}${r.already ? " (já estava)" : ""}`);
        }
      })().catch((err) => { console.error("[setup] " + err.message); process.exit(1); });
    ') || return 1
  printf '%s\n' "$resultado"

  echo "✅ Imagens prontas. A primeira instância sobe sem baixar nada."
  return 0
}

# Menu numerado de navegadores. A ordem é FIXA e espelha o catálogo
# (browser-catalog.service): 1 = gluetun, 2 = Chromium, 3 = CloakBrowser,
# 4 = Firefox, 5 = Brave, 0 = tudo. As flags continuam aceitando nomes
# (scripts/CI) — o menu é só a forma interativa, não a única.
BROWSER_MENU_NAMES=(gluetun chromium cloakbrowser firefox brave)
BROWSER_MENU_LABELS=(
  "Gluetun — túnel VPN (modo VPN)"
  "Chromium — derivada local sem --test-type"
  "CloakBrowser — derivada local com KasmVNC (edição free)"
  "Firefox — imagem oficial LinuxServer"
  "Brave — imagem oficial LinuxServer (legado)"
)

# Resolve a escolha do menu (um número, uma lista separada por vírgula ou
# "0" para tudo) para a lista de nomes que install_browsers entende.
# Devolve 1 se a entrada for inválida — sem rodar nada.
resolve_browser_choice() {
  local entrada="$1"
  case "$entrada" in
    0|todas|todos|all) printf '%s' "--all"; return 0 ;;
    ""|,*|*,|*,,*) return 1 ;;   # vírgula no início/fim ou repetida não é lista
  esac
  local part idx nome resultado=""
  local IFS=,
  for part in $entrada; do
    case "$part" in
      ''|*[!0-9]*|0*|*[[:space:]]*) return 1 ;;
    esac
    idx=$((10#$part))
    if [ "$idx" -lt 1 ] || [ "$idx" -gt "${#BROWSER_MENU_NAMES[@]}" ]; then
      return 1
    fi
    nome="${BROWSER_MENU_NAMES[$((idx - 1))]}"
    # Escolher o mesmo navegador duas vezes não instala duas vezes.
    case ",$resultado," in *",$nome,"*) ;; *) resultado="${resultado:+$resultado,}$nome" ;; esac
  done
  printf '%s' "$resultado"
  return 0
}

# Mostra o menu e devolve a lista de nomes em $GLOB_REPLY. Os rótulos vão
# para stderr e o read lê de /dev/tty: a função NÃO pode ser chamada em
# `lista=$(ask_browser_menu)`, porque a captura de stdout vira um pipe e
# o `[ -t 0 ]` passa a ser falso (a lista nunca aparecia). Sem terminal,
# não pergunta: devolve "--all" (o comportamento sem-interação de sempre).
ask_browser_menu() {
  GLOB_REPLY="--all"
  if ! [ -t 0 ]; then
    return 0
  fi
  local i
  echo "🌐 Quais navegadores instalar?" >&2
  for i in "${!BROWSER_MENU_NAMES[@]}"; do
    printf '   %d) %s\n' "$((i + 1))" "${BROWSER_MENU_LABELS[$i]}" >&2
  done
  echo "   0) Todas as imagens (gluetun + navegadores)" >&2
  echo "   Várias: separe por vírgula (ex.: 1,2,4)" >&2
  while true; do
    if ! read -r -p "   Escolha [0]: " escolha < /dev/tty; then
      echo >&2
      echo "❌ Entrada encerrada sem escolha." >&2
      return 1
    fi
    if GLOB_REPLY=$(resolve_browser_choice "${escolha:-0}" 2>/dev/null); then
      return 0
    fi
    echo "   ✗ Escolha inválida: use 0–${#BROWSER_MENU_NAMES[@]}, separados por vírgula." >&2
  done
}

do_browsers() {
  local lista=""
  case "${1:-}" in
    --help|-h) usage_browsers; return 0 ;;
    --all)     lista="--all" ;;
    --*) echo "❌ Opção desconhecida: $1 (use ./setup.sh browsers [--all | <número>... | <nome>...])" >&2; return 1 ;;
    *)   lista="$*" ;;
  esac

  # Só lista numérica sem vírgula (ex.: `2` ou `2 4`) vira menu; nomes e
  # `--all` passam direto (CI/script). "2 4" e "2,4" chegam aqui como uma
  # string só — resolvemos a lista de uma vez.
  if [ -n "$lista" ] && [ "$lista" != "--all" ] && [ "$lista" != "all" ]; then
    case "$lista" in
      *[!0-9[:space:],]*)
        # Nomes (chromium firefox...) — o catálogo valida.
        require_root
        install_browsers "$(printf '%s' "$lista" | tr ' ' ',')"
        return $?
        ;;
      *)
        lista="${lista// /,}"
        require_root
        if ! lista=$(resolve_browser_choice "$lista"); then
          echo "❌ Escolha inválida: $1 — use números de 1 a ${#BROWSER_MENU_NAMES[@]} (ou nomes)."
          return 1
        fi
        install_browsers "$lista"
        return $?
        ;;
    esac
  fi

  require_root
  if [ -z "$lista" ]; then
    # ask_browser_menu escreve em $GLOB_REPLY (não em stdout): capturar o
    # stdout aqui quebraria o `[ -t 0 ]` e a lista nunca seria impressa.
    ask_browser_menu || return 1
    lista="$GLOB_REPLY"
  fi
  install_browsers "$lista"
}

usage_browsers() {
  cat <<'USO'
Uso: ./setup.sh browsers [--all | <número>... | <nome>...]

Menu interativo (digite o número, ou vários separados por vírgula):
  1) gluetun         2) chromium         3) cloakbrowser
  4) firefox         5) brave           0) todas

./setup.sh browsers 2 4          # só Chromium e Firefox
./setup.sh browsers chromium     # por nome (CI/script)
./setup.sh browsers --all        # tudo, sem perguntar

As derivadas são construídas localmente a partir de deploy/browser-image
e deploy/chromium-image. O CloakBrowser Pro (binário do vendor com chave)
não entra aqui: é baixado por instância, na página /admin/.
USO
}

# ============================================================
# port — troca a porta local (unit + nginx)
# ============================================================
do_port() {
  local nova_porta=""
  case "${1:-}" in
    --*) echo "❌ Uso: ./setup.sh port <nova-porta>" >&2; return 1 ;;
    *)   nova_porta="${1:-}" ;;
  esac
  if [ -z "$nova_porta" ] && [ -t 0 ]; then
    echo "🔌 Nova porta do painel (atual: $(current_port 2>/dev/null || echo 'desconhecida'))"
    echo "   Porta local onde o dashboard escuta (o nginx faz proxy para ela)."
    echo "   O acesso de fora continua pelo domínio (80/443), não por esta porta."
    while true; do
      if ! read -r -p "   Nova porta: " nova_porta; then
        echo
        echo "❌ Entrada encerrada sem porta informada."
        exit 1
      fi
      if valid_port "$nova_porta"; then break; fi
      echo "   ✗ Porta inválida (1–65535, só números)."
    done
  fi
  if ! valid_port "$nova_porta"; then
    echo "❌ Porta inválida: \"$nova_porta\" (use um número entre 1 e 65535)"
    return 1
  fi

  require_root
  [ -f "$UNIT_FILE" ] || { echo "❌ Não instalado: unit não encontrado ($UNIT_FILE). Rode ./setup.sh install primeiro."; return 1; }
  local atual
  atual=$(current_port 2>/dev/null || echo "")
  if [ "$atual" = "$nova_porta" ]; then
    echo "   Porta já é $nova_porta — nada a fazer."
    return 0
  fi

  # Porta ocupada por outro processo não é do nosso serviço: avisar, não
  # atropelar. Só se o processo não for o próprio dashboard.
  if command -v ss >/dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -q ":$nova_porta "; then
    echo "⚠️  Porta $nova_porta já está em uso por outro processo (ss):"
    ss -tlnp 2>/dev/null | grep ":$nova_porta "
    echo "   Use outra porta, ou pare o processo antes de trocar."
    return 1
  fi

  echo "🔌 A trocar a porta $atual → $nova_porta..."
  set_unit_env PORT "$nova_porta"

  if [ -f "$NGINX_SITE" ]; then
    if grep -qE 'proxy_pass http://localhost:[0-9]+;' "$NGINX_SITE"; then
      sed -i "s|proxy_pass http://localhost:[0-9]*;|proxy_pass http://localhost:$nova_porta;|" "$NGINX_SITE"
      echo "   proxy_pass do nginx atualizado."
    else
      echo "⚠️  Vhost $NGINX_SITE não tem proxy_pass http://localhost:<porta> — ajuste à mão."
    fi
    if ! nginx -t; then
      echo "❌ nginx -t falhou — o unit já tem a porta nova, mas o nginx não foi recarregado."
      echo "   Corrija $NGINX_SITE e rode 'systemctl reload nginx'."
      return 1
    fi
    systemctl reload nginx
    echo "   nginx recarregado."
  else
    echo "ℹ️  Sem vhost $NGINX_SITE — só o unit foi atualizado."
  fi

  systemctl daemon-reload
  systemctl restart "$SERVICE_NAME"
  sleep 1
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo "✅ Painel rodando na porta $nova_porta."
    local dominio
    dominio=$(current_domain 2>/dev/null || echo "")
    [ -n "$dominio" ] && echo "📍 https://$dominio"
  else
    echo "❌ Serviço não subiu após a troca. Verifique: journalctl -u $SERVICE_NAME -n 50"
    return 1
  fi
}

# ============================================================
# password — troca a senha do painel
# ============================================================
do_password() {
  local nova_senha="" admin_user=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --admin-pass)    nova_senha="${2:-}"; shift 2 2>/dev/null || shift ;;
      --admin-pass=*)  nova_senha="${1#*=}"; shift ;;
      --admin-user)    admin_user="${2:-}"; shift 2 2>/dev/null || shift ;;
      --admin-user=*)  admin_user="${1#*=}"; shift ;;
      --*) echo "❌ Opção desconhecida: $1 (use ./setup.sh password [--admin-pass <senha>])" >&2; return 1 ;;
      *) echo "❌ Uso: ./setup.sh password [--admin-pass <senha>] [--admin-user <nome>]" >&2; return 1 ;;
    esac
  done

  require_root
  [ -f "$UNIT_FILE" ] || { echo "❌ Não instalado: unit não encontrado ($UNIT_FILE). Rode ./setup.sh install primeiro."; return 1; }

  if [ -z "$admin_user" ]; then
    admin_user=$(unit_env ADMIN_USER)
    [ -n "$admin_user" ] || admin_user="admin"
  fi
  if ! valid_user "$admin_user"; then
    echo "❌ Usuário inválido: \"$admin_user\""
    return 1
  fi

  if [ -n "$nova_senha" ]; then
    if ! valid_pass "$nova_senha"; then
      echo "❌ Senha inválida: use 8+ caracteres, sem espaços."
      return 1
    fi
  elif [ -t 0 ]; then
    nova_senha=$(read_password_twice)
  else
    echo "❌ Sem terminal: passe --admin-pass <senha>."
    return 1
  fi

  echo "🔑 A trocar a senha do usuário $admin_user..."
  # 1. O banco é o que o login usa — atualiza primeiro. Se falhar, o unit
  # já não serve de nada (o seed só corre na 1ª arranque), por isso o
  # script para em vez de anunciar sucesso.
  ADMIN_USER="$admin_user" update_password_in_db "$nova_senha" || {
    echo "❌ Não consegui atualizar o banco — o unit não foi alterado."
    return 1
  }
  # 2. O unit é a fonte da verdade para o próximo arranque (seed).
  set_unit_env ADMIN_USER "$admin_user"
  set_unit_env ADMIN_PASS "$nova_senha"
  # 3. A referência .env fica coerente (o dashboard não a lê).
  if [ -f "$APP_DIR/.env" ]; then
    if grep -q '^ADMIN_PASS=' "$APP_DIR/.env"; then
      # Senha pode ter / & \ — escapeia o valor antes de o pôr na substituição
      # (igual ao set_unit_env). Só é referência: o dashboard não lê o .env.
      local esc="${nova_senha//\\/\\\\}"
      esc="${esc//&/\\&}"
      esc="${esc//|/\\|}"
      sed -i "s|^ADMIN_PASS=.*|ADMIN_PASS=$esc|" "$APP_DIR/.env"
    fi
    if grep -q '^ADMIN_USER=' "$APP_DIR/.env"; then
      sed -i "s|^ADMIN_USER=.*|ADMIN_USER=$admin_user|" "$APP_DIR/.env"
    fi
  fi
  systemctl daemon-reload
  echo "✅ Senha atualizada (banco + unit). Sem necessidade de reiniciar o serviço."
}

# ============================================================
# token — token da página /admin/
# ============================================================
# Sem argumento, mostra o token atual (do unit). Com --token <valor>, troca:
# o unit é a fonte da verdade, e o cookie que a página grava é um HMAC do
# token — trocar o token invalida as sessões abertas.
do_token() {
  local novo=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --token)   novo="${2:-}"; shift 2 2>/dev/null || shift ;;
      --token=*) novo="${1#*=}"; shift ;;
      --*) echo "❌ Opção desconhecida: $1 (use ./setup.sh token [--token <valor>])" >&2; return 1 ;;
      *) echo "❌ Uso: ./setup.sh token [--token <valor>]" >&2; return 1 ;;
    esac
  done

  require_root
  [ -f "$UNIT_FILE" ] || { echo "❌ Não instalado: unit não encontrado ($UNIT_FILE). Rode ./setup.sh install primeiro."; return 1; }

  local atual
  atual=$(unit_env ADMIN_PAGE_TOKEN || true)

  if [ -z "$novo" ]; then
    if [ -z "$atual" ]; then
      echo "❌ Nenhum token no unit (instalação antiga?). Digite um: ./setup.sh token --token <valor>"
      return 1
    fi
    echo "🔑 Token atual da /admin/: $atual"
    local dominio
    dominio=$(current_domain 2>/dev/null || echo "<domínio>")
    echo "   https://$dominio/admin/?token=$atual"
    echo "   Para trocar: ./setup.sh token --token <valor>"
    return 0
  fi

  if ! valid_admin_token "$novo"; then
    echo "❌ Token inválido: 12+ caracteres (letras, números, . _ -)."
    return 1
  fi

  set_unit_env ADMIN_PAGE_TOKEN "$novo"
  if [ -f "$APP_DIR/.env" ] && grep -q '^ADMIN_PAGE_TOKEN=' "$APP_DIR/.env"; then
    sed -i "s|^ADMIN_PAGE_TOKEN=.*|ADMIN_PAGE_TOKEN=$novo|" "$APP_DIR/.env"
  fi
  systemctl daemon-reload
  systemctl restart "$SERVICE_NAME"

  if systemctl is-active --quiet "$SERVICE_NAME"; then
    local dominio
    dominio=$(current_domain 2>/dev/null || echo "<domínio>")
    echo "✅ Token da /admin/ atualizado."
    echo "🔑 https://$dominio/admin/?token=$novo"
  else
    echo "❌ Token gravado, mas o serviço não subiu. Verifique: journalctl -u $SERVICE_NAME -n 50"
    return 1
  fi
}

# ============================================================
# uninstall
# ============================================================
# Containers e volumes de instância que este serviço cria. O prefixo é o
# nome do container (`chrome{id}` / `gluetun{id}`, ver chrome-container.service
# e gluetun-container.service) e do volume de perfil (`cloakbrowser-profile-{id}`,
# cloakbrowser.service). As imagens ficam: são partilhadas e rebaixáveis.
uninstall_service_containers() {
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "   Docker indisponível — containers e volumes ficam (remova à mão)."
    return 0
  fi
  local containers volumes removed=0
  containers=$(docker ps -aq --filter name=^chrome --filter name=^gluetun 2>/dev/null)
  if [ -n "$containers" ]; then
    # shellcheck disable=SC2086
    docker rm -f $containers >/dev/null 2>&1 && removed=$((removed + $(printf '%s\n' "$containers" | grep -c .)))
    echo "   Containers chrome*/gluetun* removidos: $removed"
  fi
  volumes=$(docker volume ls -q 2>/dev/null | grep -E '^(cloakbrowser-profile-|cloakbrowser-bin)' || true)
  if [ -n "$volumes" ]; then
    # shellcheck disable=SC2086
    docker volume rm $volumes >/dev/null 2>&1
    echo "   Volumes de perfil removidos: $(printf '%s\n' "$volumes" | wc -l)"
  fi
  return 0
}

# Vhosts das instâncias (`chrome{id}` em sites-available/enabled). O vhost do
# painel (`dashboard`) é removido no `do_uninstall` principal. Os certificados
# das instâncias ficam — só `--purge-certs` os remove.
uninstall_instance_vhosts() {
  local n=0 f
  # Os caminhos vêm de variáveis com default (sobrescrevíveis por ambiente,
  # como NGINX_SITES_PATH/NGINX_ENABLED_PATH do nginx.service): sem isto o
  # uninstall só funcionava no layout padrão do host.
  local avail="${NGINX_SITES_PATH:-/etc/nginx/sites-available}"
  local enabled="${NGINX_ENABLED_PATH:-/etc/nginx/sites-enabled}"
  for f in "$avail"/chrome* "$enabled"/chrome*; do
    [ -e "$f" ] || continue
    rm -f "$f"
    n=$((n + 1))
  done
  if [ "$n" -gt 0 ]; then
    nginx -t >/dev/null 2>&1 && systemctl reload nginx || echo "⚠️  nginx -t falhou — verifique a configuração à mão."
    echo "   Vhosts das instâncias removidos: $n"
  fi
  return 0
}

do_uninstall() {
  local keep_data=0 purge_certs=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --keep-data)   keep_data=1; shift ;;
      --purge-certs) purge_certs=1; shift ;;
      --yes|-y)      shift ;;
      --help|-h)     usage_uninstall; return 0 ;;
      *) echo "❌ Opção desconhecida: $1" >&2; return 1 ;;
    esac
  done

  require_root

  # Apaga TUDO que o serviço criou: unit, vhosts, containers, volumes de
  # perfil, /opt e o log. Docker/Node/nginx/certbot e as contas do Let's
  # Encrypt ficam — e as imagens Docker também (rebaixáveis, sem dados).
  echo "🗑️  Desinstalando $SERVICE_NAME..."
  # Ler o domínio ANTES de remover unit/vhost — --purge-certs depende dele.
  local dominio=""
  dominio=$(current_domain 2>/dev/null || echo "")

  if [ -f "$UNIT_FILE" ]; then
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "$UNIT_FILE"
    systemctl daemon-reload
    echo "   Serviço parado e unit removido."
  else
    echo "ℹ️  Unit não encontrado — já desinstalado?"
  fi
  if [ -f "$NGINX_SITE" ]; then
    rm -f "$NGINX_SITE" "/etc/nginx/sites-enabled/dashboard"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx || echo "⚠️  nginx -t falhou — verifique a configuração à mão."
    echo "   Vhost do painel removido."
  fi
  pkill -f "$APP_DIR.*node src/server.js" 2>/dev/null || true

  uninstall_service_containers || true
  uninstall_instance_vhosts || true

  if [ -d "$APP_DIR" ]; then
    if [ "$keep_data" = "1" ] && [ -d "$APP_DIR/data" ]; then
      # Guardar o banco e os dados fora de /opt, para um reinstall não
      # herdar um banco velho sem saber.
      local destino="${UNINSTALL_BACKUP_DIR:-/root}/${SERVICE_NAME}-data-$(date +%Y%m%d-%H%M%S)"
      cp -a "$APP_DIR/data" "$destino"
      echo "   Dados guardados em $destino"
    fi
    rm -rf "$APP_DIR"
    echo "   $APP_DIR removido."
  fi
  rm -f "$LOG_FILE"

  if [ "$purge_certs" = "1" ]; then
    if [ -n "$dominio" ] && command -v certbot >/dev/null 2>&1; then
      certbot delete --cert-name "$dominio" --non-interactive 2>/dev/null || \
        echo "ℹ️  Sem certificado para $dominio (ou já removido)."
    else
      echo "ℹ️  Domínio desconhecido — certificados não removidos."
    fi
    echo "   Certificados do painel removidos (contas do Let's Encrypt mantidas)."
  fi

  echo "✅ Desinstalado. Docker, Node, nginx e certbot do host continuam instalados."
  echo "   Para voltar: ./setup.sh install"
}

usage_uninstall() {
  cat <<'USO'
Uso: ./setup.sh uninstall [--keep-data] [--purge-certs]

  --keep-data    Copia $APP_DIR/data para /root/<serviço>-data-<timestamp>
                 antes de apagar /opt/chrome-vpn-dashboard. Sem isto o
                 banco com as instâncias é apagado.
  --purge-certs  Remove o certificado do domínio do painel (certbot delete).
                 As contas do Let's Encrypt ficam intactas.

Sempre apaga: unit, vhosts (painel + instâncias chrome*), containers
chrome*/gluetun*, volumes de perfil (cloakbrowser-profile-*, cloakbrowser-bin),
/opt/chrome-vpn-dashboard e o log. As imagens Docker ficam.
USO
}

# ============================================================
# status
# ============================================================
do_status() {
  local porta dominio
  porta=$(current_port 2>/dev/null || echo "—")
  dominio=$(current_domain 2>/dev/null || echo "—")
  echo "Chrome VPN Dashboard"
  echo "  Serviço : $SERVICE_NAME"
  echo "  Porta   : $porta"
  echo "  Domínio : $dominio"
  echo "  App     : $APP_DIR $([ -d "$APP_DIR" ] && echo '(existe)' || echo '(não instalado)')"
  if [ -f "$UNIT_FILE" ]; then
    echo "  Unit    : $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo 'inativo')"
    echo "  Email   : $(unit_env CERTBOT_EMAIL 2>/dev/null || echo '—')"
    echo "  Login   : $(unit_env ADMIN_USER 2>/dev/null || echo '—') (senha oculta)"
    local tok
    tok=$(unit_env ADMIN_PAGE_TOKEN 2>/dev/null || true)
    if [ -n "$tok" ] && [ "$dominio" != "—" ]; then
      echo "  /admin/ : https://$dominio/admin/?token=$tok"
    else
      echo "  /admin/ : sem token no unit (./setup.sh token)"
    fi
  else
    echo "  Unit    : não instalado"
  fi
  if command -v nginx >/dev/null 2>&1; then
    echo "  Nginx   : $(systemctl is-active nginx 2>/dev/null || echo 'inativo')"
  fi
  # Imagens: só o nome e se estão no host. Sem Docker, diz que não sabe.
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    local img
    for img in qmcgaw/gluetun lscr.io/linuxserver/chromium:latest lscr.io/linuxserver/firefox:latest \
               lscr.io/linuxserver/brave:latest cloakhq/cloakbrowser:latest \
               chrome-vpn-dashboard-browser:latest chrome-vpn-dashboard-chromium:latest; do
      if docker image inspect "$img" >/dev/null 2>&1; then
        echo "  Imagem  : $img ✓"
      else
        echo "  Imagem  : $img — falta (./setup.sh browsers)"
      fi
    done
  fi
}

# ============================================================
# Despacho
# ============================================================
# Menu principal: `bash setup.sh` sem argumentos pergunta o número da ação.
# Com terminal, mostra o menu; sem terminal (stdin fechado), imprime a ajuda
# e sai com erro, em vez de travar esperando uma tecla.
MAIN_MENU_LABELS=(
  "Instalar / atualizar o painel"
  "Desinstalar"
  "Trocar a porta"
  "Trocar a senha"
  "Instalar navegadores"
  "Token da /admin/"
  "Status"
)
MAIN_MENU_ACTIONS=(install uninstall port password browsers token status)

main_menu() {
  echo "Chrome VPN Dashboard — o que fazer?"
  local i
  for i in "${!MAIN_MENU_LABELS[@]}"; do
    echo "  $((i + 1))) ${MAIN_MENU_LABELS[$i]}"
  done
  echo "  0) Sair"

  local escolha
  while true; do
    read -r -p "Escolha [0]: " escolha || return 1
    case "$escolha" in
      "") return 0 ;;                      # Enter = sair (o 0 é o default)
      0|q|Q|s|S|quit|exit) return 0 ;;
      1|2|3|4|5|6|7) return "$((escolha))" ;; # main_menu devolve o número
      *) echo "❌ Escolha inválida: '$escolha' (digite 0 a 7)" >&2 ;;
    esac
  done
}

usage() {
  cat <<'USO'
Uso: ./setup.sh <ação> [opções]

Ações:
  install      Instala/atualiza o painel (Node, Docker, npm, systemd,
               nginx, Let's Encrypt e swap).
               ./setup.sh install --domain exemplo.com --port 8080 --email eu@exemplo.com --yes
  uninstall    Para e remove o serviço, o vhost e /opt/chrome-vpn-dashboard.
               ./setup.sh uninstall [--keep-data] [--purge-certs]
  port         Troca a porta local do painel (unit + nginx).
               ./setup.sh port 8080
  password     Troca a senha do painel (banco + unit).
               ./setup.sh password [--admin-pass <senha>] [--admin-user <nome>]
  token        Mostra ou troca o token da página /admin/ (unit + reinício).
               ./setup.sh token [--token <valor>]
  browsers    Instala as imagens dos navegadores (gluetun + navegadores).
               ./setup.sh browsers [chromium|cloakbrowser|firefox|brave|gluetun ...]
  status       Mostra unit, porta, domínio, URL da /admin/ e estado do nginx.

Sem ação (com terminal), abre o menu numerado. Sem terminal, imprime esta ajuda.
USO
}

# Sem argumento, pergunta pelo número. Com terminal, o menu é a porta de
# entrada; sem terminal, a ajuda sai sozinha e o script não trava.
if [ -z "${1:-}" ] && [ -t 0 ]; then
  # O `||` inibe o `set -e` para a chamada do menu (main_menu devolve
  # 1-6, que senão mataria o script antes do dispatch). Devolve o número
  # pela saída de status e 0/EOF sai. O resto é interativo dentro da ação.
  numero=0
  main_menu || numero=$?
  if [ "$numero" -ge 1 ] && [ "$numero" -le 7 ]; then
    action="${MAIN_MENU_ACTIONS[$((numero - 1))]}"
    case "$action" in
      install)   do_install ;;
      uninstall) do_uninstall ;;
      port)      do_port ;;
      password)  do_password ;;
      browsers)  do_browsers ;;
      token)     do_token ;;
      status)    do_status ;;
    esac
    exit $?
  fi
  echo "👋 Até logo."
  exit 0
fi

case "${1:-}" in
  install)   shift; do_install "$@" ;;
  uninstall) shift; do_uninstall "$@" ;;
  port)      shift; do_port "$@" ;;
  password)  shift; do_password "$@" ;;
  browsers)  shift; do_browsers "$@" ;;
  token)     shift; do_token "$@" ;;
  status)    shift; do_status "$@" ;;
  --help|-h|help) usage ;;
  "")        usage; exit 1 ;;
  *)         echo "❌ Ação desconhecida: $1" >&2; usage >&2; exit 1 ;;
esac
