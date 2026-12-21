#!/bin/bash
# Static checks for every script in the repo. Exit 0 = pass.
# Run from anywhere: bash tests/static.sh
cd "$(dirname "$0")/.." || exit 1
fail=0
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

note() { echo "FAIL: $*"; fail=1; }

# 1. Syntax. Init templates are Smarty templates: drop the {literal} markers first.
for f in *.sh; do
    bash -n "$f" 2>"$tmp/err" || note "syntax $f: $(head -1 "$tmp/err")"
done
for f in init/*.sh; do
    sed -e '/^{literal}$/d' -e '/^{\/literal}$/d' "$f" > "$tmp/$(basename "$f")"
    bash -n "$tmp/$(basename "$f")" 2>"$tmp/err" || note "syntax $f: $(head -1 "$tmp/err")"
done

# 2. shellcheck, error level only.
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S error -s bash *.sh "$tmp"/*.sh > "$tmp/sc" 2>&1 || { cat "$tmp/sc"; note "shellcheck reported errors"; }
else
    echo "NOTE: shellcheck not installed, skipped"
fi

# 3. Assertions added with each fix (one line per fix).

# Every installer carries the common block, identical to lib/common.sh (hermes-agent.sh has its own framework; flowise.sh and minio.sh are retired and install nothing).
for f in *.sh; do
    case "$f" in caddy.sh|docker.sh|hermes-agent.sh|flowise.sh|minio.sh) continue ;; esac
    grep -q '^OCA_APP=' "$f" || note "$f: OCA_APP not set"
    grep -q '^OCA_APP_DIR=' "$f" || note "$f: OCA_APP_DIR not set"
    sed -n '/^# >>> oca-common/,/^# <<< oca-common/p' "$f" | cmp -s - lib/common.sh || note "$f: common block differs from lib/common.sh (run tools/sync-common.sh)"
    grep -q '^oca_done$' "$f" || note "$f: does not end the installation with oca_done"
    grep -q '^OCA_APP_DIR=..*' "$f" || note "$f: OCA_APP_DIR is empty (an install made before the guard existed would not be recognised)"
    grep -q 'One-click-app/main/caddy.sh' "$f" && note "$f: sets up Caddy without oca_caddy"
    grep -n -E '=\$\(oca_secret |\$\(oca_secret ' "$f" | grep -v '^[0-9]*:    value=\|oca_value=' | grep -q . && note "$f: uses oca_secret without the empty check (use oca_secret_var)"
    grep -q -E 'systemctl (re)?start [a-z0-9.-]+ \|\| oca_fail' "$f" && note "$f: checks a service start by exit code only (use oca_service_start)"
    grep -q 'One-click-app/main/docker.sh' "$f" && note "$f: installs Docker without oca_install_docker"
    grep -n 'profile\.d/install\.sh' "$f" | grep -v 'OCA_TRIGGER=' | grep -q . && note "$f: touches the first-login trigger directly"
done

# Init templates: no WHMCS value inside a double-quoted shell string; generated files match the generator.
grep -l '="{\$' init/*.sh 2>/dev/null | while read -r f; do echo "FAIL: $f: WHMCS value inside a double-quoted string"; done | grep . && fail=1
cp -r init "$tmp/init-before" && bash tools/gen-init.sh && diff -rq init "$tmp/init-before" > "$tmp/gen" 2>&1 \
    || { cat "$tmp/gen"; cp "$tmp"/init-before/*.sh init/; note "init/*.sh differ from the generator output (run tools/gen-init.sh and commit)"; }
[ -e init/stirling-pdf-test.sh ] && note "init/stirling-pdf-test.sh is back (old-style test template)"
# The root password arrives as a hash only, and every template carries the same run-once block.
grep -l '{\$service\.password}\|{\$config\.password}' init/*.sh init/*.in 2>/dev/null | while read -r f; do echo "FAIL: $f: takes a plain password value (since module 4.5.0 the service password renders empty: VM without root password)"; done | grep . && fail=1
for f in init/*.sh; do
    sed -n '/^# >>> oca-run-once/,/^# <<< oca-run-once/p' "$f" | cmp -s - init/_run-once.sh.in || note "$f: run-once block differs from init/_run-once.sh.in"
    grep 'chpasswd' "$f" | grep -v 'chpasswd -e' | grep -q . && note "$f: chpasswd without -e (the password arrives as a hash)"
    grep -q '^    echo "\$ONECLICK_CARDS" > "\$ONECLICK_DONE"$' "$f" || note "$f: the VM is not marked as done after the root password is set"
done

# Fixes that must not come back.
grep -q 'unzip -q jitsi.zip' jitsi.sh && note "jitsi.sh: unzip asks before overwriting on a second run (use -qo)"
grep -q 'create-profile.*|| true' penpot.sh && note "penpot.sh: a failed first-user creation is hidden"
grep -n 'apt-get' hermes-agent.sh | grep -v 'apt_wait\|^[0-9]*:#\|DPkg::Lock' | grep -q . && note "hermes-agent.sh: apt-get called without the lock wait (apt_wait)"
grep -q -- '--name "\${ADMIN_FULLNAME}"' gitea.sh && note "gitea.sh: --name together with --username (Gitea refuses the pair)"
grep -q 'setup_22' clawdbot.sh && note "clawdbot.sh: Node.js 22 (OpenClaw needs 24.16 or newer)"
grep -q '^RC_COMPOSE_FILES=.*compose.nats.yml' rocketchat.sh || note "rocketchat.sh: compose.nats.yml is not in the compose file set"
grep -q 'docker compose -f compose' rocketchat.sh && note "rocketchat.sh: a compose command with its own -f list (use COMPOSE_FILE from .env)"
grep -q 'upstream example secrets' supabase.sh || note "supabase.sh: the check for upstream example secrets is gone"
grep -q -i 'insecure installation\|HTTP only' nextcloud.sh && note "nextcloud.sh: offers an installation without a domain (its setup refuses an IP address)"
grep -q "'8081:3000'" typebot.sh && note "typebot.sh: viewer port published on all interfaces"
grep -qE '^ +--http-port .* --no-start=true( |$)' appwrite.sh || note "appwrite.sh: the Appwrite installer is not told to leave the start to us (--no-start needs =true)"
for v in OPENSSL_KEY_V1:AW_OPENSSL_KEY EXECUTOR_SECRET:AW_EXECUTOR_SECRET DB_PASS:AW_DB_PASS DB_ROOT_PASS:AW_DB_ROOT_PASS; do
    grep -qx "set_env _APP_${v%%:*} \"\${${v#*:}}\"" appwrite.sh || note "appwrite.sh: _APP_${v%%:*} is not replaced by a generated value"
done
grep -A1 -E '^if grep -qE .*your-secret-key.*rootsecretpassword.* \.env; then$' appwrite.sh | grep -q '^ *oca_fail ' || note "appwrite.sh: the check for example keys is gone"
grep -q -- '-v /vw-data/:/data/' README.txt && note "README.txt: Vaultwarden update command uses the data path of installs before 2026-01-28"
grep -q 'calcom/cal.com:latest' calcom.sh && note "calcom.sh: follows the latest tag (the vendor publishes no newer image: name the version)"
grep -q 'image: odoo:17' odoo.sh && note "odoo.sh: Odoo 17 (out of the vendor's support since 2026-09)"
for f in flowise.sh minio.sh; do
    grep -vE '^ *#' "$f" | grep -qE '(^|[;&|(]) *(docker|curl|wget|git|apt|apt-get|npm|bash|sh|systemctl) |oca_' && note "$f: a retired app installs something again"
done
# An install command piped into a filter loses its exit status: a failed install looks like success.
grep -n -E '(npm|pip3?|apt-get|oca_apt_get|pnpm) (-[a-zA-Z-]+ )*install[^#]*\|[[:space:]]*(grep|head|tail)' *.sh | grep . && note "an install command is piped into grep/head/tail (its failure is hidden)"

[ "$fail" -eq 0 ] && echo "static: PASS" || echo "static: FAIL"
exit "$fail"
