#!/bin/bash
# Tests for the cloud-init templates in init/.
# Each template is rendered with real Smarty (as the WHMCS module does), then run in a
# throwaway ubuntu:24.04 container with recording stand-ins for chpasswd, wget, ...
# Needs: php, docker, and Smarty 4 (set SMARTY_CLASS=/path/to/Smarty.class.php, or composer is used).
if [ "${1:-}" = "--inside" ]; then
    # ---------- inside the container ----------
    W=/work; B=/tmp/bin; REC=/tmp/rec; pass=0; fail=0
    INST=/var/lib/cloud/instances; DONE=/var/lib/petrosky-oneclick.done
    mkdir -p "$B"
    ok()  { pass=$((pass + 1)); }
    bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && echo "     $2"; }
    # The run-once block tells VMs apart by their network card; the test gives the container one.
    CARD=$(cat /sys/class/net/eth0/address 2>/dev/null)
    [ -n "$CARD" ] && [ -e /sys/class/net/eth0/device ] || { echo "FAIL: test set-up: no network card in the container"; exit 1; }
    for c in ufw systemctl sleep fail2ban-client; do printf '#!/bin/bash\nexit 0\n' > "$B/$c"; done
    printf '#!/bin/bash\necho "$*" >> /tmp/rec/apt-get\nexit 0\n' > "$B/apt-get"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> /tmp/rec/chpasswd-args\ncat >> /tmp/rec/chpasswd\n' > "$B/chpasswd"
    for c in hostnamectl useradd usermod; do printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> /tmp/rec/%s\n' "$c" > "$B/$c"; done
    cat > "$B/wget" <<'WGET'
#!/bin/bash
echo "$*" >> /tmp/rec/wget
out=""; while [ $# -gt 0 ]; do [ "$1" = "-O" ] && out="$2"; shift; done
[ -n "$out" ] || exit 1
if [ -e /tmp/wget-ok ]; then echo 'touch /tmp/installer-ran' > "$out"; exit 0; fi
: > "$out"; exit 1
WGET
    chmod +x "$B"/*
    export PATH="$B:$PATH"
    fresh() { rm -rf "$REC" /etc/profile.d/install.sh /root/*-install.sh /root/hermes-agent.sh /tmp/wget-ok /tmp/installer-ran /tmp/pwned /var/lib/hermes-one-click.done "$DONE" "$INST"; mkdir -p "$REC"; }
    # pw_ok <line number in the chpasswd record> <user> <password>: that line is "user:hash", and the hash belongs to the password
    pw_ok() { local line; line=$(sed -n "${1}p" "$REC/chpasswd" 2>/dev/null); [ "${line%%:*}" = "$2" ] && P="$3" H="${line#*:}" perl -e 'exit(length($ENV{H}) > 20 && crypt($ENV{P}, $ENV{H}) eq $ENV{H} ? 0 : 1)'; }
    hashed() { [ -s "$REC/chpasswd-args" ] && ! grep -qvx -- '-e' "$REC/chpasswd-args"; }      # every chpasswd call was "chpasswd -e"
    quiet() { [ ! -e "$REC/chpasswd" ] && [ ! -e "$REC/wget" ] && [ ! -e "$REC/apt-get" ]; }   # no password, download or package action
    hostname_set() { [ "$(tr '\n' '|' < "$REC/hostnamectl" 2>/dev/null)" = "set-hostname|$1|" ]; }
    seen() { echo "chpasswd: $(cut -c1-40 "$REC/chpasswd" 2>/dev/null | tr '\n' '|') args: $(tr '\n' '|' < "$REC/chpasswd-args" 2>/dev/null) | $(tail -n 1 "$REC/out" | cut -c1-80)"; }
    # user data of a VM built with the script text of before the run-once block: the service password stood in it in clear text
    earlier_text() { mkdir -p "$INST/earlier"; printf '#!/bin/bash\nwget -O /etc/profile.d/install.sh -q https://raw.githubusercontent.com/PetroSky-Cloud/One-click-app/main/app.sh\nSERVICE_PASSWORD="%s"\n' "$1" > "$INST/earlier/user-data.txt"; }
    NASTY="my host'; touch /tmp/pwned; '"
    for dir in "$W"/*/; do
        t=$(basename "$dir")
        # every test password is set from its hash, and the rendered script holds no readable password
        for i in 1 2 3 4; do
            fresh; touch /tmp/wget-ok
            bash "$dir/pw$i.sh" > "$REC/out" 2>&1
            pw_ok 1 root "$(cat "$W/../pw$i.txt")" && hashed && ok || bad "$t: password $i is set from its hash (chpasswd -e)" "$(seen)"
            grep -qF -- "$(cat "$W/../pw$i.txt")" "$dir/pw$i.sh" && bad "$t: password $i is readable in the rendered script" || ok
        done
        # the App Template's password field is not used; the extra user gets the service password; hostname passed as one argument
        fresh; touch /tmp/wget-ok
        bash "$dir/user.sh" > "$REC/out" 2>&1
        pw_ok 1 root SvcPw1 && pw_ok 2 deploy SvcPw1 && hashed && ok || bad "$t: root and the extra user get the service password" "$(seen)"
        hostname_set "$NASTY" && [ ! -e /tmp/pwned ] && ok || bad "$t: hostname is passed as data" "$(tr '\n' '|' < "$REC/hostnamectl" 2>/dev/null)"
        # ... and the same on a later run (the first run above marked the VM as done)
        rm -f "$REC"/*; bash "$dir/user.sh" > "$REC/out" 2>&1; rc=$?
        [ "$rc" -eq 0 ] && quiet && hostname_set "$NASTY" && [ ! -e /tmp/pwned ] && ok || bad "$t: a later run passes the hostname as data" "rc=$rc $(tr '\n' '|' < "$REC/hostnamectl" 2>/dev/null) $(seen)"
        # nothing set: no password change, and the VM is not marked as done, so the next run can still set one
        fresh; touch /tmp/wget-ok
        bash "$dir/none.sh" > "$REC/out" 2>&1
        [ ! -s "$REC/chpasswd" ] && [ ! -e "$DONE" ] && ok || bad "$t: no password given: none is set, VM not marked as done" "$(seen) marker: $(cat "$DONE" 2>/dev/null)"
        rm -f "$REC"/*; bash "$dir/pw1.sh" > "$REC/out" 2>&1
        pw_ok 1 root "$(cat "$W/../pw1.txt")" && ok || bad "$t: after a run without a password, the next run sets it" "$(seen)"
        # run once per VM: the first run marks the VM with its network card ...
        fresh; touch /tmp/wget-ok
        bash "$dir/pw1.sh" > "$REC/out" 2>&1
        grep -qix -- "$CARD" "$DONE" 2>/dev/null && ok || bad "$t: the first run marks the VM with its network card" "marker: $(cat "$DONE" 2>/dev/null)"
        # ... and a later run (the script as rewritten after a password change) leaves password, packages and installer alone
        rm -f "$REC"/*; bash "$dir/pw2.sh" > "$REC/out" 2>&1; rc=$?
        [ "$rc" -eq 0 ] && quiet && hostname_set host.example.com && ok || bad "$t: a later run changes nothing but the hostname" "rc=$rc $(seen)"
        # a VM cloned from an image that ran a script has another network card: full run
        fresh; touch /tmp/wget-ok; echo 'bc:24:11:99:99:99' > "$DONE"
        bash "$dir/pw1.sh" > "$REC/out" 2>&1
        pw_ok 1 root "$(cat "$W/../pw1.txt")" && grep -qix -- "$CARD" "$DONE" && ok || bad "$t: marker of another network card (cloned image): full run" "$(seen) marker: $(cat "$DONE" 2>/dev/null)"
        # a VM built with the earlier script text is recognised by the password that text set: left alone, and marked
        fresh; touch /tmp/wget-ok; earlier_text "$(cat "$W/../pw2.txt")"
        bash "$dir/pw2.sh" > "$REC/out" 2>&1; rc=$?
        [ "$rc" -eq 0 ] && quiet && grep -qix -- "$CARD" "$DONE" 2>/dev/null && ok || bad "$t: VM built with the earlier script text: left alone and marked" "rc=$rc $(seen)"
        # ... but an image that ran the earlier text for another service is a new VM: full run
        fresh; touch /tmp/wget-ok; earlier_text 'OtherService-778899'
        bash "$dir/pw1.sh" > "$REC/out" 2>&1
        pw_ok 1 root "$(cat "$W/../pw1.txt")" && ok || bad "$t: earlier script text of another service: full run" "$(seen)"
        # the download fails at boot: the password is still set, and the first login fetches the installer
        fresh
        bash "$dir/pw1.sh" > "$REC/out" 2>&1
        pw_ok 1 root "$(cat "$W/../pw1.txt")" && ok || bad "$t: password is set although the download failed at boot" "$(tail -n 2 "$REC/out" | tr '\n' '|' | cut -c1-120)"
        case "$t" in setpassword) continue ;; esac
        out=$(script -qec "bash -ic 'source /etc/profile.d/install.sh; echo SHELL_OK'" /dev/null < /dev/null 2>&1)
        [[ "$out" == *"could not be downloaded"* && "$out" == *SHELL_OK* ]] && [ ! -e /tmp/installer-ran ] && ok || bad "$t: login without network says the installer is missing" "$(echo "$out" | tr -d '\r' | tail -n 2 | tr '\n' '|' | cut -c1-160)"
        touch /tmp/wget-ok
        out=$(script -qec "bash -ic 'source /etc/profile.d/install.sh; echo SHELL_OK'" /dev/null < /dev/null 2>&1)
        [ -e /tmp/installer-ran ] && [[ "$out" == *SHELL_OK* ]] && ok || bad "$t: next login downloads and runs the installer" "$(echo "$out" | tr -d '\r' | tail -n 2 | tr '\n' '|' | cut -c1-160)"
    done
    echo "render-init: $pass passed, $fail failed"
    [ "$fail" -eq 0 ]; exit
fi

# ---------- on the host: render, then run the container ----------
cd "$(dirname "$0")/.." || exit 1
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
if [ -z "${SMARTY_CLASS:-}" ]; then
    # The test needs the Smarty line that WHMCS ships (4.5). Composer refuses it by default because of
    # published advisories; here it only renders this repository's own templates in a throwaway directory.
    COMPOSER_NO_BLOCKING=1 COMPOSER_NO_SECURITY_BLOCKING=1 COMPOSER_ALLOW_SUPERUSER=1 \
        composer require --quiet --no-interaction --no-audit --working-dir="$tmp" "smarty/smarty:4.5.*" \
        || { echo "FAIL: Smarty not available (set SMARTY_CLASS)"; exit 1; }
    SMARTY_CLASS="$tmp/vendor/smarty/smarty/libs/Smarty.class.php"
fi
mkdir -p "$tmp/work"
printf '%s' 'Abc12345'              > "$tmp/pw1.txt"
printf '%s' 'Pa$$w0rd`id`x'         > "$tmp/pw2.txt"
printf '%s' 'a"b'"'"'c\d'           > "$tmp/pw3.txt"
printf '%s' 'p@ss word&<>{}#!'      > "$tmp/pw4.txt"
# The module hands the service password to the template as a SHA-256 crypt hash ({$cloudInitScript.passwordHash}).
# {$service.password} is given too, as module versions before 4.5.0 did: it must not show up in the rendered script.
pwhash() { php -r 'echo crypt($argv[1], "\$5\$" . substr(hash("sha256", $argv[1]), 0, 16) . "\$");' -- "$1"; }
vars() { python3 -c 'import json,sys; a=sys.argv; print(json.dumps({"service": {"password": a[1], "domain": a[2]}, "config": {"password": a[3], "ciuser": a[4]}, "cloudInitScript": {"passwordHash": a[5]}}))' "$@"; }
rc=0
for f in init/*.sh; do
    t=$(basename "$f" .sh); mkdir -p "$tmp/work/$t"
    for i in 1 2 3 4; do
        vars "$(cat "$tmp/pw$i.txt")" "host.example.com" "" "" "$(pwhash "$(cat "$tmp/pw$i.txt")")" > "$tmp/vars.json"
        php tests/render.php "$SMARTY_CLASS" "$f" "$tmp/vars.json" > "$tmp/work/$t/pw$i.sh" || { echo "FAIL $t: Smarty could not render the template"; rc=1; }
    done
    vars 'SvcPw1' "my host'; touch /tmp/pwned; '" 'Cfg$Pw"1' 'deploy' "$(pwhash 'SvcPw1')" > "$tmp/vars.json"
    php tests/render.php "$SMARTY_CLASS" "$f" "$tmp/vars.json" > "$tmp/work/$t/user.sh" || rc=1
    echo '{}' > "$tmp/vars.json"
    php tests/render.php "$SMARTY_CLASS" "$f" "$tmp/vars.json" > "$tmp/work/$t/none.sh" || rc=1
done
[ "$rc" -eq 0 ] || exit 1
cp "$tmp"/pw?.txt "$tmp/work/.." 2>/dev/null
# A network card for the container, the way a VM shows it (a virtual interface has no "device" entry).
mkdir -p "$tmp/net/eth0/device" "$tmp/net/lo"; echo 'bc:24:11:aa:bb:01' > "$tmp/net/eth0/address"; echo '00:00:00:00:00:00' > "$tmp/net/lo/address"
chmod -R a+rX "$tmp"
docker run --rm -v "$tmp:/w:ro" -v "$tmp/net:/sys/class/net:ro" -v "$PWD/tests/render-init.sh:/render-init.sh:ro" ubuntu:24.04 bash -c 'mkdir /work-parent && cp -r /w/work /work-parent/work && cp /w/pw?.txt /work-parent/ && ln -s /work-parent/work /work && bash /render-init.sh --inside'
