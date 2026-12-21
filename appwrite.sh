#!/bin/bash

RED='\e[31m'
BLU='\e[34m'
GRN='\e[32m'
YEL='\033[0;33m'
DEF='\e[0m'

echo -e ${GRN} "Installing system utils" ${DEF}
apt-get update -qq
apt-get -qqq -y install curl net-tools bind9-host openssl > /dev/null 2>&1

MYIP=$(curl -4s --max-time 10 ifconfig.me 2>/dev/null || curl -4s --max-time 10 icanhazip.com 2>/dev/null)

validate_domain() {
    local domain=$1
    host "$domain" 2>/dev/null | grep -q "has address"
}

echo
echo
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo -e ${GRN} "# ${BLU}WELCOME TO APPWRITE INSTALL SCRIPT                           ${GRN}#"
echo -e ${GRN} "# ------------------------------------------------------------- #"
echo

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

echo
printf "${YEL}Please enter your e-mail address (used for TLS certificates): ${DEF}"
read EMAIL

echo -e ${BLU} "Installing Docker..." ${DEF}
curl -s https://raw.githubusercontent.com/PetroSky-Cloud/One-click-app/main/docker.sh | bash

# Does this server already hold Appwrite data? Its keys and passwords must then stay as they are.
if ! AW_VOLUMES="$(docker volume ls -q 2>/dev/null)"; then
    echo -e "${RED} ERROR: Docker is not running or could not be installed. Nothing was changed. ${DEF}"
    echo -e "${YEL} Log in again as root to retry, or contact support. ${DEF}"
    return 1 2>/dev/null || exit 1
fi
AW_HAS_DATA=0
printf '%s\n' "$AW_VOLUMES" | grep -qE 'appwrite-(mongodb|mariadb)$' && AW_HAS_DATA=1
if [ "$AW_HAS_DATA" = 1 ] && [ ! -s /opt/appwrite/.env ]; then
    echo -e "${RED} ERROR: this server holds data of an earlier Appwrite, but its settings file /opt/appwrite/.env is missing. ${DEF}"
    echo -e "${YEL} The data can only be opened with the passwords from that file. Nothing was changed: please contact support. ${DEF}"
    return 1 2>/dev/null || exit 1
fi

echo -e ${BLU} "Installing Appwrite..." ${DEF}

# Appwrite terminates TLS itself (Let's Encrypt on 80/443) - no Caddy needed
cd /opt
docker run --rm \
    --volume /var/run/docker.sock:/var/run/docker.sock \
    --volume /opt/appwrite:/usr/src/code/appwrite:rw \
    --entrypoint="install" \
    appwrite/appwrite:1.9.5 \
    --http-port 80 --https-port 443 --interactive=n --no-start=true
AW_INSTALLER_RC=$?
if [ "$AW_INSTALLER_RC" != 0 ] || [ ! -s /opt/appwrite/.env ] || [ ! -s /opt/appwrite/docker-compose.yml ]; then
    echo -e "${RED} ERROR: the Appwrite installer failed. Appwrite was not started. ${DEF}"
    echo -e "${YEL} Log in again as root to retry, or contact support. ${DEF}"
    return 1 2>/dev/null || exit 1
fi

if [ -z "$MYIP" ]; then
    MYIP=$(curl -4s --max-time 10 ifconfig.me 2>/dev/null || curl -4s --max-time 10 icanhazip.com 2>/dev/null || echo "YOUR_SERVER_IP")
fi

if [ -n "$DOMAIN" ]; then
    ACCESS_URL="https://${DOMAIN}"
    APP_DOMAIN="${DOMAIN}"
else
    ACCESS_URL="http://${MYIP}"
    APP_DOMAIN="${MYIP}"
fi

cd /opt/appwrite

set_env() {
    if grep -q "^$1=" .env; then
        sed -i "s|^$1=.*|$1=$2|" .env
    else
        echo "$1=$2" >> .env
    fi
}
set_env _APP_ENV production
set_env _APP_DOMAIN "${APP_DOMAIN}"
set_env _APP_DOMAIN_TARGET_A "${MYIP}"
if [ -n "$EMAIL" ]; then
    set_env _APP_SYSTEM_SECURITY_EMAIL_ADDRESS "${EMAIL}"
fi

# Appwrite's installer writes fixed example values for its internal keys and database passwords.
# Replace them before the first start. On a server that already holds Appwrite data they must
# stay: the database password is stored in the database volume and the key encrypts stored data.
aw_secret() {   # <NAME> <example value> <random bytes>
    [ "$AW_HAS_DATA" = 0 ] || return 0
    grep -qE "^$1=\"?($2)?\"?\$" .env || return 0   # example value, or empty after a failed try
    set_env "$1" "$(openssl rand -hex "$3")"
}
aw_secret _APP_OPENSSL_KEY_V1 your-secret-key 32
aw_secret _APP_EXECUTOR_SECRET your-secret-key 32
aw_secret _APP_DB_PASS password 16
aw_secret _APP_DB_ROOT_PASS rootsecretpassword 16
AW_EXAMPLE_LEFT=0
for AW_NAME in _APP_OPENSSL_KEY_V1 _APP_EXECUTOR_SECRET _APP_DB_PASS _APP_DB_ROOT_PASS; do
    case "$(sed -n "s/^$AW_NAME=//p" .env 2>/dev/null | head -n 1 | tr -d '"')" in
        ""|your-secret-key|password|rootsecretpassword) AW_EXAMPLE_LEFT=1 ;;
    esac
done
if [ "$AW_EXAMPLE_LEFT" = 1 ] && [ "$AW_HAS_DATA" = 0 ]; then
    echo -e "${RED} ERROR: the Appwrite keys could not be generated in /opt/appwrite/.env. Appwrite was not started. ${DEF}"
    echo -e "${YEL} Log in again as root to retry, or contact support. ${DEF}"
    return 1 2>/dev/null || exit 1
fi
AW_NOTE=""
if [ "$AW_EXAMPLE_LEFT" = 1 ]; then
    AW_NOTE="IMPORTANT: this Appwrite was installed with example keys in /opt/appwrite/.env.
They were left as they are, because existing data depends on them.
Contact support before you use this server in production."
fi

echo -e ${BLU} "Starting Appwrite (this may take a few minutes)..." ${DEF}
docker compose up -d

echo -e ${BLU} "Waiting for Appwrite to become ready..." ${DEF}
for i in $(seq 1 36); do
    curl -s -o /dev/null http://127.0.0.1:80 && break
    sleep 5
done

echo
echo -e "${GRN}========================================================================${DEF}"
echo -e "${GRN}                   APPWRITE INSTALLATION COMPLETE                       ${DEF}"
echo -e "${GRN}========================================================================${DEF}"
echo
echo -e "${YEL}  ACCESS URL:  ${GRN}${ACCESS_URL}${DEF}"
echo
echo -e "${BLU}  Complete setup at the URL above.${DEF}"
echo
[ -z "$AW_NOTE" ] || echo -e "${RED}${AW_NOTE}${DEF}\n"
echo -e "${GRN}========================================================================${DEF}"
echo

cat > /root/README.txt << EOF
Appwrite - Backend as a Service
================================

Access: ${ACCESS_URL}
${AW_NOTE}

First-time setup:
  Open the URL above and create your admin account immediately -
  the first visitor to the console can register as administrator.

Manage Appwrite:
  cd /opt/appwrite
  docker compose ps              # Check status
  docker compose logs -f         # View logs
  docker compose restart         # Restart

Configuration: /opt/appwrite/.env
  Apply changes with: cd /opt/appwrite && docker compose up -d

Documentation: https://appwrite.io/docs

Installed: $(date)
EOF

echo -e "${BLU}README: /root/README.txt${DEF}"
echo

rm -f /etc/profile.d/install.sh
