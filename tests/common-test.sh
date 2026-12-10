#!/bin/bash
# Tests for the common block (lib/common.sh) and docker.sh.
# Runs itself inside a throwaway ubuntu:24.04 container: bash tests/common-test.sh
if [ "${1:-}" != "--inside" ]; then
    cd "$(dirname "$0")/.." || exit 1
    exec docker run --rm -v "$PWD:/repo:ro" ubuntu:24.04 bash /repo/tests/common-test.sh --inside
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq git curl python3 sudo procps >/dev/null 2>&1 \
    || { echo "FAIL: could not install test tools in the container"; exit 1; }

T=/tmp/t; mkdir -p "$T/bin" "$T/src"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && echo "     $2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

# A fake installer: the common block plus a body given by the test.
make_fake() {
    {
        echo '#!/bin/bash'
        echo 'OCA_APP=fake'
        echo 'OCA_APP_DIR=/opt/fake'
        cat /repo/lib/common.sh 2>/dev/null
        cat
    } > "$T/fake.sh"
}
reset_state() { rm -rf /var/lib/oca /opt/fake /run/oca-fake.pid "$T/canary" "$T/docker-ok"; echo '# trigger' > /etc/profile.d/install.sh; }

# Stubs: public-IP lookups answer what the test sets; everything else is the real curl.
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
for a in "$@"; do
    case "$a" in ifconfig.me|icanhazip.com) printf '%s' "${STUB_IP_REPLY:-}"; exit 0 ;; esac
done
exec /usr/bin/curl "$@"
EOF
cat > "$T/bin/hostname" <<'EOF'
#!/bin/bash
[ "${1:-}" = "-I" ] && { echo "203.0.113.7 172.17.0.1"; exit 0; }
exec /usr/bin/hostname "$@"
EOF
cat > "$T/bin/docker" <<'EOF'
#!/bin/bash
[ -f /tmp/t/docker-ok ] && exit 0
exit 1
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
export OCA_BASE_URL="file://$T/src"

[ -f /repo/lib/common.sh ] || bad "lib/common.sh exists"

# 1. Sourced from a login shell by an old template: a failing installer must not end the shell.
reset_state
make_fake <<'EOF'
oca_fail "boom"
EOF
out=$(script -qec "bash -ic 'source $T/fake.sh; echo ALIVE'" /dev/null < /dev/null 2>&1)
check "1 sourced installer that fails leaves the login shell alive" '[[ "$out" == *boom* && "$out" == *ALIVE* ]]' "$out"

# 1b. Sourced by a non-interactive shell: nothing runs.
reset_state
make_fake <<'EOF'
touch /tmp/t/canary
EOF
bash -c "source $T/fake.sh; true"
check "1b sourced by a non-interactive shell runs nothing" '[ ! -e "$T/canary" ]'

# 1c. Piped into bash (curl | bash): runs normally.
reset_state
bash < "$T/fake.sh"
check "1c piped into bash runs the installer" '[ -e "$T/canary" ]'

# 2. A second run while the first is still working exits 0 and says so.
reset_state
make_fake <<'EOF'
sleep 4
EOF
bash "$T/fake.sh" & first=$!
sleep 1
out=$(bash "$T/fake.sh" 2>&1); rc=$?
wait "$first"
check "2 second run during the first exits 0 with a message" '[ "$rc" -eq 0 ] && [[ "$out" == *"already running"* ]]' "rc=$rc out=$out"
bash "$T/fake.sh"; rc=$?
check "2b after the first run ended the installer can run again" '[ "$rc" -eq 0 ]' "rc=$rc"

# 3. A secret keeps its value across runs.
reset_state
make_fake <<'EOF'
oca_secret DB cat /proc/sys/kernel/random/uuid
EOF
a=$(bash "$T/fake.sh"); b=$(bash "$T/fake.sh")
check "3 oca_secret returns the same value on a second run" '[ -n "$a" ] && [ "$a" = "$b" ]' "a=$a b=$b"
check "3b secrets file is private" '[ "$(stat -c %a /var/lib/oca/fake.secrets)" = 600 ]'

# 4. An install made before this change (app directory, no state): nothing is touched.
reset_state; mkdir -p /opt/fake
make_fake <<'EOF'
touch /tmp/t/canary
EOF
out=$(bash "$T/fake.sh" 2>&1); rc=$?
check "4 legacy install is left alone" '[ "$rc" -eq 0 ] && [ ! -e "$T/canary" ] && [[ "$out" == *"already installed"* ]]' "rc=$rc out=$out"
check "4b legacy install: trigger removed" '[ ! -e /etc/profile.d/install.sh ]'

# 4c. A first run that failed after creating the app directory can be retried.
reset_state
make_fake <<'EOF'
mkdir -p /opt/fake
[ -e /tmp/t/retry ] || { touch /tmp/t/retry; oca_fail "first try fails"; }
touch /tmp/t/canary
EOF
rm -f "$T/retry"; bash "$T/fake.sh" >/dev/null 2>&1; bash "$T/fake.sh" >/dev/null 2>&1
check "4c failed first run is retried on the next run" '[ -e "$T/canary" ]'

# 5. Public IP: a non-address answer is rejected, the local address is used.
reset_state
make_fake <<'EOF'
oca_public_ip
EOF
out=$(STUB_IP_REPLY='<html>error</html>' bash "$T/fake.sh")
check "5 oca_public_ip falls back to the local address" '[ "$out" = 203.0.113.7 ]' "out=$out"
out=$(STUB_IP_REPLY='198.51.100.9' bash "$T/fake.sh")
check "5b oca_public_ip uses a valid answer" '[ "$out" = 198.51.100.9 ]' "out=$out"

# 6. Docker install failure stops the installer and keeps the trigger.
reset_state
echo 'echo "docker.sh stub: failing"; exit 1' > "$T/src/docker.sh"
make_fake <<'EOF'
oca_install_docker
touch /tmp/t/canary
EOF
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?
check "6 failed Docker install: exit 1, body stops, trigger kept" '[ "$rc" -eq 1 ] && [ ! -e "$T/canary" ] && [ -e /etc/profile.d/install.sh ]' "rc=$rc"
reset_state
echo 'touch /tmp/t/docker-ok' > "$T/src/docker.sh"
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?
check "6b working Docker install continues" '[ "$rc" -eq 0 ] && [ -e "$T/canary" ]' "rc=$rc"

# 7. oca_done: marker, trigger removed, a later run does nothing.
reset_state
make_fake <<'EOF'
echo run >> /tmp/t/canary
oca_done
EOF
bash "$T/fake.sh" >/dev/null 2>&1
check "7 oca_done writes the marker and removes the trigger" '[ -s /var/lib/oca/fake.installed ] && [ ! -e /etc/profile.d/install.sh ]'
out=$(bash "$T/fake.sh" 2>&1)
check "7b finished install is not run again" '[ "$(wc -l < "$T/canary")" -eq 1 ] && [[ "$out" == *"already installed"* ]]' "$out"

# 8. oca_set_env replaces an existing key and appends a missing one, any characters in the value.
reset_state
printf 'A=1\nB=old\n' > "$T/env"
make_fake <<'EOF'
oca_set_env /tmp/t/env B 'x/y+z&|\n=='
oca_set_env /tmp/t/env C new
EOF
bash "$T/fake.sh"
check "8 oca_set_env replaces and appends" '[ "$(cat "$T/env")" = "$(printf "A=1\nB=x/y+z&|\\\\n==\nC=new")" ]' "$(cat "$T/env")"

# 9. oca_git_at checks out exactly the given tag or commit.
reset_state
git init -q "$T/up" && git -C "$T/up" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one \
    && git -C "$T/up" tag v1 && git -C "$T/up" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two
git -C "$T/up" config uploadpack.allowAnySHA1InWant true
sha1=$(git -C "$T/up" rev-parse v1); sha2=$(git -C "$T/up" rev-parse HEAD)
make_fake <<EOF
oca_git_at "file://$T/up" v1 /tmp/t/co-tag && oca_git_at "file://$T/up" $sha2 /tmp/t/co-sha
EOF
bash "$T/fake.sh" >/dev/null 2>&1
check "9 oca_git_at fetches a tag and a commit" '[ "$(git -C "$T/co-tag" rev-parse HEAD 2>/dev/null)" = "$sha1" ] && [ "$(git -C "$T/co-sha" rev-parse HEAD 2>/dev/null)" = "$sha2" ]'

# 13. A secret that cannot be generated stops the installation instead of leaving an empty password.
reset_state
make_fake <<'EOF'
oca_secret_var GOOD echo abc
echo "good=$GOOD"
oca_secret_var BAD false
touch /tmp/t/canary
EOF
out=$(bash "$T/fake.sh" 2>&1); rc=$?
check "13 oca_secret_var sets the variable and stops on an empty secret" '[ "$rc" -eq 1 ] && [[ "$out" == *"good=abc"* ]] && [[ "$out" == *"Could not generate"* ]] && [ ! -e "$T/canary" ]' "rc=$rc out=$out"

# 14. Piped into bash on a terminal (curl ... | bash): questions are answered from the terminal, not with script lines.
reset_state
make_fake <<'EOF'
printf 'Question: '
read ANSWER
echo "got=[$ANSWER]"
EOF
out=$(printf 'typed\n' | script -qec "cat $T/fake.sh | bash" /dev/null 2>&1)
check "14 piped into bash, prompts read the terminal" '[[ "$out" == *"got=[typed]"* ]]' "$(echo "$out" | tr -d '\r' | tail -n 2)"

# 15. The reinstall hint mentions the data volumes (they hold the old passwords).
reset_state
make_fake <<'EOF'
oca_done
EOF
bash "$T/fake.sh" >/dev/null 2>&1; out=$(bash "$T/fake.sh" 2>&1)
check "15 reinstall hint names the Docker volumes" '[[ "$out" == *"olumes"* ]]' "$out"

# 16. The TLS proxy must be running after its setup, otherwise the installation stops.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
case "$*" in *is-active*) [ -f /tmp/t/unit-ok ] && exit 0; exit 3 ;; esac
exit 0
EOF
chmod +x "$T/bin/systemctl"
echo 'exit 0' > "$T/src/caddy.sh"
make_fake <<'EOF'
oca_caddy example.org 3000 false
touch /tmp/t/canary
EOF
reset_state; rm -f "$T/unit-ok"
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?
check "16 oca_caddy stops when Caddy is not running" '[ "$rc" -eq 1 ] && [ ! -e "$T/canary" ]' "rc=$rc"
reset_state; touch "$T/unit-ok"
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?
check "16b oca_caddy continues when Caddy runs" '[ "$rc" -eq 0 ] && [ -e "$T/canary" ]' "rc=$rc"

# 17. A service that is not running shortly after its start stops the installation.
make_fake <<'EOF'
sleep() { :; }
oca_service_start demo.service
touch /tmp/t/canary
EOF
reset_state; rm -f "$T/unit-ok"
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?
check "17 oca_service_start stops when the service died" '[ "$rc" -eq 1 ] && [ ! -e "$T/canary" ]' "rc=$rc"
reset_state; touch "$T/unit-ok"
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?
check "17b oca_service_start continues when the service runs" '[ "$rc" -eq 0 ] && [ -e "$T/canary" ]' "rc=$rc"
rm -f "$T/bin/systemctl"

# 18. hermes-agent.sh (own framework, no common block): a second run while the first is working stops at once.
printf '#!/bin/bash\nsleep 6\nexit 1\n' > "$T/bin/apt-get"; chmod +x "$T/bin/apt-get"
rm -f /run/oca-hermes-agent.pid
bash /repo/hermes-agent.sh > /dev/null 2>&1 & first=$!
sleep 2
out=$(bash /repo/hermes-agent.sh 2>&1); rc=$?
wait "$first"
check "18 hermes: second run during the first stops with a message" '[ "$rc" -ne 0 ] && [[ "$out" == *"already running"* ]]' "rc=$rc out=$(echo "$out" | tail -n 2)"
rm -f "$T/bin/apt-get" /var/log/hermes-install.log

# Hold one of apt's locks for a while, the way the automatic updates do right after first boot.
hold_lock() { python3 -c "import fcntl,sys,time; f=open(sys.argv[1],'w'); fcntl.lockf(f,fcntl.LOCK_EX); time.sleep(int(sys.argv[2]))" "$1" "$2" & sleep 1; }

# 10. Package installs wait for a busy apt lock instead of failing.
reset_state
make_fake <<'EOF'
oca_apt_get update -qq
EOF
hold_lock /var/lib/apt/lists/lock 20; t0=$(date +%s)
bash "$T/fake.sh" >/dev/null 2>&1; rc=$?; took=$(( $(date +%s) - t0 ))
check "10 oca_apt_get waits for the package-list lock" '[ "$rc" -eq 0 ] && [ "$took" -ge 15 ]' "rc=$rc took=${took}s"
wait
reset_state
make_fake <<'EOF'
oca_apt_get -qqq -y install zip > /dev/null 2>&1
EOF
hold_lock /var/lib/dpkg/lock-frontend 20; t0=$(date +%s)
bash "$T/fake.sh"; rc=$?; took=$(( $(date +%s) - t0 ))
check "10b oca_apt_get waits for the dpkg lock" '[ "$rc" -eq 0 ] && [ "$took" -ge 15 ] && command -v zip >/dev/null' "rc=$rc took=${took}s"
wait
reset_state
make_fake <<'EOF'
oca_apt_get -y install no-such-package-oca > /dev/null 2>&1
echo "rc=$?"
EOF
t0=$(date +%s); out=$(bash "$T/fake.sh" 2>&1); took=$(( $(date +%s) - t0 ))
check "10c oca_apt_get reports a real failure at once" '[[ "$out" == *rc=100* ]] && [ "$took" -lt 30 ]' "out=$out took=${took}s"

# 11. docker.sh reports a failed install (the Docker repository cannot be reached).
REALPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
echo "127.0.0.1 download.docker.com" >> /etc/hosts
out=$(PATH=$REALPATH bash /repo/docker.sh 2>&1); rc=$?
check "11 docker.sh exits non-zero and says so when Docker cannot be installed" '[ "$rc" -ne 0 ] && [[ "$out" == *"could not be installed"* ]]' "rc=$rc out=$(echo "$out" | tail -2)"
sed -i '/download.docker.com/d' /etc/hosts 2>/dev/null || { grep -v download.docker.com /etc/hosts > "$T/hosts"; cat "$T/hosts" > /etc/hosts; }

# 12. docker.sh waits for a busy dpkg lock and ends with a working "docker compose".
hold_lock /var/lib/dpkg/lock-frontend 30
out=$(PATH=$REALPATH bash /repo/docker.sh 2>&1); rc=$?
check "12 docker.sh installs Docker although the dpkg lock was busy" '[ "$rc" -eq 0 ] && PATH=$REALPATH docker compose version >/dev/null 2>&1' "rc=$rc out=$(echo "$out" | tail -2)"
wait

echo "common: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
