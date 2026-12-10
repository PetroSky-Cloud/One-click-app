init/ - Cloud-Init Bootstrap Scripts (WHMCS)
============================================

Two-stage installation for ModulesGarden Proxmox VE VPS & Cloud module.
These scripts are pasted into WHMCS App Template "User Data" field.

HOW IT WORKS
------------
Stage 1 - VM Boot (cloud-init):
  1. Installs wget, curl, net-tools
  2. Downloads the installer to /root/<app>-install.sh and writes a small
     first-login trigger to /etc/profile.d/install.sh
  3. Sets hostname from {$service.domain}
  4. Sets root password from {$config.password} or {$service.password}
  5. Creates non-root user from {$config.ciuser} (optional)

Stage 2 - First SSH Login:
  1. /etc/profile.d/install.sh starts the installer (interactive root logins only;
     it downloads the installer again if the download at boot failed)
  2. User sees welcome banner, answers prompts (domain, email, etc.)
  3. Application installs with user's input
  4. On success the installer removes the trigger; after a failure the next
     root login starts it again

WHY TWO-STAGE?
--------------
- Some apps need user input (domain for TLS, admin credentials)
- Cloud-init runs non-interactively at boot
- Two-stage lets user provide input on first SSH login
- Lightweight boot stage = fast VM provisioning

AVAILABLE WHMCS VARIABLES
-------------------------
Service:
  {$service.password}     Service password
  {$service.domain}       Service domain
  {$service.dedicatedip}  Dedicated IP
  {$service.id}           Service ID

Config (App Template fields):
  {$config.password}      Cloud-init password field
  {$config.ciuser}        Cloud-init username field
  {$config.FIELDNAME}     Custom App Template fields

Client:
  {$client.email}         Client email
  {$client.firstname}     Client first name
  {$client.companyname}   Client company

HOW THE FILES ARE MADE
----------------------
init/<app>.sh for every standard app is GENERATED. Do not edit these files:
  - template:  init/_standard.sh.in
  - app table: tools/gen-init.sh  (app | display name | extra packages)
  - optional per-app block: init/_extra-<app>.sh.in
  - regenerate: bash tools/gen-init.sh   (tests/static.sh fails when files and generator differ)
Hand-written: init/hermes-agent.sh, init/setpassword.sh.

SCRIPT STRUCTURE
----------------
#!/bin/bash

apt-get update
apt-get install -y wget bash curl net-tools

(download of the installer to /root/<app>-install.sh, first-login trigger)

IFS= read -r SERVICE_PASSWORD <<'OCA_VALUE_END'
{$service.password}
OCA_VALUE_END
(same for SERVICE_DOMAIN, CONFIG_PASSWORD, CONFIG_USER)

{literal}
set -euo pipefail
... bash code that uses "$SERVICE_PASSWORD" etc. ...
{/literal}

CRITICAL RULES
--------------
1. A WHMCS value is NEVER written inside a quoted shell string ("{$service.password}").
   A password with $ ` " or \ is then changed or executed by the shell.
   Read every value through a quoted here-document, on a line of its own, as shown above.
2. Values are read BEFORE the {literal} block.
3. All bash code with braces goes inside {literal}...{/literal}.
   Outside of it, write no "{" directly followed by a letter or "$" (Smarty reads it as a tag).
4. {/literal} MUST have a trailing newline (blank line after).
5. Placeholder checks use "{config.password}" WITHOUT $ in the comparison.
6. No ${VAR:-default} syntax outside {literal} (Smarty parses it).
7. The first-login trigger must run the installer as a separate process
   (bash /root/<app>-install.sh), never source it.

COMMON MISTAKES
---------------
WRONG: PASSWORD="{$service.password}"
RIGHT: IFS= read -r PASSWORD <<'OCA_VALUE_END'   (value on the next line, then OCA_VALUE_END)

WRONG: [ "$VAR" != "{$config.password}" ]
RIGHT: [ "$VAR" != "{config.password}" ]  (no $ in string)

WRONG: VAR="${X:-default}"
RIGHT: VAR="$X"; [ -z "$VAR" ] && VAR="default"

TESTING
-------
Before committing a template change:
  bash tests/static.sh
  SMARTY_CLASS=/path/to/smarty/libs/Smarty.class.php bash tests/render-init.sh
render-init.sh renders every template with real Smarty, the way the WHMCS module does,
and runs the result in a container with passwords full of special characters.

After VM deployment:
  cat /var/log/cloud-init-output.log       # See script output
  cat /var/lib/cloud/instance/user-data.txt # See processed script
  cloud-init status --long                  # Check status
