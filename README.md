# ibkr-cli-login

Log in to **IB Gateway** or **TWS** on Linux from the terminal. The script asks which app and trading mode, takes your credentials, logs in, and asks for a 2FA code if the app requests one.

It's a small Bash script plus a tiny Java agent that fills the login form from inside the app. There are no synthetic keystrokes, so it works the same on X11 and Wayland.

## Requirements

- Linux, with the IBKR apps in their default locations:
  - IB Gateway: `~/Jts/ibgateway/<version>/ibgateway` (the newest version is used)
  - TWS: `~/Jts/tws`
- A Java 11+ runtime with the `jdk.compiler` and `jdk.jartool` modules, to build the agent. Fedora's `java-*-openjdk` package includes them, and no `javac` binary is needed.
- Optional: `secret-tool` (package `libsecret`) and GNOME Keyring, to save credentials

## Usage

```bash
./ibkr-cli-login.sh
```

The app and trading mode are picked from menus:

```
App  (↑/↓, Enter)
  ❯ IB Gateway
    TWS (Trader Workstation)
```

Move with ↑/↓ (or j/k) and press Enter. A number or an option's first letter (`t`, `p`) jumps straight to it. Each menu then collapses into a single line:

```
App: IB Gateway
Trading mode: Paper
Username (paper): myuser
Password:
Save to the GNOME keyring for next time?: Yes
Launching IB Gateway 1046 (paper) from /home/me/Jts/ibgateway/1046/ibgateway
  selected Paper Trading
  filled username and password in 'IBKR Gateway'
  clicked 'Log In'
  Code requested: 'Second Factor Authentication' Enter the security code ...
2FA code: 123456
  entered code and clicked 'OK'
login form closed: logged in
```

- **Defaults:** the first option is preselected (IB Gateway, Live, and No for saving), so Enter accepts it.
- **Saved accounts:** you can save as many as you like, separately for live and paper (paper accounts usually have their own username). Once any are saved, an account menu replaces the username prompt:

  ```
  Account (paper)  (↑/↓, Enter)
    ❯ alice
      bob
      Other user…
      Forget a saved account…
  ```

  The account you last logged in with comes first, so Enter picks it. A saved account logs in without asking for its password. "Other user…" asks for a username and password and offers to save them. "Forget a saved account…" removes one from the keyring.
- **IBKR Mobile push:** if your 2FA works by approving a notification on your phone, there's no code to type. The script reports the app's prompt window and waits up to 4 minutes for you to approve it.

### Options

| Option | Meaning |
|---|---|
| `-a`, `--app gateway\|tws` | Choose the app without asking |
| `-m`, `--mode live\|paper` | Choose the trading mode without asking |
| `-n`, `--fill-only` | Fill the form but don't click Log In |
| `-r`, `--restart` | If the app is already running, stop it and log in again without asking |
| `-y`, `--yes` | No prompts: use the flags, keyring and defaults (for shortcuts and scripts) |
| `-h`, `--help` | Show help |
| `-- ARGS` | Pass extra arguments to the app's launcher |

Examples: `./ibkr-cli-login.sh -a tws -m paper`, or `./ibkr-cli-login.sh -y` to log in to Gateway live with the last account you used, if its password is saved.

### Environment

| Variable | Purpose |
|---|---|
| `IBKR_CLI_LOGIN_USER`, `IBKR_CLI_LOGIN_PASS` | Credentials, overriding the keyring (avoid typing `IBKR_CLI_LOGIN_PASS=...` at a prompt: it lands in history) |
| `IBKR_CLI_LOGIN_JTS_DIR` | IBKR install folder (default `~/Jts`) |
| `IBKR_CLI_LOGIN_KEYRING_SERVICE` | Keyring service name (default `ibkr-cli-login`; the tests use their own) |
| `IBKR_CLI_LOGIN_DEBUG=1` | Write the login windows' component trees to `~/.local/state/ibkr-cli-login/<app>.dump` |

With no credentials (none saved, none typed, or not running in a terminal), the script fills the placeholders `username` / `password` and **never submits them**, because failed logins can lock the account.

## Behaviour

- **Over SSH:** run it from an SSH session the same way. With no display in the shell, the script takes `DISPLAY` and `XAUTHORITY` from your desktop session (via `systemctl --user show-environment`), so the app opens on the machine's desktop. You must be logged in to the desktop there. A locked screen is fine (tested), but the machine must be awake: a suspended laptop can't be reached over SSH. The keyring works over SSH as long as the desktop session has unlocked it. If there is no desktop session, the script exits with "No display found". X11 forwarding (`ssh -X`) is used as-is if you enable it.
- **If the chosen app is already running:** in a terminal, a menu asks whether to restart it and log in (default No). With `-r` it restarts without asking. Otherwise (`-y`, no terminal) the script leaves it alone and exits 0.
- **Restarting:** the running app is stopped only after you've entered your credentials. The script sends a normal quit request (SIGTERM, which runs the app's shutdown hooks) and forces it to quit only if it is still running after 15 s. A restart ends the running session, including its API connections. Orders already placed stay on IBKR's servers.
- Exit codes: 0 when logged in, or when the form was filled with `--fill-only` or placeholders; 1 on any failure. Failures include a rejected login, a missing form, no code given, the app exiting, or a timeout.
- App console output goes to `~/.local/state/ibkr-cli-login/<app>.log`, overwritten on each launch. TWS discards most of its console output itself.
- Credentials never appear in command-line arguments, the app's environment, logs, or any file outside the keyring.

## Stopping the apps

```bash
./ibkr-cli-stop.sh            # stop IB Gateway and TWS, if running
./ibkr-cli-stop.sh -a tws     # only TWS (or -a gateway)
./ibkr-cli-stop.sh -y         # don't ask first
```

In a terminal it lists what is running and asks before stopping it (default No). Without a terminal, or with `-y`, it stops without asking. Each app gets a normal quit request (SIGTERM) and is forced to quit only if still running after 15 s, as with a restart. Stopping ends the session and its API connections. Exit code 0 if nothing was running or everything stopped.

## Troubleshooting

- **"login form not found" / "'Paper Trading' choice not found":** IBKR may have changed the login window. Run with `IBKR_CLI_LOGIN_DEBUG=1` and look at the `.dump` file.
- **"login rejected: …":** the app showed an error dialog, and the script prints its text.
- **2FA prompt not detected:** run with `IBKR_CLI_LOGIN_DEBUG=1`. The dump of each new window shows what the prompt looks like, so the detection can be adjusted in `LoginAgent.findCodePrompt`.

## Tests

`test/run-fake.py` runs the script end to end against `test/FakeLogin.java`, a stand-in login window with a 2FA dialog. It checks paper mode, a wrong code followed by a retry, placeholders never being submitted, and rejection reporting. No IBKR app or account is used. Close any real TWS first.

See [docs/DESIGN.md](docs/DESIGN.md) for how it works and why.

## Licence

MIT. See [LICENSE](LICENSE). Not affiliated with or endorsed by Interactive Brokers.
