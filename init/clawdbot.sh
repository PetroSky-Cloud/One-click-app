#!/bin/bash
# PetroSky: run once per VM. A later run only refreshes the hostname.
ONECLICK_DONE=/var/lib/petrosky-oneclick.done
ONECLICK_HASH='{$cloudInitScript.passwordHash}'
ONECLICK_CARDS="$(for ONECLICK_N in /sys/class/net/*; do [ -e "$ONECLICK_N/device" ] && cat "$ONECLICK_N/address"; done 2>/dev/null)"
ONECLICK_RAN=0
for ONECLICK_M in $ONECLICK_CARDS; do
    grep -qis -F "$ONECLICK_M" "$ONECLICK_DONE" && ONECLICK_RAN=1
done
if [ "$ONECLICK_RAN" = 0 ] && [ -n "$ONECLICK_HASH" ]; then
    for ONECLICK_F in /var/lib/cloud/instances/*/user-data.txt; do
        grep -qs 'PetroSky-Cloud/One-click-app' "$ONECLICK_F" || continue
        grep -qs 'petrosky-oneclick.done' "$ONECLICK_F" && continue
        ONECLICK_P="$(sed -n 's/^SERVICE_PASSWORD="\(.*\)"[[:space:]]*$/\1/p' "$ONECLICK_F" | head -n 1)"
        [ -n "$ONECLICK_P" ] || continue
        if printf '%s\n%s\n' "$ONECLICK_P" "$ONECLICK_HASH" | perl -e 'chomp(my $p = <STDIN>); chomp(my $h = <STDIN>); exit(crypt($p, $h) eq $h ? 0 : 1)'; then
            ONECLICK_RAN=1
            echo "$ONECLICK_CARDS" > "$ONECLICK_DONE"
        fi
    done
    ONECLICK_P=
fi
if [ "$ONECLICK_RAN" = 1 ]; then
    ONECLICK_DOMAIN='{$service.domain}'
    [ -z "$ONECLICK_DOMAIN" ] || hostnamectl set-hostname "$ONECLICK_DOMAIN"
    exit 0
fi

apt-get update
apt-get install -y wget bash curl net-tools ufw fail2ban

wget -O /etc/profile.d/install.sh -q https://raw.githubusercontent.com/PetroSky-Cloud/One-click-app/main/clawdbot.sh
chmod +x /etc/profile.d/install.sh


SERVICE_PASSWORD='{$cloudInitScript.passwordHash}'
SERVICE_DOMAIN="{$service.domain}"
CONFIG_PASSWORD=""
CONFIG_USER="{$config.ciuser}"

{literal}
set -euo pipefail

echo "[$(date)] OpenClaw Installation Started"

# Configure UFW firewall
echo "[$(date)] Configuring firewall..."
ufw default deny incoming > /dev/null 2>&1
ufw default allow outgoing > /dev/null 2>&1
ufw allow ssh > /dev/null 2>&1
ufw --force enable > /dev/null 2>&1
echo "[$(date)] UFW firewall enabled (SSH only)"

# Configure fail2ban for SSH brute-force protection
echo "[$(date)] Configuring fail2ban..."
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
echo "[$(date)] Fail2ban configured (SSH protection)"

if [ -n "$SERVICE_DOMAIN" ] && [ "$SERVICE_DOMAIN" != "{service.domain}" ]; then
    hostnamectl set-hostname "$SERVICE_DOMAIN"
    echo "[$(date)] Hostname set to: $SERVICE_DOMAIN"
fi

PASSWORD_TO_USE=""
if [ -n "$CONFIG_PASSWORD" ] && [ "$CONFIG_PASSWORD" != "{config.password}" ]; then
    PASSWORD_TO_USE="$CONFIG_PASSWORD"
elif [ -n "$SERVICE_PASSWORD" ] && [ "$SERVICE_PASSWORD" != "{service.password}" ]; then
    PASSWORD_TO_USE="$SERVICE_PASSWORD"
fi

if [ -n "$PASSWORD_TO_USE" ]; then
    echo "root:$PASSWORD_TO_USE" | chpasswd -e > /dev/null 2>&1
    echo "[$(date)] Root password updated"
else
    echo "[$(date)] WARNING: No password configured!"
fi
[ -z "$PASSWORD_TO_USE" ] || echo "$ONECLICK_CARDS" > "$ONECLICK_DONE"

if [ -n "$CONFIG_USER" ] && [ "$CONFIG_USER" != "{config.ciuser}" ] && [ "$CONFIG_USER" != "root" ]; then
    if [ -n "$PASSWORD_TO_USE" ]; then
        useradd -m -s /bin/bash "$CONFIG_USER" 2>/dev/null || true
        echo "$CONFIG_USER:$PASSWORD_TO_USE" | chpasswd -e > /dev/null 2>&1
        usermod -aG sudo "$CONFIG_USER"
        echo "[$(date)] Created user: $CONFIG_USER"
    fi
fi

echo "[$(date)] Security hardening complete"
{/literal}

