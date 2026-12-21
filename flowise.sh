#!/bin/bash
# Flowise is retired as a one-click app: this script installs nothing. It stays in the repository
# because order templates still point to it, so the customer gets a clear notice, not a download error.
# Old templates load this file into the login shell from /etc/profile.d: no exit here, and nothing
# happens for other users or for a login without a terminal session.
if [ "$(id -u)" -eq 0 ] && { [ "${BASH_SOURCE:-$0}" = "$0" ] || [ "${-#*i}" != "$-" ]; }; then
    if [ -e /opt/flowise ]; then
        cat << 'EOF'

Flowise was installed on this server earlier. Nothing was changed.
Flowise is no longer available as a one-click app and cannot be installed again: keep its data in
/opt/flowise and its Docker volumes, and make a backup.
Its last version has security problems that will not be fixed. Please open a support ticket and
we will help you move to another app.

EOF
    else
        flowise_notice=$(cat << 'EOF'
Flowise is no longer available as a one-click app. Its developers ended the project in
August 2026, and its last version has security problems that will not be fixed.
Nothing was installed or changed on this server.
Please open a support ticket and we will help you choose another app.
EOF
)
        printf '\n%s\n\n' "$flowise_notice"
        # Never replace the README of another app: it may hold passwords.
        [ -e /root/README.txt ] || printf '%s\n' "$flowise_notice" > /root/README.txt
        unset flowise_notice
    fi
    rm -f /etc/profile.d/install.sh
fi
