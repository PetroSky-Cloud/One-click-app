#!/bin/bash
# Retired apps (flowise.sh, minio.sh): install nothing, never touch or endanger an existing installation,
# survive being loaded by a login shell. Runs itself in a container without network.
if [ "${1:-}" != --inside ]; then
    cd "$(dirname "$0")/.." || exit 1
    exec docker run --rm --network none -v "$PWD:/src:ro" ubuntu:24.04 bash /src/tests/retired-test.sh --inside
fi
pass=0; bad=0; T=/etc/profile.d/install.sh
ok() { if eval "$2"; then pass=$((pass+1)); else bad=$((bad+1)); echo "FAIL $app $case: $1"; fi; }
login() { cp "/src/$app.sh" $T; printf 'echo ALIVE-$((40+2))\nexit\n' > /tmp/in; script -qec "bash --login -i" /dev/null < /tmp/in 2>&1 | tr -d '\r' > /tmp/out; }
clean() { case="$1"; rm -rf /root/README.txt /opt/flowise /opt/minio /var/lib/oca; }
for app in flowise minio; do
    clean new-server; login
    ok "notice shown" 'grep -q "no longer available" /tmp/out'; ok "notice in README" 'grep -q "no longer available" /root/README.txt'
    ok "trigger removed" '[ ! -e $T ]'; ok "shell alive" 'grep -q ALIVE-42 /tmp/out'
    case=second-run; bash "/src/$app.sh" > /tmp/out 2>&1; ok "exit 0" '[ $? = 0 ]'; ok "does not claim it is installed" '! grep -q "already" /tmp/out'
    clean existing-install; mkdir -p "/opt/$app/data"; echo keep > "/opt/$app/data/f"; echo "admin password: x" > /root/README.txt; login
    ok "data untouched" '[ "$(cat /opt/$app/data/f)" = keep ]'; ok "README untouched" 'grep -qx "admin password: x" /root/README.txt'
    ok "never advises removal" '! grep -qiE "remove the existing|together with its data|install again from scratch" /tmp/out'; ok "says it cannot be installed again" 'grep -q "cannot be installed again" /tmp/out'
    clean other-app; echo "other app password: y" > /root/README.txt; login; ok "other README untouched" 'grep -qx "other app password: y" /root/README.txt'
    clean not-interactive; cp "/src/$app.sh" $T; bash -lc true > /tmp/out 2>&1; ok "a non-interactive login leaves the trigger" '[ -e $T ]'; rm -f $T
done
echo "retired: $pass passed, $bad failed"; [ "$bad" = 0 ]
