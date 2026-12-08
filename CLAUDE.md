# CLAUDE.md

Guidance for Claude Code when working in this repository.

## Project

`ibkr-cli-login.sh` logs in to IB Gateway (`~/Jts/ibgateway/<newest>/ibgateway`) or TWS (`~/Jts/tws`). It prompts for the app, live/paper mode and credentials, then launches the app with a Java agent (`agent/src/ibkrclilogin/LoginAgent.java`) that selects the mode, fills the Swing login form, clicks Log In, and relays 2FA code requests. `ibkr-cli-stop.sh` stops running instances. The script and agent talk through a private run directory: a FIFO `in` and a line file `status`. See `README.md` for usage, `docs/REFERENCE.md` for options and detailed behaviour, and `docs/DESIGN.md` for the protocol and rationale.

## Principles

- **Keep it lean.** The user chose a small, self-maintained solution over IBC. Don't add dependencies or IBC-style features (auto-restart, general dialog handling, scheduling) unless asked.
- **No synthetic input.** xdotool was tried and abandoned: GNOME's XWayland EI portal drops injected keys. Don't go back to it.
- **No stdin/stderr channel.** The TWS launcher sends the JVM's stderr to `/dev/null`. Use the run-dir FIFO and status file.
- **Keyring:** one entry per account (`service mode user`, secret = password). `secret-tool search` writes attributes to stderr and secrets to stdout: read stderr only. Tests use `IBKR_CLI_LOGIN_KEYRING_SERVICE=ibkr-cli-login-selftest` and clean up, so never touch the real `ibkr-cli-login` entries in tests.
- **Credentials:** never put them in arguments, the app's environment, files (except the keyring) or logs. Never log field contents, and dumps skip them.
- **Safety:** never submit the placeholder credentials. Failed logins can lock the IBKR account.
- **Robust matching:** find components by Swing type and visible labels, never by obfuscated class names. In paper mode the login button reads "Paper Log In".

## Environment

- Fedora, GNOME 50 on Wayland. Gateway runs on the bundled Zulu JRE 17 (`~/.local/share/i4j_jres/`), TWS on `~/Jts/jre` (Java 25). The agent is built for 17 and loads in both.
- System Java 25 is headless and has no `javac` binary. `agent/build.sh` uses `java -m jdk.compiler/...` with `--system <bundled JRE 17>`.
- Installing packages needs sudo with a password. Ask the user to run `sudo dnf install ...` themselves.

## Testing

- Build: `agent/build.sh`. Syntax: `bash -n ibkr-cli-login.sh`.
- End to end, without IBKR: `test/run-fake.py` (fake login UI + 2FA dialog). Run it detached (`setsid nohup ... &`) and poll its output. Make sure no earlier run is still alive: overlapping runs kill each other's fake apps.
- Real apps, safely: `./ibkr-cli-login.sh -y --app gateway|tws --mode live|paper </dev/null` with no keyring entries or `IBKR_CLI_LOGIN_*` vars. This fills the placeholders only. Confirm with a screenshot (`import -window <id> file.png`; titles "IBKR Gateway" and "Login").
- Inspect a UI: `IBKR_CLI_LOGIN_DEBUG=1`, then read `~/.local/state/ibkr-cli-login/<app>.dump`.
- Close test apps with anchored patterns, so you don't match your own shell: `pkill -f '^/home/viral/.local/share/i4j_jres/.*GWClient'` and `pkill -f '^/home/viral/Jts/jre/bin/java .*jclient.Launcher'`.
- Never log in to a real app with real credentials unless the user asks.
- **Before any test against a real app, check whether the user already has one running** (`pgrep -af 'GWClient|jclient.Launcher'`). If so, ask before closing it: it may be a live, logged-in session. This was learned the hard way: a restart test once killed the user's open Gateway.
- Keep `README.md`, `docs/REFERENCE.md` and `docs/DESIGN.md` in sync when behaviour changes.
