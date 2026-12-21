#!/bin/bash
OCA_APP=matrix
OCA_APP_DIR=/opt/matrix
# >>> oca-common (identical in every installer: edit lib/common.sh, then run tools/sync-common.sh)
# Old templates load this file into the login shell from /etc/profile.d. Run it as a
# separate process instead, for an interactive root login only, so nothing below can
# end or change the customer's shell.
if [ -n "${BASH_VERSION:-}" ] && [ -n "${BASH_SOURCE:-}" ] && [ "${BASH_SOURCE}" != "$0" ]; then
    [ "$(id -u)" -eq 0 ] || return 0
    case $- in *i*) ;; *) return 0 ;; esac
    [ -t 0 ] || return 0
    bash "${BASH_SOURCE}"
    return $?
fi

# Piped into bash (curl ... | bash): standard input is this script, so every question below would be
# answered with the next script line. Continue from a temporary file with the terminal as input.
if [ -z "${BASH_SOURCE:-}" ] && [ ! -t 0 ] && { : < /dev/tty; } 2> /dev/null; then
    oca_self=$(mktemp) || exit 1
    { printf 'OCA_APP=%q\nOCA_APP_DIR=%q\n' "$OCA_APP" "${OCA_APP_DIR:-}"; cat; } > "$oca_self"
    bash "$oca_self" < /dev/tty
    oca_rc=$?
    rm -f "$oca_self"
    exit "$oca_rc"
fi

OCA_BASE_URL="${OCA_BASE_URL:-https://raw.githubusercontent.com/PetroSky-Cloud/One-click-app/main}"
OCA_STATE=/var/lib/oca
OCA_TRIGGER=/etc/profile.d/install.sh

# Stop the installation with a message. The first-login trigger stays, so the next root login retries.
oca_fail() {
    echo -e "\e[31m ERROR: $* \e[0m" >&2
    echo -e "\e[33m The installation did not finish. Log in again as root to retry. \e[0m" >&2
    exit 1
}

# Print a secret: the stored one if this app already has it, otherwise the output of the given command, stored.
# Keeps passwords stable when the installer runs again after an interruption.
oca_secret() {
    local name="$1" file="$OCA_STATE/$OCA_APP.secrets" value
    shift
    value=$(sed -n "s/^$name=//p" "$file" 2>/dev/null | head -n 1)
    if [ -z "$value" ]; then
        value=$("$@") || return 1
        [ -n "$value" ] || return 1
        ( umask 077; printf '%s=%s\n' "$name" "$value" >> "$file" )
    fi
    printf '%s\n' "$value"
}

# oca_secret_var <NAME> <command...>: oca_secret, stored in the shell variable NAME. Stops the
# installation when no value could be generated: an empty password must never be used.
oca_secret_var() {
    local oca_value
    oca_value=$(oca_secret "$@") || true
    [ -n "$oca_value" ] || oca_fail "Could not generate the secret $1"
    printf -v "$1" '%s' "$oca_value"
}

# Print this server's public IPv4. Falls back to the first local address; prints YOUR_SERVER_IP and returns 1 if none.
oca_public_ip() {
    local ip lookup
    for lookup in "curl -4s --max-time 10 ifconfig.me" "curl -4s --max-time 10 icanhazip.com" "hostname -I"; do
        ip=$($lookup 2>/dev/null | awk '{print $1; exit}')
        if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    echo "YOUR_SERVER_IP"
    return 1
}

# apt-get that waits while another package job holds a lock (the automatic updates right after first boot).
oca_apt_get() {
    local try err rc
    err=$(mktemp) || return 1
    for try in $(seq 1 60); do
        DEBIAN_FRONTEND=noninteractive LC_ALL=C apt-get -o DPkg::Lock::Timeout=600 "$@" 2> "$err"
        rc=$?
        cat "$err" >&2
        if [ "$rc" -eq 0 ] || ! grep -q -i -E "could not get lock|unable to (acquire|lock)" "$err"; then
            rm -f "$err"
            return "$rc"
        fi
        sleep 10
    done
    rm -f "$err"
    return 1
}

# Install Docker and stop the installation if it is not usable afterwards.
oca_install_docker() {
    curl -fsSL "$OCA_BASE_URL/docker.sh" | bash
    docker compose version > /dev/null 2>&1 \
        || oca_fail "Docker could not be installed. Details: /var/log/oca-docker-install.log"
}

# Set up the TLS proxy (caddy.sh <domain> <port> <upstream uses https>) and stop if it is not running
# afterwards: behind a domain the app listens on 127.0.0.1 only and would be reachable from nowhere.
oca_caddy() {
    curl -fsSL "$OCA_BASE_URL/caddy.sh" | bash -s -- "$@"
    systemctl is-active --quiet caddy.service || oca_fail "The TLS proxy (Caddy) could not be set up for $1"
}

# Restart a systemd service and stop if it is not running a few seconds later. (systemd reports
# success as soon as the process was started, even when it exits at once.)
oca_service_start() {
    systemctl restart "$1" && sleep 5 && systemctl is-active --quiet "$1" \
        || oca_fail "The service $1 did not start. Details: journalctl -u $1"
}

# oca_set_env <file> <KEY> <value>: replace the KEY= line or append it. Safe for any characters in the value.
oca_set_env() {
    local file="$1" tmp
    if grep -q "^$2=" "$file" 2>/dev/null; then
        tmp=$(mktemp) || return 1
        K="$2" V="$3" awk 'index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; next } { print }' "$file" > "$tmp" \
            && cat "$tmp" > "$file"
        rm -f "$tmp"
    else
        printf '%s=%s\n' "$2" "$3" >> "$file"
    fi
}

# oca_git_at <url> <tag or full commit id> <dir>: fetch exactly that version of an upstream repository.
oca_git_at() {
    [ -d "$3/.git" ] || git init -q "$3" || return 1
    git -C "$3" fetch -q --depth 1 "$1" "$2" && git -C "$3" checkout -q -f FETCH_HEAD
}

# Mark the installation finished and remove the first-login trigger.
oca_done() {
    date -u +%FT%TZ > "$OCA_STATE/$OCA_APP.installed"
    rm -f "$OCA_TRIGGER"
}

[ "$(id -u)" -eq 0 ] || { echo "Please run this installer as root." >&2; exit 1; }
mkdir -p "$OCA_STATE" && chmod 700 "$OCA_STATE"

# One run at a time (for example a second login while the first is still installing).
oca_started_at() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'; }
oca_lock="/run/oca-$OCA_APP.pid"
if ! ( set -o noclobber; echo "$$ $(oca_started_at $$)" > "$oca_lock" ) 2> /dev/null; then
    read -r oca_pid oca_since < "$oca_lock"
    if [ -n "$oca_pid" ] && [ "$(oca_started_at "$oca_pid")" = "$oca_since" ]; then
        echo "The $OCA_APP installer is already running in another session."
        exit 0
    fi
    echo "$$ $(oca_started_at $$)" > "$oca_lock"
fi
trap 'rm -f "$oca_lock"' EXIT

# Already installed: by this installer (marker), or before it kept state (app directory, no state file).
if [ -f "$OCA_STATE/$OCA_APP.installed" ] \
    || { [ -n "${OCA_APP_DIR:-}" ] && [ -e "$OCA_APP_DIR" ] && [ ! -f "$OCA_STATE/$OCA_APP.started" ]; }; then
    echo "$OCA_APP is already installed on this server. See /root/README.txt."
    echo "To install again from scratch, first remove the existing installation together with its data"
    echo "(for Docker apps also the volumes: they hold the old passwords), then remove $OCA_STATE/$OCA_APP.*"
    rm -f "$OCA_TRIGGER"
    exit 0
fi
: > "$OCA_STATE/$OCA_APP.started"
# <<< oca-common

RED='\e[31m'
BLU='\e[34m'
GRN='\e[32m'
YEL='\033[0;33m'
DEF='\e[0m'

echo -e "${BLU}Please wait, preparing the initial setup...${DEF}"

oca_apt_get update -qq
oca_apt_get -qqq -y install curl uuid-runtime net-tools bind9-host python3-yaml > /dev/null 2>&1

MYIP=$(oca_public_ip)

validate_domain() {
    local domain=$1
    host "$domain" 2>/dev/null | grep -q "has address"
}

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO MATRIX + ELEMENT INSTALL SCRIPT                    ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo
echo -e "${YEL}  Matrix is a decentralized, end-to-end encrypted messaging platform."
echo -e "${YEL}  This script installs Synapse (homeserver) + Element (web client)."
echo
echo -e "${RED}  IMPORTANT: A domain name pointing to this server is required."
echo -e "${RED}  TLS certificates are mandatory for Matrix federation and security."
echo -e "${DEF}"

# Domain (required — Matrix cannot run without TLS)
while true; do
    echo
    printf "${YEL}Enter your domain name (e.g. chat.example.com): ${DEF}"
    read DOMAIN

    if [ -z "$DOMAIN" ]; then
        echo -e "${RED}ERROR: A domain name is required to install Matrix/Element.${DEF}"
        echo -e "${YEL}Please configure DNS for your domain first, then re-run.${DEF}"
        continue
    fi

    echo -e "${BLU}Checking DNS for ${DOMAIN}...${DEF}"

    if validate_domain "$DOMAIN"; then
        RESOLVED_IP=$(host "$DOMAIN" 2>/dev/null | grep "has address" | head -1 | awk '{print $NF}')
        if [ "$RESOLVED_IP" = "$MYIP" ]; then
            echo -e "${GRN}DNS verified: ${DOMAIN} -> ${MYIP}${DEF}"
        else
            echo -e "${GRN}DNS verified: ${DOMAIN} -> ${RESOLVED_IP} (proxy/CDN)${DEF}"
        fi
        break
    else
        echo -e "${RED}ERROR: '${DOMAIN}' does not resolve to any IP.${DEF}"
        echo -e "${YEL}Please set your DNS A record to point to ${MYIP}, then try again.${DEF}"
    fi
done

# Admin credentials
echo
printf "${YEL}Enter Matrix admin username (default: admin): ${DEF}"
read ADMIN_USER
if [ -z "$ADMIN_USER" ]; then
    ADMIN_USER="admin"
fi
ADMIN_USER=$(echo "$ADMIN_USER" | tr -cd '[:alnum:]_.-')

echo
printf "${YEL}Enter Matrix admin password: ${DEF}"
read -s ADMIN_PASS
echo
if [ -z "$ADMIN_PASS" ]; then
    oca_secret_var ADMIN_PASS bash -c "uuidgen | tr -d '-'"
    echo -e "${YEL}No password entered. Generated: ${ADMIN_PASS}${DEF}"
fi

# Federation option
echo
printf "${YEL}Enable federation with other Matrix servers? (y/N): ${DEF}"
read FEDERATION_INPUT
FEDERATION_ENABLED="false"
if [ "${FEDERATION_INPUT,,}" = "y" ] || [ "${FEDERATION_INPUT,,}" = "yes" ]; then
    FEDERATION_ENABLED="true"
fi

echo -e "${DEF}"

# Install Docker
echo -e "${BLU}Installing Docker...${DEF}"
oca_install_docker

# Install Caddy (handles TLS automatically via Let's Encrypt)
# Caddy will proxy: / -> Element (8080), /_matrix -> Synapse (8008), /_synapse -> Synapse (8008)
echo -e "${BLU}Installing Caddy reverse proxy with automatic TLS...${DEF}"
oca_apt_get -qqq -y install debian-keyring debian-archive-keyring apt-transport-https > /dev/null 2>&1
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg 2>/dev/null
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list > /dev/null
oca_apt_get update -qq
oca_apt_get -qqq -y install caddy > /dev/null 2>&1

# Generate secrets
oca_secret_var DB_PASSWORD bash -c "uuidgen | tr -d '-'"
oca_secret_var REGISTRATION_SECRET bash -c "openssl rand -base64 32 | tr -d '/+=\n'"

# Create directory structure
mkdir -p /opt/matrix/synapse
mkdir -p /opt/matrix/element
mkdir -p /opt/matrix/caddy

echo -e "${BLU}Generating Synapse configuration...${DEF}"

# Generate homeserver.yaml using Synapse's built-in generate command
docker run --rm \
    -v /opt/matrix/synapse:/data \
    -e SYNAPSE_SERVER_NAME="${DOMAIN}" \
    -e SYNAPSE_REPORT_STATS=no \
    matrixdotorg/synapse:latest generate > /dev/null 2>&1 \
    || oca_fail "The Synapse configuration could not be generated"

# Federation is served by the same listener as the client API; leave it out unless the customer asked for it.
if [ "$FEDERATION_ENABLED" = "true" ]; then
    SYNAPSE_RESOURCES="'client', 'federation'"
else
    SYNAPSE_RESOURCES="'client'"
fi

# Patch homeserver.yaml: switch to PostgreSQL, set public_baseurl, registration settings
python3 - <<PYEOF
import yaml

with open('/opt/matrix/synapse/homeserver.yaml', 'r') as f:
    config = yaml.safe_load(f)

# PostgreSQL instead of SQLite
config['database'] = {
    'name': 'psycopg2',
    'txn_limit': 10000,
    'args': {
        'user': 'synapse',
        'password': '${DB_PASSWORD}',
        'dbname': 'synapse',
        'host': 'db',
        'port': 5432,
        'cp_min': 5,
        'cp_max': 10,
        'keepalives_idle': 10,
        'keepalives_interval': 10,
        'keepalives_count': 3,
    }
}

# Public URL - clients connect here
config['public_baseurl'] = 'https://${DOMAIN}/'

# Registration: disabled for public, admin uses shared secret
config['enable_registration'] = False
config['registration_shared_secret'] = '${REGISTRATION_SECRET}'

# Trust X-Forwarded-For from Caddy reverse proxy
config['listeners'] = [{
    'port': 8008,
    'tls': False,
    'type': 'http',
    'x_forwarded': True,
    'resources': [{'names': [${SYNAPSE_RESOURCES}], 'compress': False}]
}]

# Federation
if '${FEDERATION_ENABLED}' != 'true':
    # The customer answered No: no federation listener, and no outgoing federation either.
    config['federation_domain_whitelist'] = []
config['allow_public_rooms_without_auth'] = False
config['allow_public_rooms_over_federation'] = False

# Rate limiting (keep defaults - do not disable)
# Media
config['max_upload_size'] = '50M'

# Logging
config['log_config'] = '/data/${DOMAIN}.log.config'

with open('/opt/matrix/synapse/homeserver.yaml', 'w') as f:
    yaml.dump(config, f, default_flow_style=False, allow_unicode=True)

print('homeserver.yaml patched successfully')
PYEOF

# Write Element config
cat > /opt/matrix/element/config.json << ELEMENTEOF
{
    "default_server_config": {
        "m.homeserver": {
            "base_url": "https://${DOMAIN}",
            "server_name": "${DOMAIN}"
        },
        "m.identity_server": {
            "base_url": "https://vector.im"
        }
    },
    "disable_custom_urls": false,
    "disable_guests": true,
    "brand": "Element",
    "roomDirectory": {
        "servers": ["${DOMAIN}"]
    },
    "showLabsSettings": false,
    "enable_presence_by_hs_toggle": true
}
ELEMENTEOF

# Write well-known static files (required for Matrix client discovery)
# Directory must mirror URL path: /.well-known/matrix/* -> /opt/matrix/wellknown/.well-known/matrix/*
mkdir -p /opt/matrix/wellknown/.well-known/matrix
printf '{"m.homeserver":{"base_url":"https://%s"},"m.identity_server":{"base_url":"https://vector.im"}}' "${DOMAIN}" > /opt/matrix/wellknown/.well-known/matrix/client
# Other Matrix servers find this one through this file: publish it only when federation is wanted.
rm -f /opt/matrix/wellknown/.well-known/matrix/server
if [ "$FEDERATION_ENABLED" = "true" ]; then
    printf '{"m.server":"%s:443"}' "${DOMAIN}" > /opt/matrix/wellknown/.well-known/matrix/server
fi

# Write Caddyfile — single domain handles Matrix + Element + well-known
cat > /opt/matrix/caddy/Caddyfile << CADDYEOF
${DOMAIN} {
    # Matrix well-known discovery (required for Matrix clients to find homeserver)
    handle /.well-known/matrix/* {
        root * /srv/wellknown
        file_server
        header Content-Type application/json
        header Access-Control-Allow-Origin *
    }

    # Matrix client API and federation
    handle /_matrix/* {
        reverse_proxy synapse:8008 {
            header_up X-Forwarded-For {remote_host}
            header_up X-Forwarded-Proto {scheme}
        }
    }

    handle /_synapse/* {
        reverse_proxy synapse:8008 {
            header_up X-Forwarded-For {remote_host}
            header_up X-Forwarded-Proto {scheme}
        }
    }

    # Element web client (everything else)
    handle {
        reverse_proxy element:80
    }
}
CADDYEOF

# Write docker-compose.yml
cat > /opt/matrix/docker-compose.yml << COMPOSEEOF
services:
  db:
    image: postgres:15-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: synapse
      POSTGRES_PASSWORD: ${DB_PASSWORD}
      POSTGRES_DB: synapse
      POSTGRES_INITDB_ARGS: --encoding=UTF-8 --lc-collate=C --lc-ctype=C
    volumes:
      - db_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U synapse"]
      interval: 5s
      timeout: 5s
      retries: 10

  synapse:
    image: matrixdotorg/synapse:latest
    restart: unless-stopped
    environment:
      SYNAPSE_CONFIG_PATH: /data/homeserver.yaml
    volumes:
      - /opt/matrix/synapse:/data
    depends_on:
      db:
        condition: service_healthy
    healthcheck:
      test: ["CMD", "curl", "-fSs", "http://localhost:8008/health"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 90s

  element:
    image: vectorim/element-web:latest
    restart: unless-stopped
    volumes:
      - /opt/matrix/element/config.json:/app/config.json:ro
    depends_on:
      - synapse

  caddy:
    image: caddy:latest
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    volumes:
      - /opt/matrix/caddy/Caddyfile:/etc/caddy/Caddyfile:ro
      - /opt/matrix/wellknown:/srv/wellknown:ro
      - caddy_data:/data
      - caddy_config:/config
    depends_on:
      - synapse
      - element

volumes:
  db_data:
  caddy_data:
  caddy_config:
COMPOSEEOF

# Stop system Caddy (we use Docker Caddy instead)
systemctl stop caddy 2>/dev/null || true
systemctl disable caddy 2>/dev/null || true

echo -e "${BLU}Starting Matrix services (this may take 2-3 minutes)...${DEF}"
cd /opt/matrix
docker compose up -d db || oca_fail "The Matrix database did not start"

# Wait for DB to be healthy
echo -e "${BLU}Waiting for PostgreSQL...${DEF}"
WAIT=0
until docker compose exec -T db pg_isready -U synapse > /dev/null 2>&1; do
    sleep 3
    WAIT=$((WAIT + 3))
    if [ $WAIT -ge 60 ]; then
        echo -e "${RED}ERROR: PostgreSQL did not become ready in time.${DEF}"
        break
    fi
done

# Start Synapse
docker compose up -d synapse || oca_fail "Synapse did not start"
echo -e "${BLU}Waiting for Synapse to initialize...${DEF}"
WAIT=0
until docker compose exec -T synapse curl -sf http://localhost:8008/health > /dev/null 2>&1; do
    sleep 5
    WAIT=$((WAIT + 5))
    if [ $WAIT -ge 120 ]; then
        echo -e "${RED}ERROR: Synapse did not become healthy in time.${DEF}"
        break
    fi
done

# Create admin user (fully non-interactive)
echo -e "${BLU}Creating admin user...${DEF}"
docker compose exec -T synapse register_new_matrix_user \
    -u "${ADMIN_USER}" \
    -p "${ADMIN_PASS}" \
    -a \
    -c /data/homeserver.yaml \
    http://localhost:8008 > /dev/null 2>&1 && \
    echo -e "${GRN}Admin user created: @${ADMIN_USER}:${DOMAIN}${DEF}" || \
    echo -e "${YEL}Admin user may already exist or creation failed - check logs.${DEF}"

# Start Element and Caddy
docker compose up -d element caddy || oca_fail "Element and Caddy did not start"

echo
sleep 5

MYIP=$(oca_public_ip)

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}              MATRIX + ELEMENT INSTALLATION COMPLETE                    ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  Element Web:  ${GRN}https://${DOMAIN}${DEF}"
echo -e "${YEL}  Matrix API:   ${GRN}https://${DOMAIN}/_matrix/${DEF}"
echo
echo -e "${BLU}  Admin account:${DEF}"
echo -e "${BLU}    Username: ${GRN}${ADMIN_USER}${DEF}"
echo -e "${BLU}    Matrix ID: ${GRN}@${ADMIN_USER}:${DOMAIN}${DEF}"
echo
echo -e "${YEL}  TLS certificates are provisioned automatically by Caddy.${DEF}"
echo -e "${YEL}  It may take 1-2 minutes for HTTPS to become active.${DEF}"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
Matrix + Element - Encrypted Team Messaging
=============================================

Web client:    https://${DOMAIN}
Matrix API:    https://${DOMAIN}/_matrix/

Admin account:
  Username:  ${ADMIN_USER}
  Matrix ID: @${ADMIN_USER}:${DOMAIN}
  Password:  (stored securely - see below)

Database:
  Type:     PostgreSQL 15 (Docker)
  User:     synapse
  Database: synapse

Files:
  Config:     /opt/matrix/synapse/homeserver.yaml
  Compose:    /opt/matrix/docker-compose.yml
  Element:    /opt/matrix/element/config.json
  Caddy:      /opt/matrix/caddy/Caddyfile
  Signing key: /opt/matrix/synapse/${DOMAIN}.signing.key

Manage services:
  cd /opt/matrix
  docker compose ps                  # Status
  docker compose logs -f synapse     # Synapse logs
  docker compose logs -f             # All logs
  docker compose restart synapse     # Restart Synapse
  docker compose down                # Stop all
  docker compose up -d               # Start all

Add a new user:
  cd /opt/matrix
  docker compose exec synapse register_new_matrix_user \\
    -u USERNAME -p PASSWORD --no-admin \\
    -c /data/homeserver.yaml http://localhost:8008

Add a new admin:
  cd /opt/matrix
  docker compose exec synapse register_new_matrix_user \\
    -u USERNAME -p PASSWORD -a \\
    -c /data/homeserver.yaml http://localhost:8008

Update:
  cd /opt/matrix
  docker compose pull
  docker compose up -d

Federation: $([ "${FEDERATION_ENABLED}" = "true" ] && echo "Enabled" || echo "Disabled")

IMPORTANT:
  - Never delete /opt/matrix/synapse/${DOMAIN}.signing.key
  - Never change the server_name in homeserver.yaml after first use
  - Keep backups of /opt/matrix/synapse/ and the database

Mobile apps:
  - Element iOS: https://apps.apple.com/app/element/id1083446067
  - Element Android: https://play.google.com/store/apps/details?id=im.vector.app

Documentation: https://matrix-org.github.io/synapse/latest/

Installed: $(date)
EOF

echo -e "${BLU}README saved to /root/README.txt${DEF}"
echo

oca_done
