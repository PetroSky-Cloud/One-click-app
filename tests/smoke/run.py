#!/usr/bin/env python3
"""Smoke-test one installer on a fresh Ubuntu VM. Run as root inside the VM.

usage: run.py <app> <ip|domain> <src-dir>

The installer runs in a pseudo-terminal, the way it does on a customer's first
login. Prompts are answered from tests/smoke/apps/<app>.conf, then the checks
of that file are run. One result line is printed and also written to
/root/smoke-<app>-<mode>.result:

    <app> <mode> PASS|FAIL|HARNESS <reason>

PASS    every check passed
FAIL    the installer ended but a check failed
HARNESS the test itself could not run (bad conf, prompt never seen, timeout)

Conf directives (one per line, shell-style quoting, # comments):
    prompt <ip|domain|both> "<regex>" "<answer>"   in the order the installer asks
    url    <ip|domain|both> <url> <codes>          codes: comma separated, e.g. 200,302
    cmd    <ip|domain|both> "<shell command>"      exit 0 = pass
    pre    <ip|domain|both> "<shell command>"      run before the installer (prepare the VM for a check)
    set    <timeout|wait|poll> <seconds>           installer limit / pause before checks / url polling
$IP, $DOMAIN and $DOMAIN2 are replaced in answers and urls and exported to cmd.

Environment SMOKE_START=profile starts the installer the way the older cloud-init templates do:
the installer is saved as /etc/profile.d/install.sh and root opens an interactive login shell,
which loads that file. The default (SMOKE_START=run) executes "bash <installer>".
"""
import os
import pty
import re
import select
import shlex
import shutil
import signal
import string
import subprocess
import sys
import time

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Za-z0-9]|\r")


def finish(app, mode, verdict, reason):
    line = f"{app} {mode} {verdict} {reason}"
    with open(f"/root/smoke-{app}-{mode}.result", "w") as fh:
        fh.write(line + "\n")
    print(line)
    sys.exit(0 if verdict == "PASS" else 1)


def load_conf(path, mode, env):
    prompts, urls, cmds, pres = [], [], [], []
    opts = {"timeout": 2400, "wait": 10, "poll": 300}
    sub = lambda s: string.Template(s).safe_substitute(env)
    with open(path) as fh:
        for n, raw in enumerate(fh, 1):
            parts = shlex.split(raw, comments=True)
            if not parts:
                continue
            kind = parts[0]
            if kind == "set" and len(parts) == 3 and parts[1] in opts:
                opts[parts[1]] = int(parts[2])
                continue
            if kind not in ("prompt", "url", "cmd", "pre") or parts[1] not in ("ip", "domain", "both"):
                raise ValueError(f"{path}:{n}: bad line: {raw.strip()}")
            if parts[1] not in (mode, "both"):
                continue
            if kind == "prompt" and len(parts) == 4:
                prompts.append((re.compile(parts[2]), sub(parts[3])))
            elif kind == "url" and len(parts) == 4:
                urls.append((sub(parts[2]), parts[3].split(",")))
            elif kind == "cmd" and len(parts) == 3:
                cmds.append(parts[2])
            elif kind == "pre" and len(parts) == 3:
                pres.append(parts[2])
            else:
                raise ValueError(f"{path}:{n}: wrong number of fields: {raw.strip()}")
    return prompts, urls, cmds, pres, opts


def last_lines(text, count=2):
    lines = [l.strip() for l in text.splitlines() if l.strip()]
    return " | ".join(lines[-count:])[-200:]


def main():
    if len(sys.argv) != 4 or sys.argv[2] not in ("ip", "domain"):
        sys.exit(__doc__)
    app, mode, src = sys.argv[1:4]
    here = os.path.dirname(os.path.abspath(__file__))
    ip = subprocess.run(["hostname", "-I"], capture_output=True, text=True).stdout.split()[0]
    # Test values for answers, urls and cmd checks. They must NOT be in the installer's own
    # environment: a customer's shell has no exported DOMAIN, and an exported (even empty) DOMAIN
    # would override the app's .env when docker compose reads ${DOMAIN}.
    env = dict(os.environ)
    env.setdefault("IP", ip)
    env.setdefault("DOMAIN", f"oca.{ip}.sslip.io")
    env.setdefault("DOMAIN2", f"oca2.{ip}.sslip.io")
    inst_env = {k: v for k, v in os.environ.items() if k not in ("IP", "DOMAIN", "DOMAIN2")}
    inst_env.setdefault("TERM", "xterm")
    inst_env["HOME"] = "/root"
    # Installers of the fix branch fetch docker.sh from here instead of GitHub.
    inst_env["OCA_BASE_URL"] = "file://" + os.path.abspath(src)

    installer = os.path.join(src, app + ".sh")
    conf = os.path.join(here, "apps", app + ".conf")
    if not os.path.isfile(installer):
        finish(app, mode, "HARNESS", f"no installer {installer}")
    try:
        prompts, urls, cmds, pres, opts = load_conf(conf, mode, env)
    except (OSError, ValueError) as exc:
        finish(app, mode, "HARNESS", f"conf: {exc}")

    for cmd in pres:
        if subprocess.run(["bash", "-c", cmd], env=env, capture_output=True, timeout=180).returncode != 0:
            finish(app, mode, "HARNESS", f"pre step failed: {cmd[:120]}")

    # The first-login trigger a real VM has; installers remove it when they are done.
    trigger = "/etc/profile.d/install.sh"
    start = os.environ.get("SMOKE_START", "run")
    if start == "profile":
        shutil.copyfile(installer, trigger)
    else:
        with open(trigger, "w") as fh:
            fh.write("# smoke-test placeholder\n")

    log = open(f"/root/smoke-{app}-{mode}.log", "wb")
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir("/root")
        if start == "profile":
            os.execvpe("bash", ["bash", "--login", "-i"], inst_env)
        os.execvpe("bash", ["bash", installer], inst_env)

    buf, pos, rc = b"", 0, None
    pending = list(prompts)
    deadline = time.time() + opts["timeout"]
    last_out = time.time()
    problem = None
    left_shell = False
    while True:
        ready, _, _ = select.select([fd], [], [], 1.0)
        if ready:
            try:
                data = os.read(fd, 65536)
            except OSError:
                data = b""
            if data:
                log.write(data)
                log.flush()
                buf += data
                last_out = time.time()
        text = ANSI.sub("", buf[pos:].decode(errors="replace"))
        if pending and pending[0][0].search(text):
            time.sleep(0.5)
            os.write(fd, (pending[0][1] + "\n").encode())
            pos = len(buf)
            pending.pop(0)
            continue
        # Login-shell start: when the installer has ended (trigger gone, or it said so), leave the shell.
        if start == "profile" and not left_shell and not pending and time.time() - last_out > 5:
            seen = ANSI.sub("", buf.decode(errors="replace"))
            if not os.path.exists(trigger) or re.search(r"Log in again as root to retry|is already installed", seen):
                os.write(fd, b"exit\n")
                left_shell = True
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            rc = os.waitstatus_to_exitcode(status)
            time.sleep(1)
            try:
                while select.select([fd], [], [], 0.5)[0]:
                    data = os.read(fd, 65536)
                    if not data:
                        break
                    log.write(data)
                    buf += data
            except OSError:
                pass
            break
        idle = time.time() - last_out
        if not pending and idle > 180 and text and not text.endswith("\n"):
            problem = f"waiting at an unexpected prompt: {last_lines(text, 1)}"
        elif time.time() > deadline:
            problem = f"timeout after {opts['timeout']} s, last output: {last_lines(text)}"
        if problem:
            try:
                os.killpg(os.getpgid(pid), signal.SIGKILL)
            except OSError:
                pass
            log.close()
            finish(app, mode, "HARNESS", problem)
    log.close()

    whole = ANSI.sub("", buf.decode(errors="replace"))
    banner = "yes" if re.search(r"(?i)install(ation)? (is )?complete|successfully installed", whole) else "no"
    trig = "present" if os.path.exists(trigger) else "removed"
    facts = f"rc={rc} banner={banner} trigger={trig}"
    if start == "profile":
        # The login shell must have survived the installer and ended only at our "exit".
        facts += " shell=" + ("alive" if left_shell else "ENDED-BY-INSTALLER")
    if pending:
        finish(app, mode, "HARNESS", f"prompt never seen: {pending[0][0].pattern} ({facts})")

    time.sleep(opts["wait"])
    failures = []
    for url, codes in urls:
        end, code = time.time() + opts["poll"], "000"
        while True:
            code = subprocess.run(
                ["curl", "-k", "-s", "-o", "/dev/null", "-m", "10", "-w", "%{http_code}", url],
                capture_output=True, text=True).stdout.strip() or "000"
            if code in codes or time.time() > end:
                break
            time.sleep(5)
        if code not in codes:
            failures.append(f"{url} gave {code}, wanted {'/'.join(codes)}")
    for cmd in cmds:
        try:
            res = subprocess.run(["bash", "-c", cmd], env=env, capture_output=True, text=True, timeout=180)
            if res.returncode != 0:
                failures.append(f"cmd failed ({res.returncode}): {cmd[:160]}")
        except subprocess.TimeoutExpired:
            failures.append(f"cmd timed out: {cmd[:160]}")
    if failures:
        finish(app, mode, "FAIL", "; ".join(failures) + f" ({facts})")
    finish(app, mode, "PASS", facts)


if __name__ == "__main__":
    main()
