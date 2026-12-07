#!/usr/bin/env python3
"""End-to-end test of ibkr-cli-login.sh + the agent against test/FakeLogin.java.

Runs the script in a pseudo-terminal, answers its prompts like a user would,
and checks what the fake app received. Needs a display (the fake app opens
small windows briefly), the Gateway's bundled Java 17 runtime, and a Java 11+
runtime with the jdk.compiler module (as for agent/build.sh).
No real IBKR app or account is involved.

Usage: test/run-fake.py      (close any real TWS first: the script refuses to
                              start while one is running)
"""
import os
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "ibkr-cli-login.sh")
FAKE = os.path.join(ROOT, "test", "FakeLogin.java")


def bundled_jre17():
    """The Gateway's bundled Java 17 runtime: has desktop support, unlike headless system Java."""
    base = os.path.expanduser("~/.local/share/i4j_jres")
    for d in sorted(os.listdir(base)):
        for v in sorted(os.listdir(os.path.join(base, d))):
            if v.startswith("17."):
                return os.path.join(base, d, v)
    sys.exit("No bundled Java 17 runtime under " + base)


def make_jts(tmp):
    """A fake ~/Jts whose tws launcher runs FakeLogin, compiled like the agent is."""
    jre = bundled_jre17()
    classes = os.path.join(tmp, "classes")
    subprocess.run(["java", "-m", "jdk.compiler/com.sun.tools.javac.Main", "--system", jre,
                    "-source", "17", "-target", "17", "-d", classes, FAKE], check=True)
    jts = os.path.join(tmp, "Jts")
    os.makedirs(jts)
    launcher = os.path.join(jts, "tws")
    with open(launcher, "w") as f:
        # Mimics the install4j launcher: honours INSTALL4J_ADD_VM_PARAMS (word-split).
        # The poses-as property makes the script's "already running" check see it as TWS.
        f.write("#!/bin/sh\nexec %s/bin/java $INSTALL4J_ADD_VM_PARAMS -Dibkr-cli-login.fake=1 "
                "-Dibkr-cli-login.poses-as=install4j.jclient.Launcher -cp %s FakeLogin \"$@\"\n"
                % (jre, classes))
    os.chmod(launcher, 0o755)
    return jts


def run(args, answers, env, timeout=90):
    """Run ibkr-cli-login.sh in a pty. answers: list of (prompt substring, keys); Enter is
    sent after the keys. Each prompt is looked for in the output since the last answer."""
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(SCRIPT, [SCRIPT] + args, env)
    out, pending, pos = b"", list(answers), 0
    deadline = time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        if pending and pending[0][0].encode() in out[pos:]:
            time.sleep(0.2)  # let the prompt finish drawing
            os.write(fd, pending.pop(0)[1].encode() + b"\r")
            pos = len(out)
    done, status = os.waitpid(pid, os.WNOHANG)
    if not done:  # still waiting on the agent: stop it like Ctrl-C would
        os.kill(pid, signal.SIGTERM)
        _, status = os.waitpid(pid, 0)
    return os.waitstatus_to_exitcode(status), out.decode(errors="replace").replace("\r", "")


def results(state):
    log = os.path.join(state, "ibkr-cli-login", "tws.log")
    with open(log) as f:
        return [l.strip() for l in f if l.startswith("RESULT")]


TEST_SERVICE = "ibkr-cli-login-selftest"


def saved_users(mode):
    # Attributes go to stderr; stdout (labels and secrets) is discarded.
    out = subprocess.run(["secret-tool", "search", "--all", "service", TEST_SERVICE, "mode", mode],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True).stderr
    return sorted(l.split(" = ", 1)[1] for l in out.splitlines() if l.startswith("attribute.user = "))


def clear_test_keyring():
    for mode in ("live", "paper"):
        for user in saved_users(mode):
            subprocess.run(["secret-tool", "clear", "service", TEST_SERVICE, "mode", mode, "user", user])


def java_pids(fake):
    """Java processes posing as / being TWS; fake=True: only our fake apps, False: only real ones.
    (pkill -f would also match any shell whose command line merely mentions the pattern.)"""
    pids = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open("/proc/%s/cmdline" % pid, "rb") as f:
                argv = f.read().split(b"\0")
        except OSError:
            continue
        if not argv[0].endswith(b"/bin/java"):
            continue
        is_fake = b"-Dibkr-cli-login.fake=1" in argv
        is_tws = any(b"install4j.jclient.Launcher" in a for a in argv)
        if (fake and is_fake) or (not fake and is_tws and not is_fake):
            pids.append(int(pid))
    return pids


def kill_fake():
    for pid in java_pids(fake=True):
        os.kill(pid, signal.SIGTERM)
    time.sleep(1)


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else "\n" + detail))
    return cond


def main():
    # The script refuses to start TWS while one runs, and the fake app poses as TWS.
    if java_pids(fake=False):
        sys.exit("A real TWS is running: close it first.")
    kill_fake()  # leftovers from an interrupted run
    tmp = tempfile.mkdtemp(prefix="ibkr-cli-login-test-")
    state = os.path.join(tmp, "state")
    env = {k: v for k, v in os.environ.items() if not k.startswith("IBKR_CLI_LOGIN_")}
    env.update(IBKR_CLI_LOGIN_JTS_DIR=make_jts(tmp), XDG_STATE_HOME=state, IBKR_CLI_LOGIN_KEYRING_SERVICE=TEST_SERVICE)
    clear_test_keyring()
    ok = True
    try:
        # 1. Interactive menus: TWS, paper, credentials, wrong code then right code.
        code, out = run([], [
            ("App", "\x1b[B"),            # arrow down to TWS, Enter
            ("Trading mode", "p"),        # first-letter shortcut for Paper, Enter
            ("Username", "alice"), ("Password", "pw"),
            ("Save to the GNOME keyring", ""),  # Enter keeps the default: No
            ("2FA code", "000000"), ("2FA code", "123456"),
        ], env)
        res = results(state)
        ok &= check("interactive login with 2FA retry exits 0", code == 0, out)
        ok &= check("menus picked TWS and Paper",
                    "App: \x1b[1mTWS (Trader Workstation)" in out and "Trading mode: \x1b[1mPaper" in out, out)
        ok &= check("paper mode selected and credentials accepted",
                    "RESULT login user=alice mode=paper ok=true" in res, "\n".join(res))
        ok &= check("main window's 'code' search field not taken for a 2FA prompt",
                    out.count("Code requested") == 2 and "logged in" in out, out)
        ok &= check("wrong code entered, then right code",
                    res[-2:] == ["RESULT code=000000 ok=false", "RESULT code=123456 ok=true"], "\n".join(res))
        pw_line = out.split("Password:")[1].split("\n")[0]
        ok &= check("password never echoed", "pw" not in pw_line, out)
        kill_fake()

        # 2. Non-interactive with no credentials: placeholders, fill only.
        code, out = run(["-y", "--app", "tws"], [], env)
        ok &= check("no credentials -> fill-only placeholders, exit 0",
                    code == 0 and "placeholders" in out and "not submitted" in out, out)
        ok &= check("placeholders never submitted", not any("login" in r for r in results(state)),
                    "\n".join(results(state)))
        kill_fake()

        # 4. Save an account, then a second (wrong-password) one, then pick a saved one from the menu.
        code, out = run(["-a", "tws", "-m", "paper"], [
            ("Username", "alice"), ("Password", "pw"),
            ("Save to the GNOME keyring", "y"), ("2FA code", "123456"),
        ], env)
        ok &= check("first account saved and logged in", code == 0 and saved_users("paper") == ["alice"], out)
        kill_fake()

        code, out = run(["-a", "tws", "-m", "paper"], [
            ("Account (paper)", "o"),          # Other user…
            ("Username", "bob"), ("Password", "nope"),
            ("Save to the GNOME keyring", "y"),
        ], env, timeout=30)
        ok &= check("second account saved alongside the first",
                    saved_users("paper") == ["alice", "bob"] and "login rejected" in out, out)
        kill_fake()

        code, out = run(["-a", "tws", "-m", "paper"], [
            ("Account (paper)", "f"),          # Forget a saved account…
            ("Forget which", "b"),             # bob
            ("Account (paper)", ""),           # Enter: last used (alice) is the default
            ("2FA code", "123456"),
        ], env)
        ok &= check("forgot bob, picked saved alice without a password prompt",
                    code == 0 and "Forgot bob." in out and "Using the saved password for alice" in out
                    and "Password:" not in out and saved_users("paper") == ["alice"], out)
        kill_fake()

        code, out = run(["-y", "-a", "tws", "-m", "paper"], [("2FA code", "123456")], env)
        ok &= check("-y uses the last account and its saved password",
                    code == 0 and "Using the saved password for alice" in out, out)
        kill_fake()

        # 6. Already running: leave it (-y), decline (No), restart (Yes), restart without asking (-y -r).
        run(["-y", "-n", "-a", "tws"], [], env)   # start one: fill-only, stays open
        first = java_pids(fake=True)
        code, out = run(["-y", "-a", "tws"], [], env, timeout=20)
        ok &= check("-y leaves a running app alone",
                    code == 0 and "already running" in out and java_pids(fake=True) == first, out)
        code, out = run(["-a", "tws", "-m", "paper"], [("already running", "")], env, timeout=20)
        ok &= check("answering No leaves it running",
                    code == 0 and java_pids(fake=True) == first and "Launching" not in out, out)
        code, out = run(["-a", "tws", "-m", "paper"], [
            ("already running", "y"), ("Account (paper)", ""), ("2FA code", "123456"),
        ], env)
        second = java_pids(fake=True)
        ok &= check("answering Yes stops it, then logs in",
                    code == 0 and "Stopping the running TWS" in out and "logged in" in out
                    and first and second and not set(first) & set(second), out)
        code, out = run(["-y", "-r", "-a", "tws", "-m", "paper"], [("2FA code", "123456")], env)
        ok &= check("-r restarts without asking",
                    code == 0 and "Stopping the running TWS" in out and "Restart it" not in out
                    and "logged in" in out and not set(second) & set(java_pids(fake=True)), out)
        kill_fake()

        # 3. Wrong password via env (live): the rejection is reported quickly, no code asked.
        env3 = dict(env, IBKR_CLI_LOGIN_USER="alice", IBKR_CLI_LOGIN_PASS="wrong")
        code, out = run(["-y", "--app", "tws"], [], env3, timeout=20)
        ok &= check("rejected login reported and exits 1",
                    code == 1 and "login rejected" in out and "Login failed" in out, out)
        kill_fake()

        # 5. Rejection shown as text inside the login form, not as a dialog.
        env5 = dict(env, IBKR_CLI_LOGIN_USER="inline", IBKR_CLI_LOGIN_PASS="wrong")
        code, out = run(["-y", "--app", "tws"], [], env5, timeout=20)
        ok &= check("in-form rejection text reported and exits 1",
                    code == 1 and "login rejected: Invalid username or password." in out, out)
        kill_fake()
    finally:
        kill_fake()
        clear_test_keyring()
        if os.environ.get("IBKR_CLI_LOGIN_TEST_KEEP") == "1":
            print("Kept test files in " + tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)
    print("ALL PASSED" if ok else "SOME TESTS FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
