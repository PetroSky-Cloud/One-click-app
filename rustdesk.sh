#!/bin/bash
OCA_APP=rustdesk
OCA_APP_DIR=/opt/rustdesk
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
oca_apt_get -qqq -y install curl net-tools > /dev/null 2>&1

MYIP=$(oca_public_ip)

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO RUSTDESK SERVER INSTALL SCRIPT                      ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo
echo -e "${BLU}  RustDesk is a self-hosted remote desktop server.${DEF}"
echo -e "${BLU}  No domain or web interface needed - clients connect${DEF}"
echo -e "${BLU}  directly using your server IP and encryption key.${DEF}"
echo

echo -e ${BLU} "Installing Docker..." ${DEF}
oca_install_docker

echo -e ${BLU} "Setting up RustDesk server..." ${DEF}
mkdir -p /opt/rustdesk
cd /opt/rustdesk

cat > /opt/rustdesk/docker-compose.yml << EOF
services:
  rustdesk-server:
    container_name: rustdesk-server
    image: rustdesk/rustdesk-server-s6:latest
    network_mode: "host"
    environment:
      - RELAY=${MYIP}:21117
      - ENCRYPTED_ONLY=1
    volumes:
      - ./data:/data
    restart: unless-stopped
EOF

echo -e ${BLU} "Pulling and starting RustDesk server..." ${DEF}
docker compose pull
docker compose up -d || oca_fail "rustdesk did not start (docker compose up failed)"

echo -e ${BLU} "Waiting for RustDesk server to start..." ${DEF}
TIMEOUT=60
ELAPSED=0
while [ $ELAPSED -lt $TIMEOUT ]; do
    if docker ps --format '{{.Names}}' | grep -q "rustdesk-server"; then
        HEALTH=$(docker inspect --format='{{.State.Health.Status}}' rustdesk-server 2>/dev/null || echo "none")
        if [ "$HEALTH" = "healthy" ]; then
            echo -e "${GRN}RustDesk server is running!${DEF}"
            break
        fi
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
    echo -e "${BLU}  Still waiting... (${ELAPSED}s)${DEF}"
done

if ! docker ps --format '{{.Names}}' | grep -q "rustdesk-server"; then
    echo -e "${RED}WARNING: RustDesk container may not have started.${DEF}"
    echo -e "${YEL}Check: cd /opt/rustdesk && docker compose logs${DEF}"
fi

echo -e ${BLU} "Waiting for encryption key generation..." ${DEF}
PUBLIC_KEY=""
KEY_WAIT=0
while [ $KEY_WAIT -lt 30 ]; do
    if [ -f /opt/rustdesk/data/id_ed25519.pub ]; then
        PUBLIC_KEY=$(cat /opt/rustdesk/data/id_ed25519.pub)
        if [ -n "$PUBLIC_KEY" ]; then
            echo -e "${GRN}Encryption key generated!${DEF}"
            break
        fi
    fi
    sleep 2
    KEY_WAIT=$((KEY_WAIT + 2))
done

if [ -z "$PUBLIC_KEY" ]; then
    echo -e "${RED}WARNING: Could not read public key. Check /opt/rustdesk/data/${DEF}"
    PUBLIC_KEY="(key not yet generated - check /opt/rustdesk/data/id_ed25519.pub)"
fi

MYIP=$(oca_public_ip)

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}              RUSTDESK SERVER INSTALLATION COMPLETE                     ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  SERVER IP:   ${GRN}${MYIP}${DEF}"
echo
echo -e "${YEL}  PUBLIC KEY:  ${GRN}${PUBLIC_KEY}${DEF}"
echo
echo -e "${BLU}  CLIENT SETUP:${DEF}"
echo -e "${BLU}    1. Open RustDesk client on your computer/phone${DEF}"
echo -e "${BLU}    2. Click the menu (three dots) > Network${DEF}"
echo -e "${BLU}    3. Unlock Network Settings${DEF}"
echo -e "${BLU}    4. Set ID Server to: ${GRN}${MYIP}${DEF}"
echo -e "${BLU}    5. Set Key to: ${GRN}${PUBLIC_KEY}${DEF}"
echo -e "${BLU}    6. Click Apply and restart RustDesk${DEF}"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
RustDesk Server - Self-Hosted Remote Desktop
=============================================

Server IP: ${MYIP}
Public Key: ${PUBLIC_KEY}

Client Setup (Desktop - Windows/Mac/Linux):
  1. Download RustDesk from https://rustdesk.com
  2. Open RustDesk
  3. Click the menu (three dots) next to your ID
  4. Go to Network > Unlock Network Settings
  5. Set "ID Server" to: ${MYIP}
  6. Set "Key" to: ${PUBLIC_KEY}
  7. Leave "Relay Server" empty (auto-detected)
  8. Click Apply and restart RustDesk

Client Setup (Mobile - iOS/Android):
  1. Install RustDesk from App Store / Play Store
  2. Open RustDesk
  3. Tap the menu icon > Settings > Network
  4. Set "ID Server" to: ${MYIP}
  5. Set "Key" to: ${PUBLIC_KEY}
  6. Save and restart the app

Security:
  - All connections are encrypted (Ed25519 + NaCl)
  - Only clients with the correct public key can connect
  - P2P connections when possible, relay through your server otherwise

Ports Used:
  - 21115/tcp: NAT type test
  - 21116/tcp+udp: ID registration, heartbeat, hole punching
  - 21117/tcp: Relay connections
  - 21118/tcp: WebSocket (web client)
  - 21119/tcp: WebSocket relay (web client)

Manage RustDesk Server:
  cd /opt/rustdesk
  docker compose ps              # Check status
  docker compose logs -f         # View logs
  docker compose restart         # Restart
  docker compose pull && docker compose up -d  # Update

View Public Key:
  cat /opt/rustdesk/data/id_ed25519.pub

Backup (IMPORTANT - if keys are lost, all clients must be reconfigured):
  cp -r /opt/rustdesk/data /root/rustdesk-backup

Data Directory: /opt/rustdesk/data
  - id_ed25519      : Server private key (keep secure!)
  - id_ed25519.pub  : Server public key (distribute to clients)
  - db_v2.sqlite3   : Peer registration database

Documentation: https://rustdesk.com/docs

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo

oca_done
