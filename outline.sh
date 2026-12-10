#!/bin/bash
OCA_APP=outline
OCA_APP_DIR=/opt/outline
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
oca_apt_get -qqq -y install curl net-tools bind9-host > /dev/null 2>&1

MYIP=$(oca_public_ip)

validate_domain() {
    local domain=$1
    host "$domain" 2>/dev/null | grep -q "has address"
}

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO OUTLINE INSTALL SCRIPT                             ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo
echo -e ${YEL}

while true; do
    echo
    printf "${YEL}Please enter Domain Name (REQUIRED for Outline): ${DEF}"
    read DOMAIN

    if [ -z "$DOMAIN" ]; then
        echo -e "${RED}Outline requires a domain for proper operation.${DEF}"
        echo -e "${YEL}Please enter a domain or press Ctrl+C to cancel.${DEF}"
        continue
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
    fi
done

echo -e ${BLU} "Installing Docker..." ${DEF}
oca_install_docker

echo
echo -e "${YEL}Outline requires email for authentication (magic link login).${DEF}"
echo -e "${YEL}You need SMTP credentials to send login emails.${DEF}"
echo
printf "${YEL}SMTP Host (e.g., smtp.gmail.com): ${DEF}"
read SMTP_HOST

printf "${YEL}SMTP Port (e.g., 587): ${DEF}"
read SMTP_PORT

printf "${YEL}SMTP Username (your email): ${DEF}"
read SMTP_USERNAME

printf "${YEL}SMTP Password (app password): ${DEF}"
read SMTP_PASSWORD

printf "${YEL}From Email (e.g., noreply@yourdomain.com): ${DEF}"
read SMTP_FROM_EMAIL

printf "${YEL}Admin Email (for first login): ${DEF}"
read ADMIN_EMAIL

echo -e ${BLU} "Creating Outline directories..." ${DEF}
mkdir -p /opt/outline/data
# The Outline container runs as user nodejs (uid 1001) and stores uploads here.
chown 1001:1001 /opt/outline/data
cd /opt/outline

echo -e ${BLU} "Generating secrets..." ${DEF}
oca_secret_var SECRET_KEY openssl rand -hex 32
oca_secret_var UTILS_SECRET openssl rand -hex 32
oca_secret_var POSTGRES_PASSWORD openssl rand -hex 16
oca_secret_var MINIO_ROOT_PASSWORD openssl rand -hex 16

echo -e ${BLU} "Creating docker-compose.yml..." ${DEF}
cat > /opt/outline/docker-compose.yml << EOFCOMPOSE
services:
  outline:
    image: outlinewiki/outline:latest
    container_name: outline
    restart: unless-stopped
    ports:
      - "127.0.0.1:3000:3000"
    environment:
      SECRET_KEY: ${SECRET_KEY}
      UTILS_SECRET: ${UTILS_SECRET}
      DATABASE_URL: postgres://outline:${POSTGRES_PASSWORD}@postgres:5432/outline?sslmode=disable
      REDIS_URL: redis://redis:6379
      URL: https://${DOMAIN}
      PORT: 3000
      FILE_STORAGE: local
      FILE_STORAGE_LOCAL_ROOT_DIR: /var/lib/outline/data
      FILE_STORAGE_UPLOAD_MAX_SIZE: 26214400
      FORCE_HTTPS: "false"
      ENABLE_UPDATES: "true"
      WEB_CONCURRENCY: 1
      LOG_LEVEL: info
      DEFAULT_LANGUAGE: en_US
      RATE_LIMITER_ENABLED: "true"
      RATE_LIMITER_REQUESTS: 1000
      RATE_LIMITER_DURATION_WINDOW: 60
      SMTP_HOST: ${SMTP_HOST}
      SMTP_PORT: ${SMTP_PORT}
      SMTP_USERNAME: ${SMTP_USERNAME}
      SMTP_PASSWORD: ${SMTP_PASSWORD}
      SMTP_FROM_EMAIL: ${SMTP_FROM_EMAIL}
      SMTP_REPLY_EMAIL: ${SMTP_FROM_EMAIL}
      SMTP_SECURE: "false"
    volumes:
      - ./data:/var/lib/outline/data
    depends_on:
      - postgres
      - redis

  postgres:
    image: postgres:15
    container_name: outline_db
    restart: unless-stopped
    environment:
      POSTGRES_USER: outline
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: outline
    volumes:
      - outline_db:/var/lib/postgresql/data

  redis:
    image: redis:7
    container_name: outline_redis
    restart: unless-stopped
    volumes:
      - outline_redis:/data

volumes:
  outline_db:
  outline_redis:
EOFCOMPOSE

echo -e ${BLU} "Creating environment file..." ${DEF}
cat > /opt/outline/.env << EOFENV
SECRET_KEY=${SECRET_KEY}
UTILS_SECRET=${UTILS_SECRET}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
DOMAIN=${DOMAIN}
ADMIN_EMAIL=${ADMIN_EMAIL}
SMTP_HOST=${SMTP_HOST}
SMTP_PORT=${SMTP_PORT}
SMTP_USERNAME=${SMTP_USERNAME}
SMTP_PASSWORD=${SMTP_PASSWORD}
SMTP_FROM_EMAIL=${SMTP_FROM_EMAIL}
EOFENV

echo -e ${BLU} "Starting Outline..." ${DEF}
docker compose pull
docker compose up -d || oca_fail "outline did not start (docker compose up failed)"

echo -e ${BLU} "Waiting for Outline to initialize..." ${DEF}
for i in $(seq 1 60); do
    curl -fs -m 5 -o /dev/null http://127.0.0.1:3000/_health && break
    sleep 5
done
curl -fs -m 5 -o /dev/null http://127.0.0.1:3000/_health \
    || oca_fail "Outline did not start. Details: cd /opt/outline && docker compose logs outline"

echo -e ${BLU} "Creating admin user (${ADMIN_EMAIL})..." ${DEF}
outline_sql() { docker compose exec -T postgres psql -U outline -d outline -tA -v email="$ADMIN_EMAIL"; }
# Outline has no seed script any more. The first workspace and its admin come from installation.create,
# which works only while no workspace exists: until then anyone who opens the site can create one.
if [ "$(echo 'select count(*) from teams;' | outline_sql)" = "0" ]; then
    printf '{"teamName":"%s","userName":"%s","userEmail":"%s"}' "$DOMAIN" "${ADMIN_EMAIL%%@*}" "$ADMIN_EMAIL" \
        | curl -fsS -m 30 -o /dev/null -H 'Content-Type: application/json' --data-binary @- \
            http://127.0.0.1:3000/api/installation.create \
        || oca_fail "The Outline workspace could not be created. Details: cd /opt/outline && docker compose logs outline"
fi
[ "$(echo "select count(*) from users where email = :'email' and role = 'admin';" | outline_sql)" = "1" ] \
    || oca_fail "Outline has no admin account ${ADMIN_EMAIL} (was the workspace created by someone else?). Details: cd /opt/outline && docker compose logs outline"

# Published only now, so nobody can reach the "Create workspace" page before the admin exists.
echo -e ${BLU} "Setting up Caddy reverse proxy with TLS..." ${DEF}
oca_caddy $DOMAIN 3000 false

ACCESS_URL="https://${DOMAIN}"

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}                   OUTLINE INSTALLATION COMPLETE                        ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  ACCESS URL:  ${GRN}${ACCESS_URL}${DEF}"
echo
echo -e "${BLU}  Admin Email: ${GRN}${ADMIN_EMAIL}${DEF}"
echo -e "${BLU}  Login via email magic link (check your inbox).${DEF}"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
Outline - Team Knowledge Base
=============================

Access: ${ACCESS_URL}

Login:
  Admin Email: ${ADMIN_EMAIL}
  Method: Email Magic Link (check your inbox)

How to Login:
  1. Open ${ACCESS_URL}
  2. Enter your email address
  3. Check your inbox for the magic link
  4. Click the link to sign in

Adding More Users:
  After logging in as admin, go to Settings > Members
  to invite new users via email.

SMTP Configuration:
  Host: ${SMTP_HOST}
  Port: ${SMTP_PORT}
  Username: ${SMTP_USERNAME}
  From: ${SMTP_FROM_EMAIL}

Features:
  - Beautiful document editor (Notion-like)
  - Real-time collaboration
  - Full-text search
  - Nested documents and collections
  - Markdown support
  - Integrations (Slack, GitHub, etc.)
  - API for automation

Database Credentials (stored in /opt/outline/.env):
  Host: postgres
  Database: outline
  User: outline
  Password: ${POSTGRES_PASSWORD}

Manage Outline:
  cd /opt/outline
  docker compose ps              # Check status
  docker compose logs -f         # View logs
  docker compose restart         # Restart
  docker compose pull && docker compose up -d  # Update

Backup:
  docker exec outline_db pg_dump -U outline outline > backup.sql
  tar -czf outline-data-backup.tar.gz /opt/outline/data

Documentation: https://docs.getoutline.com/

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo

oca_done
