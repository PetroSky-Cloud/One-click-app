#!/bin/bash

apt-get update
apt-get install -y wget bash curl net-tools

# Values from WHMCS. Each is read through a quoted here-document, so the shell
# interprets no character of it (a password may hold dollar signs, quotes, backticks, spaces).
IFS= read -r SERVICE_PASSWORD <<'OCA_VALUE_END'
{$service.password}
OCA_VALUE_END
IFS= read -r SERVICE_DOMAIN <<'OCA_VALUE_END'
{$service.domain}
OCA_VALUE_END
IFS= read -r CONFIG_PASSWORD <<'OCA_VALUE_END'
{$config.password}
OCA_VALUE_END
IFS= read -r CONFIG_USER <<'OCA_VALUE_END'
{$config.ciuser}
OCA_VALUE_END

{literal}
set -euo pipefail

echo "[$(date)] System Setup Started"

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
    printf '%s\n' "root:$PASSWORD_TO_USE" | chpasswd > /dev/null 2>&1
    echo "[$(date)] Root password updated"
else
    echo "[$(date)] WARNING: No password configured!"
fi

if [ -n "$CONFIG_USER" ] && [ "$CONFIG_USER" != "{config.ciuser}" ] && [ "$CONFIG_USER" != "root" ]; then
    if [ -n "$PASSWORD_TO_USE" ]; then
        useradd -m -s /bin/bash "$CONFIG_USER" 2>/dev/null || true
        printf '%s\n' "$CONFIG_USER:$PASSWORD_TO_USE" | chpasswd > /dev/null 2>&1
        usermod -aG sudo "$CONFIG_USER"
        echo "[$(date)] Created user: $CONFIG_USER"
    fi
fi
{/literal}
