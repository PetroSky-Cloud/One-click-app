#!/bin/bash
# Install Docker CE with the compose plugin (Debian or Ubuntu). Exit 0 only if "docker compose" works afterwards.

RED='\e[31m'
BLU='\e[34m'
GRN='\e[32m'
YEL='\033[0;33m'
DEF='\e[0m'

LOG=/var/log/oca-docker-install.log
: > "$LOG"

# apt-get that waits while another package job holds a lock (the automatic updates right after first boot).
apt_wait() {
    local try
    for try in $(seq 1 60); do
        DEBIAN_FRONTEND=noninteractive LC_ALL=C apt-get -o DPkg::Lock::Timeout=600 "$@" > "$LOG.step" 2>&1 && { cat "$LOG.step" >> "$LOG"; return 0; }
        cat "$LOG.step" >> "$LOG"
        grep -q -i -E "could not get lock|unable to (acquire|lock)" "$LOG.step" || return 1
        sleep 10
    done
    return 1
}

echo -e "${BLU} Please wait preparing the initial setup ${DEF}"
apt_wait remove --purge -y docker.io docker-doc docker-compose podman-docker containerd runc

apt_wait update
apt_wait install -y ca-certificates curl
install -m 0755 -d /etc/apt/keyrings >> "$LOG" 2>&1

if grep -qio id=debian /etc/os-release ; then
    echo -e ${BLU} "Debian Detected" ${DEF}
    echo -e ${GRN} "Add Docker's official GPG key:" ${DEF}
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc 2>> "$LOG"
    chmod a+r /etc/apt/keyrings/docker.asc
    echo -e ${GRN} "Add the repository to Apt sources:" ${DEF}
    cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
elif grep -qio id=ubuntu /etc/os-release ; then
    echo -e ${BLU} "Ubuntu Detected" ${DEF}
    echo -e ${GRN} "Add Docker's official GPG key:" ${DEF}
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc 2>> "$LOG"
    chmod a+r /etc/apt/keyrings/docker.asc
    echo -e ${GRN} "Add the repository to Apt sources:" ${DEF}
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" > /etc/apt/sources.list.d/docker.list
else
    echo "Unsupported OS"
    exit 2
fi

apt_wait update
apt_wait install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

if docker compose version > /dev/null 2>&1; then
    echo -e ${BLU} Docker is installed successfully ${DEF}
else
    echo -e ${RED} "ERROR: Docker could not be installed. Last lines of $LOG:" ${DEF}
    tail -n 20 "$LOG"
    exit 1
fi
