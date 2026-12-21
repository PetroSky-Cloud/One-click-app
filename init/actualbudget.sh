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
apt-get install -y wget bash curl net-tools

# Download installer with retry - a failed wget must not leave a silent 0-byte file
for attempt in 1 2 3; do
    wget -q -O /root/actualbudget-install.sh https://raw.githubusercontent.com/PetroSky-Cloud/One-click-app/main/actualbudget.sh && [ -s /root/actualbudget-install.sh ] && break
    sleep 5
done

# Run the installer only for interactive root logins (not scp or ssh commands)
cat > /etc/profile.d/install.sh <<'STUB'
[ "$(id -u)" -eq 0 ] || return 0 2>/dev/null || exit 0
case $- in *i*) ;; *) return 0 2>/dev/null || exit 0 ;; esac
[ -t 0 ] || return 0 2>/dev/null || exit 0
[ -s /root/actualbudget-install.sh ] && bash /root/actualbudget-install.sh
STUB

SERVICE_PASSWORD='{$cloudInitScript.passwordHash}'
SERVICE_DOMAIN="{$service.domain}"
CONFIG_PASSWORD=""
CONFIG_USER="{$config.ciuser}"

{literal}
set -euo pipefail

echo "[$(date)] Actual Budget Installation Started"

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

echo "[$(date)] Actual Budget init complete - run install.sh on first SSH login"
{/literal}

