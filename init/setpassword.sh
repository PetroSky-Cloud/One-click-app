#!/bin/bash

# >>> oca-run-once
# Run once per VM. cloud-init starts this script again whenever the WHMCS module rewrites the user
# data (package, hostname or password change); such a later run only refreshes the hostname.
# "This VM" is the marker file below, which holds the VM's network card address: a VM cloned from an
# image that ran a script before has another card and gets its own first run. A VM built with the
# script text of before this block (no marker) counts when the password which that text set is the
# service password. The marker is written further down, once the root password is set.
# This block stands outside the literal section: no braces in it, Smarty reads them.
IFS= read -r ONECLICK_HASH <<'OCA_VALUE_END'
{$cloudInitScript.passwordHash}
OCA_VALUE_END
IFS= read -r ONECLICK_DOMAIN <<'OCA_VALUE_END'
{$service.domain}
OCA_VALUE_END
ONECLICK_DONE=/var/lib/petrosky-oneclick.done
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
    [ -z "$ONECLICK_DOMAIN" ] || hostnamectl set-hostname "$ONECLICK_DOMAIN"
    exit 0
fi
# <<< oca-run-once

apt-get update
apt-get install -y wget bash curl net-tools

# Values from WHMCS. Each is read through a quoted here-document, so the shell
# interprets no character of it.
# The service password arrives as a SHA-256 crypt hash (ONECLICK_HASH, read in the run-once block at
# the top), so no readable password is left in the VM's cloud-init data. Never go back to the plain
# service password value: since module 4.5.0 it renders empty, and the VM would get no root password.
SERVICE_DOMAIN="$ONECLICK_DOMAIN"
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

if [ -n "$ONECLICK_HASH" ]; then
    printf '%s\n' "root:$ONECLICK_HASH" | chpasswd -e > /dev/null 2>&1
    echo "[$(date)] Root password updated"
    # The VM counts as done once the root password is set (see the run-once block at the top).
    echo "$ONECLICK_CARDS" > "$ONECLICK_DONE"
else
    echo "[$(date)] WARNING: No password configured!"
fi

if [ -n "$CONFIG_USER" ] && [ "$CONFIG_USER" != "{config.ciuser}" ] && [ "$CONFIG_USER" != "root" ]; then
    if [ -n "$ONECLICK_HASH" ]; then
        useradd -m -s /bin/bash "$CONFIG_USER" 2>/dev/null || true
        printf '%s\n' "$CONFIG_USER:$ONECLICK_HASH" | chpasswd -e > /dev/null 2>&1
        usermod -aG sudo "$CONFIG_USER"
        echo "[$(date)] Created user: $CONFIG_USER"
    fi
fi
{/literal}
