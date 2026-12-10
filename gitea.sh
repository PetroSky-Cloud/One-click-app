#!/bin/bash
OCA_APP=gitea
OCA_APP_DIR=/opt/gitea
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
oca_apt_get -qqq -y install curl net-tools bind9-host mariadb-server uuid-runtime git rsyslog ccze > /dev/null 2>&1

MYIP=$(oca_public_ip)

validate_domain() {
    local domain=$1
    host "$domain" 2>/dev/null | grep -q "has address"
}

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO GITEA INSTALL SCRIPT                               ${GRN}#"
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

printf "${YEL}Please enter Admin Full Name: ${DEF}"
read ADMIN_FULLNAME

printf "${YEL}Please enter Admin User Name: ${DEF}"
read ADMIN_USERNAME

printf "${YEL}Please enter Admin Password: ${DEF}"
read -s ADMIN_PASSWORD
echo

printf "${YEL}Please enter Admin E-Mail: ${DEF}"
read ADMIN_EMAIL

if [ -n "$DOMAIN" ]; then
    oca_caddy $DOMAIN 3003 false
fi

oca_secret_var MYPASSWD uuidgen
oca_secret_var SECRET_KEY uuidgen
oca_secret_var INTERNAL_TOKEN uuidgen

useradd -r -s /bin/false -d /dev/null gitea
mkdir -p /opt/gitea/custom/conf/
touch /opt/gitea/custom/conf/app.ini
cd /opt/gitea
echo -e ${BLU} "Downloading Gitea (latest version)" ${DEF}
GITEA_VERSION=""
for ATTEMPT in 1 2 3; do
    GITEA_VERSION=$(curl -s https://api.github.com/repos/go-gitea/gitea/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    if [ -n "$GITEA_VERSION" ]; then
        break
    fi
    sleep 5
done

if [ -z "$GITEA_VERSION" ]; then
    echo -e "${RED}ERROR: Could not determine latest Gitea version from GitHub API.${DEF}"
    echo -e "${YEL}Log in again to retry the installation.${DEF}"
    return 1 2>/dev/null || exit 1
fi

wget -q -O gitea https://dl.gitea.com/gitea/${GITEA_VERSION}/gitea-${GITEA_VERSION}-linux-amd64
chmod 755 gitea
chown -R gitea:gitea /opt/gitea

# Determine URLs based on domain
if [ -n "$DOMAIN" ]; then
    ROOT_URL="https://${DOMAIN}/"
    SSH_DOMAIN="${DOMAIN}"
    HTTP_ADDR_LINE="HTTP_ADDR = 127.0.0.1"
else
    ROOT_URL="http://${MYIP}:3003/"
    SSH_DOMAIN="${MYIP}"
    HTTP_ADDR_LINE=""
fi

cat > /opt/gitea/custom/conf/app.ini <<-EOF
APP_NAME = Gitea: Go Git Service
RUN_USER = gitea
RUN_MODE = prod
WORK_PATH = /opt/gitea

[database]
DB_TYPE = mysql
HOST = 127.0.0.1:3306
NAME = gitea
USER = gitea
PASSWD = ${MYPASSWD}
SSL_MODE = disable
PATH = data/gogs.db

[repository]
ROOT = /opt/gitea/repos

[server]
DOMAIN = ${SSH_DOMAIN}
HTTP_PORT = 3003
${HTTP_ADDR_LINE}
ROOT_URL = ${ROOT_URL}
DISABLE_SSH = false
SSH_PORT = 2222
OFFLINE_MODE = true
START_SSH_SERVER = true
SSH_DOMAIN = ${SSH_DOMAIN}
SSH_LISTEN_PORT = %(SSH_PORT)s
SSH_ROOT_PATH = /opt/gitea/repos

[mailer]
ENABLED = false
HOST = 127.0.0.1:25
FROM = gitea@${SSH_DOMAIN}
SKIP_VERIFY = true
USER =
PASSWD =

[service]
REGISTER_EMAIL_CONFIRM = false
ENABLE_NOTIFY_MAIL = false
DISABLE_REGISTRATION = true
ENABLE_CAPTCHA = false
REQUIRE_SIGNIN_VIEW = true

[picture]
DISABLE_GRAVATAR = false

[session]
PROVIDER = file

[log]
MODE = file
LEVEL = Notice

[security]
INSTALL_LOCK = true
SECRET_KEY = ${SECRET_KEY}

[attachment]
ENABLE = true
PATH = data/attachments
ALLOWED_TYPES = image/jpeg|image/png|application/pdf|application/zip|application/json|application/gz|application/octet-stream
MAX_SIZE = 32
MAX_FILES = 10

[registry]
ENABLED = true
STORAGE_TYPE = local
PATH = /opt/gitea/docker
SERVE_DATA = true

EOF

cat > /tmp/gitea.sql <<-EOF
create database gitea ;
GRANT ALL PRIVILEGES ON gitea.* TO 'gitea'@'%' IDENTIFIED BY "${MYPASSWD}";
GRANT ALL PRIVILEGES ON gitea.* TO 'gitea'@'%' IDENTIFIED BY "${MYPASSWD}";
GRANT ALL PRIVILEGES ON gitea.* TO 'git'@'%' IDENTIFIED BY "${MYPASSWD}";
EOF

mysql < /tmp/gitea.sql
rm /tmp/gitea.sql

cat > /etc/systemd/system/gitea.service <<-EOF
[Unit]
Description=GITEA
Documentation=https://gitea.io
Wants=network-online.target
After=network-online.target

[Service]
User=gitea
Group=gitea
Environment="START_SSH_SERVER=true"
Environment="SSH_PORT=2222"
PIDFile=/var/run/gitea.pid
ExecReload=/bin/kill -HUP \$MAINPID
ExecStart=/opt/gitea/gitea web
WorkingDirectory=/opt/gitea
KillMode=process
KillSignal=SIGINT
Restart=on-failure
RestartSec=2
StartLimitBurst=3
TasksMax=infinity

[Install]
WantedBy=multi-user.target

EOF

systemctl daemon-reload
systemctl enable gitea.service
oca_service_start gitea.service

sleep 2
echo -e ${YEL} "Migrating database" ${DEF}
sudo -u gitea ./gitea migrate > /dev/null 2>&1
sleep 2

# --name is the old spelling of --username; newer Gitea refuses both together. The full name has its own flag where it exists.
GITEA_FULLNAME_ARGS=()
if sudo -u gitea ./gitea admin user create --help 2>&1 | grep -q -- '--fullname'; then
    GITEA_FULLNAME_ARGS=(--fullname "${ADMIN_FULLNAME}")
fi
sudo -u gitea ./gitea admin user create --username "${ADMIN_USERNAME}" --password "${ADMIN_PASSWORD}" --email "${ADMIN_EMAIL}" \
    "${GITEA_FULLNAME_ARGS[@]}" --admin \
    || oca_fail "The Gitea admin account could not be created"

MYIP=$(oca_public_ip)

if [ -n "$DOMAIN" ]; then
    ACCESS_URL="https://${DOMAIN}"
else
    ACCESS_URL="http://${MYIP}:3003"
fi

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}                     GITEA INSTALLATION COMPLETE                        ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  ACCESS URL:  ${GRN}${ACCESS_URL}${DEF}"
echo -e "${YEL}  GIT SSH:     ${GRN}${SSH_DOMAIN}:2222${DEF}"
echo
echo -e "${BLU}  Admin Credentials:${DEF}"
echo -e "${YEL}    Username: ${GRN}${ADMIN_USERNAME}${DEF}"
echo -e "${YEL}    Password: ${GRN}${ADMIN_PASSWORD}${DEF}"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
Gitea - Lightweight Git Server
==============================

Access: ${ACCESS_URL}
Git SSH: ${SSH_DOMAIN}:2222

Admin Credentials:
  Username: ${ADMIN_USERNAME}
  Password: ${ADMIN_PASSWORD}

Database:
  Host: localhost
  Database: gitea
  User: gitea
  Password: ${MYPASSWD}

Clone via SSH:
  git clone ssh://git@${SSH_DOMAIN}:2222/username/repo.git

Clone via HTTP:
  git clone ${ACCESS_URL}/username/repo.git

Manage Gitea:
  systemctl status gitea      # Check status
  systemctl restart gitea     # Restart
  journalctl -u gitea -f      # View logs

Configuration: /opt/gitea/custom/conf/app.ini
Repositories: /opt/gitea/repos

Update Gitea:
  systemctl stop gitea
  cd /opt/gitea
  wget -O gitea https://dl.gitea.com/gitea/VERSION/gitea-VERSION-linux-amd64
  chmod 755 gitea
  systemctl start gitea

Documentation: https://docs.gitea.io/

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo

oca_done
