init/ - Cloud-Init Bootstrap Scripts (WHMCS)
============================================

Two-stage installation for ModulesGarden Proxmox VE VPS & Cloud module.
These scripts are pasted into WHMCS App Template "User Data" field.

HOW IT WORKS
------------
Stage 1 - VM Boot (cloud-init):
  0. Run-once block: on a VM that already ran the script, only the hostname
     is refreshed and the script ends (see PASSWORD AND LATER RUNS)
  1. Installs wget, curl, net-tools
  2. Downloads the installer to /root/<app>-install.sh and writes a small
     first-login trigger to /etc/profile.d/install.sh
  3. Sets hostname from {$service.domain}
  4. Sets root password from the service password, which arrives as a hash
     ({$cloudInitScript.passwordHash}, set with chpasswd -e)
  5. Creates non-root user from {$config.ciuser} (optional)

Stage 2 - First SSH Login:
  1. /etc/profile.d/install.sh starts the installer (interactive root logins only;
     it downloads the installer again if the download at boot failed)
  2. User sees welcome banner, answers prompts (domain, email, etc.)
  3. Application installs with user's input
  4. On success the installer removes the trigger; after a failure the next
     root login starts it again

PASSWORD AND LATER RUNS
-----------------------
- The module (4.5.0 and newer) no longer passes {$service.password} to these
  scripts: it renders EMPTY. The scripts take {$cloudInitScript.passwordHash}
  instead, so no readable password is left in the VM's cloud-init data.
  {$config.password} is not used any more. Tested with module 4.4.2 and 4.5.0.
- cloud-init starts the script again whenever the module rewrites the user
  data (package, hostname or password change). The run-once block at the top
  of every script makes the full run happen once per VM; a later run only
  refreshes the hostname and leaves the password, the packages and the
  installer alone.
- "This VM" = the marker file /var/lib/petrosky-oneclick.done, which holds the
  VM's network card address. A VM cloned from an image that once ran a script
  has another card and gets its own first run. A VM built with the script
  text of before this block (no marker) is recognised when the password that
  text set is the service password.
- The marker is written once the root password is set. A first run that was
  cut off before that, or that had no password, is repeated in full.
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

HOW THE FILES ARE MADE
----------------------
init/<app>.sh for every standard app is GENERATED. Do not edit these files:
  - template:  init/_standard.sh.in
  - app table: tools/gen-init.sh  (app | display name | extra packages)
  - optional per-app block: init/_extra-<app>.sh.in
  - run-once block: init/_run-once.sh.in (inserted at the top of every script)
  - regenerate: bash tools/gen-init.sh   (tests/static.sh fails when files and generator differ)
Hand-written: init/hermes-agent.sh, init/setpassword.sh. They carry a copy of the
run-once block; tests/static.sh fails when a copy differs from init/_run-once.sh.in.

SCRIPT STRUCTURE
----------------
#!/bin/bash

(run-once block from init/_run-once.sh.in: reads ONECLICK_HASH and ONECLICK_DOMAIN,
 ends the script on a VM that already ran it)

apt-get update
apt-get install -y wget bash curl net-tools

(download of the installer to /root/<app>-install.sh, first-login trigger)

IFS= read -r CONFIG_USER <<'OCA_VALUE_END'
{$config.ciuser}
OCA_VALUE_END

{literal}
set -euo pipefail
... bash code that uses "$ONECLICK_HASH", "$SERVICE_DOMAIN", "$CONFIG_USER" ...
... chpasswd -e, then the marker: echo "$ONECLICK_CARDS" > "$ONECLICK_DONE" ...
{/literal}

CRITICAL RULES
--------------
1. A WHMCS value is NEVER written inside a quoted shell string ("{$service.domain}").
   A value with $ ` " ' or \ is then changed or executed by the shell.
   Read every value through a quoted here-document, on a line of its own, as shown above.
2. Values are read BEFORE the {literal} block.
3. All bash code with braces goes inside {literal}...{/literal}.
   Outside of it, write no "{" directly followed by a letter or "$" (Smarty reads it as a tag).
4. {/literal} MUST have a trailing newline (blank line after).
5. Placeholder checks use "{config.ciuser}" WITHOUT $ in the comparison.
6. No ${VAR:-default} syntax outside {literal} (Smarty parses it).
7. The first-login trigger must run the installer as a separate process
   (bash /root/<app>-install.sh), never source it.
8. Never use {$service.password} or {$config.password}: on module 4.5.0 the
   service password renders empty and the VM comes up without a root password.
   The password is the hash in ONECLICK_HASH, set with chpasswd -e.
9. The run-once block stands outside {literal}: no braces in it. Change it in
   init/_run-once.sh.in only, then regenerate and copy it into the two
   hand-written files.

COMMON MISTAKES
---------------
WRONG: DOMAIN="{$service.domain}"
RIGHT: IFS= read -r DOMAIN <<'OCA_VALUE_END'   (value on the next line, then OCA_VALUE_END)

WRONG: [ "$VAR" != "{$config.ciuser}" ]
RIGHT: [ "$VAR" != "{config.ciuser}" ]  (no $ in string)

WRONG: VAR="${X:-default}"
RIGHT: VAR="$X"; [ -z "$VAR" ] && VAR="default"

TESTING
-------
Before committing a template change:
  bash tests/static.sh
  SMARTY_CLASS=/path/to/smarty/libs/Smarty.class.php bash tests/render-init.sh
render-init.sh renders every template with real Smarty, the way the WHMCS module does,
and runs the result in a container with passwords full of special characters. It also
runs each script a second time, on a cloned image and on a VM built with the earlier text.

After VM deployment:
  cat /var/log/cloud-init-output.log       # See script output
  cat /var/lib/cloud/instance/user-data.txt # See processed script
  cloud-init status --long                  # Check status
