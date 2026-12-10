#!/bin/bash
OCA_APP=rocketchat
OCA_APP_DIR=/opt/rocketchat-compose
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

echo -e "${BLU}Please wait preparing the initial setup${DEF}"

oca_apt_get update > /dev/null 2>&1
oca_apt_get -qqq -y install curl uuid-runtime net-tools unzip bind9-host git > /dev/null 2>&1

MYIP=$(oca_public_ip)

validate_domain() {
    local domain=$1
    host "$domain" 2>/dev/null | grep -q "has address"
}

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO ROCKET.CHAT INSTALL SCRIPT                          ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo
echo -e ${YEL}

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

echo
printf "${YEL}Please enter your e-mail address: ${DEF}"
read EMAIL
printf "${YEL}Please enter a password for Grafana (leave empty to generate one): ${DEF}"
read -s GRAFANA_PASS
echo

echo -e ${DEF}

if [ -n "$DOMAIN" ]; then
    echo -e ${BLU} "Setting up Caddy reverse proxy with TLS..." ${DEF}
    oca_caddy $DOMAIN 8000 false
fi

echo -e ${BLU} "Installing Docker..." ${DEF}
oca_install_docker

# Fixed upstream version: the compose files and their required services change between versions.
# To move to a newer version: change the commit, run the smoke test (tests/smoke), then commit.
ROCKETCHAT_COMPOSE_COMMIT=967a4d3a8a7dd8be1836067f447a60cb10f86b00
oca_git_at https://github.com/RocketChat/rocketchat-compose.git "$ROCKETCHAT_COMPOSE_COMMIT" /opt/rocketchat-compose \
    || oca_fail "The Rocket.Chat compose files could not be downloaded from GitHub"
cd /opt/rocketchat-compose

# An empty answer gets a generated password.
if [ -z "$GRAFANA_PASS" ]; then
    oca_secret_var GRAFANA_PASS openssl rand -hex 12
fi
# Behind a domain everything else is served through TLS, so Grafana's plain HTTP port stays local.
if [ -n "$DOMAIN" ]; then
    GRAFANA_BIND=127.0.0.1
else
    GRAFANA_BIND=0.0.0.0
fi

if [ -z "$MYIP" ]; then
    MYIP=$(oca_public_ip)
fi

# Traefik routes by Host header - with no domain, route by the server IP
if [ -n "$DOMAIN" ]; then
    TRAEFIK_DOMAIN="${DOMAIN}"
    ROOT_URL="https://${DOMAIN}"
else
    TRAEFIK_DOMAIN="${MYIP}"
    ROOT_URL="http://${MYIP}:8000"
fi

# Upstream's documented set of compose files (see its README). It is stored in .env, so every
# plain "docker compose ..." command run in /opt/rocketchat-compose uses the same set.
RC_COMPOSE_FILES="compose.database.yml:compose.monitoring.yml:compose.traefik.yml:compose.yml:compose.nats.yml:docker.yml"
if [ -n "$DOMAIN" ]; then
    # Caddy serves Rocket.Chat through TLS: Traefik's plain HTTP port stays local, its other ports are not published.
    cat > oca.override.yml << 'EOFOVERRIDE'
services:
  traefik:
    ports: !override
      - "127.0.0.1:8000:8000"
EOFOVERRIDE
    RC_COMPOSE_FILES="${RC_COMPOSE_FILES}:oca.override.yml"
fi

cat > .env <<- EOF
COMPOSE_FILE=${RC_COMPOSE_FILES}
# Change these
REG_TOKEN=
DOMAIN=${TRAEFIK_DOMAIN}
ROOT_URL=${ROOT_URL}
RELEASE=latest
# Change to true after you set your domain and valid lets encrypt email
LETSENCRYPT_ENABLED=false
LETSENCRYPT_EMAIL=${EMAIL}
TRAEFIK_PROTOCOL=http

# Prometheus
PROMETHEUS_RETENTION_SIZE=15GB
PROMETHEUS_RETENTION_TIME=15d
# default prometheus port (9090) conflicts with cockpit in centos
PROMETHEUS_PORT=9000
# Grafana
# Set to empty string to use a subpath
GRAFANA_DOMAIN=
# set to /grafana to use from a subpath
GRAFANA_PATH=/grafana

GRAFANA_ADMIN_PASSWORD=${GRAFANA_PASS}
GRAFANA_HOST_PORT=5050
GRAFANA_BIND_IP=${GRAFANA_BIND}

# Traefik ports
TRAEFIK_HTTP_PORT=8000
TRAEFIK_DASHBOARD_PORT=8080
TRAEFIK_HTTPS_PORT=8443

# Rocket.Chat and metrics ports stay local - traefik handles external traffic
BIND_IP=127.0.0.1

# MongoDB
MONGODB_BIND_IP=127.0.0.1
MONGODB_PORT_NUMBER=27017
EOF

docker compose up -d || oca_fail "rocketchat did not start (docker compose up failed)"

echo
echo -e ${BLU} "Waiting for containers to start..." ${DEF}
sleep 60

MYIP=$(oca_public_ip)

if [ -n "$DOMAIN" ]; then
    ACCESS_URL="https://${DOMAIN}"
else
    ACCESS_URL="http://${MYIP}:8000"
fi

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}               ROCKET.CHAT INSTALLATION COMPLETE                        ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  ACCESS URL:  ${GRN}${ACCESS_URL}${DEF}"
echo
echo -e "${BLU}  Complete the setup wizard on first visit.${DEF}"
if [ -n "$DOMAIN" ]; then
    GRAFANA_URL="http://127.0.0.1:5050/grafana/ (through an SSH tunnel: ssh -L 5050:127.0.0.1:5050 root@${MYIP})"
else
    GRAFANA_URL="http://${MYIP}:5050/grafana/"
fi
echo -e "${BLU}  Grafana: ${GRN}${GRAFANA_URL}${DEF}"
echo -e "${BLU}  Grafana login: ${GRN}admin / ${GRAFANA_PASS}${DEF}"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
Rocket.Chat - Team Communication
==================================

Access: ${ACCESS_URL}

Grafana: ${GRAFANA_URL}
  Username: admin
  Password: ${GRAFANA_PASS}

First-time setup:
  1. Open the URL above
  2. Complete the setup wizard
  3. Create your admin account

Manage Rocket.Chat:
  cd /opt/rocketchat-compose
  docker compose ps
  docker compose logs -f
  docker compose restart

Configuration: /opt/rocketchat-compose/.env

Documentation: https://docs.rocket.chat/

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo

oca_done
