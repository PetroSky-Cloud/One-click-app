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

# Every installer carries the common block, identical to lib/common.sh (hermes-agent.sh has its own framework).
for f in *.sh; do
    case "$f" in caddy.sh|docker.sh|hermes-agent.sh) continue ;; esac
    grep -q '^OCA_APP=' "$f" || note "$f: OCA_APP not set"
    grep -q '^OCA_APP_DIR=' "$f" || note "$f: OCA_APP_DIR not set"
    sed -n '/^# >>> oca-common/,/^# <<< oca-common/p' "$f" | cmp -s - lib/common.sh || note "$f: common block differs from lib/common.sh (run tools/sync-common.sh)"
    grep -q '^oca_done$' "$f" || note "$f: does not end the installation with oca_done"
    grep -q 'One-click-app/main/docker.sh' "$f" && note "$f: installs Docker without oca_install_docker"
    grep -n 'profile\.d/install\.sh' "$f" | grep -v 'OCA_TRIGGER=' | grep -q . && note "$f: touches the first-login trigger directly"
done

# Init templates: no WHMCS value inside a double-quoted shell string; generated files match the generator.
grep -l '="{\$' init/*.sh 2>/dev/null | while read -r f; do echo "FAIL: $f: WHMCS value inside a double-quoted string"; done | grep . && fail=1
cp -r init "$tmp/init-before" && bash tools/gen-init.sh && diff -rq init "$tmp/init-before" > "$tmp/gen" 2>&1 \
    || { cat "$tmp/gen"; cp "$tmp"/init-before/*.sh init/; note "init/*.sh differ from the generator output (run tools/gen-init.sh and commit)"; }
[ -e init/stirling-pdf-test.sh ] && note "init/stirling-pdf-test.sh is back (old-style test template)"

[ "$fail" -eq 0 ] && echo "static: PASS" || echo "static: FAIL"
exit "$fail"
