init/ - Cloud-Init Bootstrap Scripts (WHMCS)
============================================

Two-stage installation for ModulesGarden Proxmox VE VPS & Cloud module.
These scripts are pasted into WHMCS App Template "User Data" field.

HOW IT WORKS
------------
Stage 1 - VM Boot (cloud-init):
  1. Installs wget, curl, net-tools
  2. Downloads interactive script to /etc/profile.d/install.sh
  3. Sets hostname from {$service.domain}
  4. Sets root password from the service password, passed as a hash
     ({$cloudInitScript.passwordHash}, set with chpasswd -e)
  5. Creates non-root user from {$config.ciuser} (optional)

Stage 2 - First SSH Login:
  1. /etc/profile.d/install.sh runs automatically
  2. User sees welcome banner, answers prompts (domain, email, etc.)
  3. Application installs with user's input
  4. Script self-removes: rm -f /etc/profile.d/install.sh

PASSWORD AND LATER RUNS
-----------------------
- The module (4.5.0 and newer) no longer passes {$service.password} to these
  scripts: it renders EMPTY. The scripts take {$cloudInitScript.passwordHash}
  instead, so no readable password is left in the VM's cloud-init data.
  {$config.password} is not used any more. Tested with module 4.4.2 and 4.5.0.
- cloud-init starts the script again whenever the module rewrites the user
  data (package, hostname or password change). The guard at the top of every
  script makes the full run happen once per VM; a later run only refreshes
  the hostname and leaves the password, the packages and the installer alone.
- "This VM" = the marker file /var/lib/petrosky-oneclick.done, which holds the
  VM's network card address. A VM cloned from an image that once ran a script
  has another card and gets its own first run. A VM built with the previous
  script text (no marker) is recognised when the password that text set is
  the service password.
- A later password change reaches the VM through the guest agent, not
  through this script.

WHY TWO-STAGE?
--------------
- Some apps need user input (domain for TLS, admin credentials)
- Cloud-init runs non-interactively at boot
- Two-stage lets user provide input on first SSH login
- Lightweight boot stage = fast VM provisioning

AVAILABLE WHMCS VARIABLES
-------------------------
Service:
  {$service.password}     EMPTY since module 4.5.0 - do not use
  {$cloudInitScript.passwordHash}
                          Service password as a SHA-256 crypt hash
  {$service.domain}       Service domain
  {$service.dedicatedip}  Dedicated IP
  {$service.id}           Service ID

Config (App Template fields):
  {$config.password}      Cloud-init password field (not used by these scripts)
  {$config.ciuser}        Cloud-init username field
  {$config.FIELDNAME}     Custom App Template fields

Client:
  {$client.email}         Client email
  {$client.firstname}     Client first name
  {$client.companyname}   Client company

SCRIPT STRUCTURE
----------------
#!/bin/bash
# (line 2 onwards: the run-once guard, see any script in this folder)

apt-get update
apt-get install -y wget bash curl net-tools

wget -O /etc/profile.d/install.sh -q https://github.com/.../app.sh

SERVICE_PASSWORD='{$cloudInitScript.passwordHash}'
SERVICE_DOMAIN="{$service.domain}"
CONFIG_PASSWORD=""
CONFIG_USER="{$config.ciuser}"

{literal}
set -euo pipefail

echo "[$(date)] Installation Started"

# Set hostname
if [ -n "$SERVICE_DOMAIN" ] && [ "$SERVICE_DOMAIN" != "{service.domain}" ]; then
    hostnamectl set-hostname "$SERVICE_DOMAIN"
fi

# Password validation - check WITHOUT $ (Smarty strips it when undefined)
PASSWORD_TO_USE=""
if [ -n "$CONFIG_PASSWORD" ] && [ "$CONFIG_PASSWORD" != "{config.password}" ]; then
    PASSWORD_TO_USE="$CONFIG_PASSWORD"
elif [ -n "$SERVICE_PASSWORD" ] && [ "$SERVICE_PASSWORD" != "{service.password}" ]; then
    PASSWORD_TO_USE="$SERVICE_PASSWORD"
fi

if [ -n "$PASSWORD_TO_USE" ]; then
    echo "root:$PASSWORD_TO_USE" | chpasswd -e > /dev/null 2>&1
fi
# the VM counts as done once the root password is set
[ -z "$PASSWORD_TO_USE" ] || echo "$ONECLICK_CARDS" > "$ONECLICK_DONE"

# Create non-root user (optional)
if [ -n "$CONFIG_USER" ] && [ "$CONFIG_USER" != "{config.ciuser}" ] && [ "$CONFIG_USER" != "root" ]; then
    useradd -m -s /bin/bash "$CONFIG_USER" 2>/dev/null || true
    echo "$CONFIG_USER:$PASSWORD_TO_USE" | chpasswd -e > /dev/null 2>&1
    usermod -aG sudo "$CONFIG_USER"
fi
{/literal}

CRITICAL RULES
--------------
1. Variables use DOUBLE QUOTES: "{$service.domain}" not '{$service.domain}'.
   One exception: the password hash contains $ signs, so it is set in SINGLE
   quotes: SERVICE_PASSWORD='{$cloudInitScript.passwordHash}'
2. Variables declared BEFORE {literal} block
3. All bash code with braces inside {literal}...{/literal}
4. {/literal} MUST have trailing newline (blank line after)
5. Password check uses "{config.password}" WITHOUT $ in comparison
6. No ${VAR:-default} syntax (Smarty parses colons incorrectly)
7. No braces in the guard lines above {literal} (Smarty reads braces)
8. Never put {$service.password} back: on module 4.5.0 the VM would come up
   without a root password

COMMON MISTAKES
---------------
WRONG: {literal}DOMAIN="{$service.domain}"{/literal}
RIGHT: DOMAIN="{$service.domain}" then {literal}...{/literal}

WRONG: [ "$VAR" != "{$config.password}" ]
RIGHT: [ "$VAR" != "{config.password}" ]  (no $ in string)

WRONG: VAR="${X:-default}"
RIGHT: VAR="$X"; [ -z "$VAR" ] && VAR="default"

TESTING
-------
After VM deployment:
  cat /var/log/cloud-init-output.log       # See script output
  cat /var/lib/cloud/instance/user-data.txt # See processed script
  cloud-init status --long                  # Check status
