#!/bin/bash
OCA_APP=typebot
OCA_APP_DIR=/opt/typebot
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

echo -e ${GRN} "Installing system utils" ${DEF}
oca_apt_get update -qq
oca_apt_get -qqq -y install curl uuid-runtime net-tools bind9-host > /dev/null 2>&1

MYIP=$(oca_public_ip)

validate_domain() {
    local domain=$1
    host "$domain" 2>/dev/null | grep -q "has address"
}

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO TYPEBOT INSTALL SCRIPT                             ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo

while true; do
    echo
    printf "${YEL}Please enter Domain Name, or hit enter for insecure installation: ${DEF}"
    read DOMAIN

    if [ -z "$DOMAIN" ]; then
        echo -e "${GRN}Proceeding without TLS (HTTP only)${DEF}"
        break
    fi

    echo -e "${BLU}Checking DNS for ${DOMAIN}...${DEF}"

    if validate_domain "$DOMAIN"; then
        RESOLVED_IP=$(host "$DOMAIN" 2>/dev/null | grep "has address" | head -1 | awk '{print $NF}')
        if [ "$RESOLVED_IP" = "$MYIP" ]; then
            echo -e "${GRN}DNS verified: ${DOMAIN} -> ${MYIP} (direct)${DEF}"
        else
            echo -e "${GRN}DNS verified: ${DOMAIN} -> ${RESOLVED_IP} (CDN/proxy)${DEF}"
        fi
        break
    else
        echo -e "${RED}ERROR: Domain '${DOMAIN}' does not resolve to any IP address.${DEF}"
        echo -e "${YEL}Please ensure DNS is configured correctly, then try again.${DEF}"
        echo -e "${YEL}Or press Enter to skip TLS and use HTTP only.${DEF}"
    fi
done

echo -e ${BLU} "Installing Docker..." ${DEF}
oca_install_docker

mkdir -p /opt/typebot
cd /opt/typebot

# Typebot has two web apps: the builder and the viewer that serves published bots.
# Behind a domain the viewer needs its own hostname, otherwise bots load over plain HTTP.
VIEWER_DOMAIN=""
if [ -n "$DOMAIN" ]; then
    while true; do
        printf "${YEL}Please enter a second Domain Name for the viewer (published bots), e.g. bot.${DOMAIN}: ${DEF}"
        read VIEWER_DOMAIN
        if [ -n "$VIEWER_DOMAIN" ] && [ "$VIEWER_DOMAIN" != "$DOMAIN" ] && validate_domain "$VIEWER_DOMAIN"; then
            break
        fi
        echo -e "${RED}ERROR: '${VIEWER_DOMAIN}' must be a different name than ${DOMAIN} and resolve to this server.${DEF}"
    done

    echo -e ${BLU} "Setting up Caddy reverse proxy with TLS..." ${DEF}
    oca_caddy $DOMAIN 8080 false
    # caddy.sh writes one site; add the viewer as a second one.
    if ! grep -q "^${VIEWER_DOMAIN} {" /opt/caddy/caddyfile 2>/dev/null; then
        printf '%s {\nreverse_proxy 127.0.0.1:8081\n}\n' "$VIEWER_DOMAIN" >> /opt/caddy/caddyfile
        systemctl restart caddy.service > /dev/null 2>&1
        sleep 3
        systemctl is-active --quiet caddy.service || oca_fail "The TLS proxy (Caddy) did not start with the viewer site ${VIEWER_DOMAIN}"
    fi
fi

oca_secret_var PG_PASSWORD uuidgen
oca_secret_var ENCRYPTION_SECRET bash -c "uuidgen | tr -d '-'"

# Typebot login works only via email magic links - SMTP is required
echo
echo -e "${YEL}Typebot sends login links by email, so SMTP settings are required.${DEF}"
printf "${YEL}Admin e-mail address: ${DEF}"
read ADMIN_EMAIL
printf "${YEL}SMTP host (leave empty to configure later): ${DEF}"
read SMTP_HOST
SMTP_PORT=587
SMTP_USERNAME=""
SMTP_PASSWORD=""
if [ -n "$SMTP_HOST" ]; then
    printf "${YEL}SMTP port [587]: ${DEF}"
    read SMTP_PORT_IN
    [ -n "$SMTP_PORT_IN" ] && SMTP_PORT="$SMTP_PORT_IN"
    printf "${YEL}SMTP username: ${DEF}"
    read SMTP_USERNAME
    printf "${YEL}SMTP password: ${DEF}"
    read -s SMTP_PASSWORD
    echo
else
    echo -e "${RED}WARNING: Without SMTP nobody can log in to the builder.${DEF}"
    echo -e "${RED}Add SMTP settings to /opt/typebot/docker-compose.yml later.${DEF}"
fi
SMTP_SECURE=false
[ "$SMTP_PORT" = "465" ] && SMTP_SECURE=true

# Typebot rejects empty SMTP_*/ADMIN_EMAIL env vars - only set them when filled
ADMIN_EMAIL_LINE=""
if [ -n "$ADMIN_EMAIL" ]; then
    ADMIN_EMAIL_LINE="- ADMIN_EMAIL=${ADMIN_EMAIL}"
fi
SMTP_ENV_LINES=""
if [ -n "$SMTP_HOST" ]; then
    SMTP_ENV_LINES=$(printf '      - SMTP_HOST=%s\n      - SMTP_PORT=%s\n      - SMTP_USERNAME=%s\n      - SMTP_PASSWORD=%s\n      - SMTP_SECURE=%s\n      - NEXT_PUBLIC_SMTP_FROM=%s' "$SMTP_HOST" "$SMTP_PORT" "$SMTP_USERNAME" "$SMTP_PASSWORD" "$SMTP_SECURE" "$ADMIN_EMAIL")
fi

if [ -z "$MYIP" ]; then
    MYIP=$(oca_public_ip)
fi

if [ -n "$DOMAIN" ]; then
    BUILDER_URL="https://${DOMAIN}"
    VIEWER_URL="https://${VIEWER_DOMAIN}"
else
    BUILDER_URL="http://${MYIP}:8080"
    VIEWER_URL="http://${MYIP}:8081"
fi

cat > docker-compose.yml <<- EOF
volumes:
  db_data:
  redis_data:

services:
  typebot-db:
    image: postgres:16-alpine
    restart: always
    environment:
      - POSTGRES_DB=typebot
      - POSTGRES_PASSWORD=${PG_PASSWORD}
    volumes:
      - db_data:/var/lib/postgresql/data
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -h localhost -U postgres -d typebot']
      interval: 5s
      timeout: 5s
      retries: 10

  typebot-redis:
    image: redis:alpine
    restart: always
    volumes:
      - redis_data:/data
    healthcheck:
      test: ['CMD', 'redis-cli', 'ping']
      interval: 5s
      timeout: 5s
      retries: 10

  typebot-builder:
    image: baptistearno/typebot-builder:latest
    restart: always
    environment:
      - DATABASE_URL=postgresql://postgres:${PG_PASSWORD}@typebot-db:5432/typebot
      - ENCRYPTION_SECRET=${ENCRYPTION_SECRET}
      - NEXTAUTH_URL=${BUILDER_URL}
      - NEXT_PUBLIC_VIEWER_URL=${VIEWER_URL}
      ${ADMIN_EMAIL_LINE}
${SMTP_ENV_LINES}
      - REDIS_URL=redis://typebot-redis:6379
      - NODE_OPTIONS=--no-node-snapshot
    ports:
      - '127.0.0.1:8080:3000'
    depends_on:
      typebot-db:
        condition: service_healthy
      typebot-redis:
        condition: service_healthy

  typebot-viewer:
    image: baptistearno/typebot-viewer:latest
    restart: always
    environment:
      - DATABASE_URL=postgresql://postgres:${PG_PASSWORD}@typebot-db:5432/typebot
      - ENCRYPTION_SECRET=${ENCRYPTION_SECRET}
      - NEXTAUTH_URL=${BUILDER_URL}
      - NEXT_PUBLIC_VIEWER_URL=${VIEWER_URL}
      - REDIS_URL=redis://typebot-redis:6379
      - NODE_OPTIONS=--no-node-snapshot
    ports:
      - '127.0.0.1:8081:3000'
    depends_on:
      typebot-db:
        condition: service_healthy
      typebot-redis:
        condition: service_healthy
EOF

if [ -z "$DOMAIN" ]; then
    echo -e ${GRN} "Installing without TLS - exposing builder port 8080 and viewer port 8081 directly" ${DEF}
    sed -i -e "s/127.0.0.1:8080:3000/8080:3000/" -e "s/127.0.0.1:8081:3000/8081:3000/" /opt/typebot/docker-compose.yml
fi

docker compose up -d || oca_fail "typebot did not start (docker compose up failed)"

sleep 10

MYIP=$(oca_public_ip)

if [ -n "$DOMAIN" ]; then
    BUILDER_DISPLAY="https://${DOMAIN}"
else
    BUILDER_DISPLAY="http://${MYIP}:8080"
fi
if [ -n "$DOMAIN" ]; then
    VIEWER_DISPLAY="https://${VIEWER_DOMAIN}"
else
    VIEWER_DISPLAY="http://${MYIP}:8081"
fi

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}                 TYPEBOT INSTALLATION COMPLETE                           ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  BUILDER URL:  ${GRN}${BUILDER_DISPLAY}${DEF}"
echo -e "${YEL}  VIEWER URL:   ${GRN}${VIEWER_DISPLAY}${DEF}"
echo
echo -e "${BLU}  Builder: Create and manage your chatbots.${DEF}"
echo -e "${BLU}  Viewer:  Where published chatbots are served.${DEF}"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
Typebot - Chatbot Builder
=========================

Builder: ${BUILDER_DISPLAY}
Viewer:  ${VIEWER_DISPLAY}

Builder vs Viewer:
  - Builder is the admin interface where you create and edit chatbots.
  - Viewer is the public-facing service that serves published chatbots.

First-time setup:
  1. Open the Builder URL above
  2. Sign in with your admin e-mail (a login link is sent via SMTP)
  3. Build your first chatbot
  4. Publish it - the bot will be accessible via the Viewer URL

SMTP:
  Login links are sent by e-mail. If SMTP was not configured during
  install, edit the SMTP_* values in /opt/typebot/docker-compose.yml
  and run: cd /opt/typebot && docker compose up -d

Manage Typebot:
  cd /opt/typebot
  docker compose ps              # Check status
  docker compose logs -f         # View logs
  docker compose restart         # Restart
  docker compose pull && docker compose up -d  # Update

Documentation: https://docs.typebot.io

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo

oca_done
