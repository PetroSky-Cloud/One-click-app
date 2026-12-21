#!/bin/bash
# MinIO is retired as a one-click app: this script installs nothing. It stays in the repository
# because order templates still point to it, so the customer gets a clear notice, not a download error.
# Old templates load this file into the login shell from /etc/profile.d: no exit here, and nothing
# happens for other users or for a login without a terminal session.
if [ "$(id -u)" -eq 0 ] && { [ "${BASH_SOURCE:-$0}" = "$0" ] || [ "${-#*i}" != "$-" ]; }; then
    if [ -e /opt/minio ]; then
        cat << 'EOF'

MinIO was installed on this server earlier. Nothing was changed.
MinIO is no longer available as a one-click app and cannot be installed again: keep its data in
/opt/minio and its Docker volumes, and make a backup.
Its developers archived the project, so it gets no more updates. Please open a support ticket and
we will help you move to another app.

EOF
    else
        minio_notice=$(cat << 'EOF'
MinIO is no longer available as a one-click app. Its developers archived the project, and
the free server image can no longer be downloaded.
Nothing was installed or changed on this server.
Please open a support ticket and we will help you choose another app.
EOF
)
        printf '\n%s\n\n' "$minio_notice"
        # Never replace the README of another app: it may hold passwords.
        [ -e /root/README.txt ] || printf '%s\n' "$minio_notice" > /root/README.txt
        unset minio_notice
    fi
    rm -f /etc/profile.d/install.sh
fi
