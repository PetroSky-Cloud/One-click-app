#!/bin/bash
# Tests for the cloud-init templates in init/.
# Each template is rendered with real Smarty (as the WHMCS module does), then run in a
# throwaway ubuntu:24.04 container with recording stand-ins for chpasswd, wget, ...
# Needs: php, docker, and Smarty 4 (set SMARTY_CLASS=/path/to/Smarty.class.php, or composer is used).
if [ "${1:-}" = "--inside" ]; then
    # ---------- inside the container ----------
    W=/work; B=/tmp/bin; REC=/tmp/rec; pass=0; fail=0
    mkdir -p "$B"
    ok()  { pass=$((pass + 1)); }
    bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && echo "     $2"; }
    for c in apt-get ufw systemctl sleep fail2ban-client; do printf '#!/bin/bash\nexit 0\n' > "$B/$c"; done
    printf '#!/bin/bash\ncat >> /tmp/rec/chpasswd\n' > "$B/chpasswd"
    for c in hostnamectl useradd usermod; do printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> /tmp/rec/%s\n' "$c" > "$B/$c"; done
    cat > "$B/wget" <<'WGET'
#!/bin/bash
out=""; while [ $# -gt 0 ]; do [ "$1" = "-O" ] && out="$2"; shift; done
[ -n "$out" ] || exit 1
if [ -e /tmp/wget-ok ]; then echo 'touch /tmp/installer-ran' > "$out"; exit 0; fi
: > "$out"; exit 1
WGET
    chmod +x "$B"/*
    export PATH="$B:$PATH"
    fresh() { rm -rf "$REC" /etc/profile.d/install.sh /root/*-install.sh /root/hermes-agent.sh /tmp/wget-ok /tmp/installer-ran /var/lib/hermes-one-click.done; mkdir -p "$REC"; }
    for dir in "$W"/*/; do
        t=$(basename "$dir")
        # A-C: every test password arrives at chpasswd unchanged
        for i in 1 2 3 4; do
            fresh; touch /tmp/wget-ok
            bash "$dir/pw$i.sh" > "$REC/out" 2>&1
            want="root:$(cat "$W/../pw$i.txt")"
            [ "$(head -n 1 "$REC/chpasswd" 2>/dev/null)" = "$want" ] && ok || bad "$t: password $i reaches chpasswd unchanged" "got: $(head -n 1 "$REC/chpasswd" 2>/dev/null | cut -c1-60) | $(tail -n 1 "$REC/out" | cut -c1-80)"
        done
        # config password wins; extra user is created with the same password; hostname passed as one argument
        fresh; touch /tmp/wget-ok
        bash "$dir/user.sh" > "$REC/out" 2>&1
        [ "$(sed -n 1p "$REC/chpasswd" 2>/dev/null)" = 'root:Cfg$Pw"1' ] && [ "$(sed -n 2p "$REC/chpasswd" 2>/dev/null)" = 'deploy:Cfg$Pw"1' ] && ok || bad "$t: config password wins and the extra user gets it" "$(cat "$REC/chpasswd" 2>/dev/null | tr '\n' '|')"
        [ "$(cat "$REC/hostnamectl" 2>/dev/null | tr '\n' '|')" = 'set-hostname|my host; touch /tmp/pwned|' ] && [ ! -e /tmp/pwned ] && ok || bad "$t: hostname is passed as data" "$(cat "$REC/hostnamectl" 2>/dev/null | tr '\n' '|')"
        # nothing set: no password change, and a warning for the standard templates
        fresh; touch /tmp/wget-ok
        bash "$dir/none.sh" > "$REC/out" 2>&1
        [ ! -s "$REC/chpasswd" ] && ok || bad "$t: no password given, none is set" "$(cat "$REC/chpasswd")"
        # the download fails at boot: the password is still set, and the first login fetches the installer
        fresh
        bash "$dir/pw1.sh" > "$REC/out" 2>&1
        [ "$(head -n 1 "$REC/chpasswd" 2>/dev/null)" = "root:$(cat "$W/../pw1.txt")" ] && ok || bad "$t: password is set although the download failed at boot" "$(tail -n 2 "$REC/out" | tr '\n' '|' | cut -c1-120)"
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
vars() { python3 -c 'import json,sys; a=sys.argv; print(json.dumps({"service": {"password": a[1], "domain": a[2]}, "config": {"password": a[3], "ciuser": a[4]}}))' "$@"; }
rc=0
for f in init/*.sh; do
    t=$(basename "$f" .sh); mkdir -p "$tmp/work/$t"
    for i in 1 2 3 4; do
        vars "$(cat "$tmp/pw$i.txt")" "host.example.com" "" "" > "$tmp/vars.json"
        php tests/render.php "$SMARTY_CLASS" "$f" "$tmp/vars.json" > "$tmp/work/$t/pw$i.sh" || { echo "FAIL $t: Smarty could not render the template"; rc=1; }
    done
    vars 'SvcPw1' 'my host; touch /tmp/pwned' 'Cfg$Pw"1' 'deploy' > "$tmp/vars.json"
    php tests/render.php "$SMARTY_CLASS" "$f" "$tmp/vars.json" > "$tmp/work/$t/user.sh" || rc=1
    echo '{}' > "$tmp/vars.json"
    php tests/render.php "$SMARTY_CLASS" "$f" "$tmp/vars.json" > "$tmp/work/$t/none.sh" || rc=1
done
[ "$rc" -eq 0 ] || exit 1
cp "$tmp"/pw?.txt "$tmp/work/.." 2>/dev/null
docker run --rm -v "$tmp:/w:ro" -v "$PWD/tests/render-init.sh:/render-init.sh:ro" ubuntu:24.04 bash -c 'mkdir /work-parent && cp -r /w/work /work-parent/work && cp /w/pw?.txt /work-parent/ && ln -s /work-parent/work /work && bash /render-init.sh --inside'
