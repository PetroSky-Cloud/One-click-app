#!/bin/bash
OCA_APP=clawdbot
OCA_APP_DIR=/home/openclaw/.openclaw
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

echo -e ${GRN} "Installing system dependencies" ${DEF}
oca_apt_get update -qq
oca_apt_get -qqq -y install curl wget gnupg ca-certificates net-tools ufw fail2ban openssl > /dev/null 2>&1

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO OPENCLAW INSTALL SCRIPT                             ${GRN}#"
echo -e ${GRN} "# ${YEL}Self-Hosted Personal AI Assistant (formerly Clawdbot)          ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo
echo -e ${YEL}

echo -e ${BLU} "Configuring firewall (UFW)..." ${DEF}
ufw default deny incoming > /dev/null 2>&1
ufw default allow outgoing > /dev/null 2>&1
ufw allow ssh > /dev/null 2>&1
ufw --force enable > /dev/null 2>&1
echo -e ${GRN} "Firewall enabled (SSH only)" ${DEF}

echo -e ${BLU} "Configuring fail2ban..." ${DEF}
cat > /etc/fail2ban/jail.local << 'EOFFAIL2BAN'
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
banaction = ufw

[sshd]
enabled = true
port = ssh
filter = sshd
logpath = /var/log/auth.log
maxretry = 3
bantime = 24h
EOFFAIL2BAN
systemctl enable fail2ban > /dev/null 2>&1
systemctl restart fail2ban > /dev/null 2>&1
echo -e ${GRN} "Fail2ban configured (SSH protection)" ${DEF}

# OpenClaw's npm package requires Node.js 24.16 or newer (see "engines" in its package.json).
echo -e ${BLU} "Installing Node.js 24..." ${DEF}
curl -fsSL https://deb.nodesource.com/setup_24.x | bash - > /dev/null 2>&1
oca_apt_get install -y nodejs > /dev/null 2>&1

NODE_VERSION=$(node --version 2>/dev/null)
if [ "$(printf '%s\n' v24.16.0 "$NODE_VERSION" | sort -V | head -n 1)" != "v24.16.0" ]; then
    oca_fail "Node.js 24.16 or newer is required, found: ${NODE_VERSION:-none}"
fi
echo -e ${GRN} "Node.js ${NODE_VERSION} installed" ${DEF}

echo -e ${BLU} "Adding swap space (2GB)..." ${DEF}
if [ ! -f /swapfile ]; then
    fallocate -l 2G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile > /dev/null 2>&1
    swapon /swapfile
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo -e ${BLU} "Installing OpenClaw..." ${DEF}
if ! npm install -g openclaw@latest > /root/openclaw-install.log 2>&1; then
    tail -n 15 /root/openclaw-install.log
    oca_fail "OpenClaw could not be installed. Full log: /root/openclaw-install.log"
fi

OPENCLAW_VERSION=$(openclaw --version 2>/dev/null)
[ -n "$OPENCLAW_VERSION" ] || oca_fail "OpenClaw was installed but does not run. Full log: /root/openclaw-install.log"
echo -e ${GRN} "OpenClaw ${OPENCLAW_VERSION} installed" ${DEF}

echo -e ${BLU} "Creating openclaw user..." ${DEF}
useradd -m -s /bin/bash openclaw 2>/dev/null || true

echo -e ${BLU} "Configuring npm for openclaw user..." ${DEF}
sudo -u openclaw mkdir -p /home/openclaw/.npm-global
sudo -u openclaw npm config set prefix '/home/openclaw/.npm-global'
echo 'export PATH=/home/openclaw/.npm-global/bin:$PATH' >> /home/openclaw/.bashrc
echo 'export PATH=/home/openclaw/.npm-global/bin:$PATH' >> /home/openclaw/.profile

echo -e ${BLU} "Generating gateway auth token..." ${DEF}
oca_secret_var GATEWAY_TOKEN openssl rand -hex 32

echo -e ${BLU} "Creating secure OpenClaw configuration..." ${DEF}
sudo -u openclaw mkdir -p /home/openclaw/.openclaw

cat > /home/openclaw/.openclaw/openclaw.json << EOFCONFIG
{
  "gateway": {
    "mode": "local",
    "bind": "loopback",
    "port": 18789,
    "auth": {
      "mode": "token",
      "token": "${GATEWAY_TOKEN}"
    },
    "controlUi": {
      "dangerouslyDisableDeviceAuth": false
    }
  },
  "agents": {
    "defaults": {
      "sandbox": {
        "mode": "all",
        "scope": "agent",
        "workspaceAccess": "none"
      }
    }
  },
  "discovery": {
    "mdns": {
      "mode": "off"
    }
  },
  "logging": {
    "redactSensitive": "tools"
  }
}
EOFCONFIG

chown -R openclaw:openclaw /home/openclaw/.openclaw
chmod 700 /home/openclaw/.openclaw
chmod 600 /home/openclaw/.openclaw/openclaw.json
echo -e ${GRN} "Secure configuration created" ${DEF}

# The configuration above runs every agent tool in a sandbox container. That needs Docker,
# the service user's access to it, and OpenClaw's sandbox image (it is not downloaded on demand).
echo -e ${BLU} "Installing Docker for the tool sandbox..." ${DEF}
oca_install_docker
usermod -aG docker openclaw
echo -e ${BLU} "Building the sandbox image (this takes a few minutes)..." ${DEF}
bash "$(npm root -g)/openclaw/scripts/sandbox-image-build.sh" > /root/openclaw-sandbox-build.log 2>&1 \
    || oca_fail "The OpenClaw sandbox image could not be built. Full log: /root/openclaw-sandbox-build.log"

OPENCLAW_BIN=$(which openclaw 2>/dev/null || echo "/usr/bin/openclaw")

echo -e ${BLU} "Setting up systemd service..." ${DEF}
cat > /etc/systemd/system/openclaw-gateway.service << EOFSERVICE
[Unit]
Description=OpenClaw Gateway
After=network.target

[Service]
Type=simple
User=openclaw
WorkingDirectory=/home/openclaw
ExecStart=${OPENCLAW_BIN} gateway
Restart=always
RestartSec=10
Environment=NODE_ENV=production
Environment=OPENCLAW_GATEWAY_BIND=loopback

[Install]
WantedBy=multi-user.target
EOFSERVICE

systemctl daemon-reload

MYIP=$(oca_public_ip)

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}                  OPENCLAW INSTALLATION COMPLETE                        ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  NEXT STEPS:${DEF}"
echo
echo -e "${BLU}  1. Run the onboarding wizard:${DEF}"
echo -e "     sudo -iu openclaw openclaw onboard"
echo
echo -e "${BLU}  2. Start the gateway service:${DEF}"
echo -e "     systemctl enable --now openclaw-gateway"
echo
echo -e "${BLU}  3. Access Control UI via SSH tunnel:${DEF}"
echo -e "     ssh -L 18789:127.0.0.1:18789 root@${MYIP}"
echo -e "     Then open: ${GRN}http://127.0.0.1:18789/${DEF}"
echo
echo -e "${BLU}  4. Run security audit after setup:${DEF}"
echo -e "     sudo -iu openclaw openclaw security audit --deep"
echo
echo -e "${RED}  SECURITY:${DEF}"
echo -e "  - Gateway auth token generated (see /root/credentials.txt)"
echo -e "  - Gateway binds to localhost only (never exposed publicly)"
echo -e "  - Sandbox: enabled for all agents (isolated tool execution)"
echo -e "  - mDNS discovery: disabled"
echo -e "  - Set dmPolicy to 'pairing' per channel during onboarding"
echo -e "  - Never expose port 18789 to the internet"
echo
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/credentials.txt << EOF
OpenClaw Credentials
====================

Gateway Auth Token: ${GATEWAY_TOKEN}
Server IP: ${MYIP}

Use this token when connecting remote clients or the Control UI.
Keep this file secure and delete after noting credentials.

Generated: $(date)
EOF
chmod 600 /root/credentials.txt

cat > /root/README.txt << EOF
OpenClaw - Self-Hosted Personal AI Assistant
=============================================

Version: ${OPENCLAW_VERSION}
Server IP: ${MYIP}

SETUP INSTRUCTIONS
==================

1. Run the onboarding wizard (interactive):
   sudo -iu openclaw openclaw onboard

   This will:
   - Set up your AI provider (Anthropic Claude or OpenAI)
   - Configure messaging channels (Telegram, WhatsApp, Discord, etc.)
   - Create your workspace

2. Start the gateway service:
   systemctl enable --now openclaw-gateway

3. Access the Control UI:
   From your local machine, create an SSH tunnel:
   ssh -L 18789:127.0.0.1:18789 root@${MYIP}

   Then open in browser:
   http://127.0.0.1:18789/

4. Run security audit:
   sudo -iu openclaw openclaw security audit --deep

AVAILABLE CHANNELS
==================
- Telegram (easiest to set up)
- WhatsApp (via WhatsApp Web)
- Discord
- Slack
- Signal
- Matrix
- Microsoft Teams
- Google Chat
- WebChat
- iMessage (via BlueBubbles)

SECURITY
========
- Gateway binds to localhost only (127.0.0.1:18789)
- Gateway auth: token mode (see /root/credentials.txt)
- Sandbox: enabled for all agents (tools run in Docker containers without network)
- The openclaw service user is in the docker group so the gateway can start these containers
- mDNS discovery: disabled
- Set dmPolicy to 'pairing' per channel during onboarding
- Access via SSH tunnel or Tailscale only
- Never expose port 18789 to the internet directly
- UFW firewall enabled (SSH only, all other ports blocked)
- Fail2ban active (blocks IPs after 3 failed SSH attempts for 24h)

FIREWALL COMMANDS
=================
ufw status                    # Check firewall status
fail2ban-client status sshd   # Check banned IPs
fail2ban-client unban <IP>    # Unban an IP address

MANAGEMENT COMMANDS
===================
openclaw gateway              # Start gateway (foreground)
openclaw doctor               # Check configuration health
openclaw security audit       # Run security audit
openclaw security audit --deep # Deep security audit
openclaw channels list        # List connected channels
openclaw skills list          # List available skills
openclaw pairing list <chan>  # List pending pairing requests
systemctl status openclaw-gateway   # Check service status
systemctl restart openclaw-gateway  # Restart service
journalctl -u openclaw-gateway -f   # View logs

DATA & CONFIG
=============
Config: /home/openclaw/.openclaw/openclaw.json
Data:   /home/openclaw/.openclaw/
Logs:   journalctl -u openclaw-gateway

RESOURCES
=========
Documentation: https://docs.openclaw.ai
GitHub: https://github.com/openclaw/openclaw
Website: https://openclaw.ai

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo -e "${BLU}Credentials: /root/credentials.txt${DEF}"
echo

oca_done
