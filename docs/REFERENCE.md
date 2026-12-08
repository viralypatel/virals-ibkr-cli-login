# Reference

Details that the [README](../README.md) leaves out. For how it works inside and why, see [DESIGN.md](DESIGN.md).

## All options

### `ibkr-cli-login.sh`

| Option | Meaning |
|---|---|
| `-a`, `--app gateway\|tws` | Choose the app without asking |
| `-m`, `--mode live\|paper` | Choose the trading mode without asking |
| `-n`, `--fill-only` | Fill the form but don't click Log In |
| `-r`, `--restart` | If the app is already running, stop it and log in again without asking |
| `-y`, `--yes` | No prompts: use the flags, keyring and defaults (for shortcuts and scripts) |
| `-h`, `--help` | Show help |
| `-- ARGS` | Pass extra arguments to the app's launcher |

### `ibkr-cli-stop.sh`

| Option | Meaning |
|---|---|
| `-a`, `--app gateway\|tws\|all` | Which app to stop (default: all) |
| `-y`, `--yes` | Don't ask first |

## Environment variables

| Variable | Purpose |
|---|---|
| `IBKR_CLI_LOGIN_USER`, `IBKR_CLI_LOGIN_PASS` | Credentials, overriding the keyring. Avoid typing `IBKR_CLI_LOGIN_PASS=...` at a prompt: it lands in your shell history. |
| `IBKR_CLI_LOGIN_JTS_DIR` | IBKR install folder (default `~/Jts`) |
| `IBKR_CLI_LOGIN_KEYRING_SERVICE` | Keyring service name (default `ibkr-cli-login`; the tests use their own) |
| `IBKR_CLI_LOGIN_DEBUG=1` | Write the login windows' component trees to `~/.local/state/ibkr-cli-login/<app>.dump` |

## Menus

Move with ↑/↓ (or j/k) and press Enter. A number, or an option's first letter (`t`, `p`), jumps straight to it. The first option is preselected (IB Gateway, Live, and No for saving), so Enter accepts it.

## Saved accounts

You can save as many accounts as you like, separately for live and paper (paper accounts usually have their own username). Each is one entry in the GNOME keyring. Once any are saved, an account menu replaces the username prompt. The account you last used comes first. "Other user…" asks for a new username and password, and "Forget a saved account…" removes one from the keyring.

## Behaviour in detail

- **No credentials:** if none are saved, none are typed, or the script isn't running in a terminal, it fills the placeholders `username` / `password` and **never submits them**, because failed logins can lock the account.
- **Over SSH:** with no display in the shell, the script takes `DISPLAY` and `XAUTHORITY` from your desktop session (via `systemctl --user show-environment`), so the app opens on the machine's desktop. You must be logged in to the desktop there. A locked screen is fine, but the machine must be awake. The keyring works over SSH as long as the desktop session has unlocked it. With no desktop session, the script exits with "No display found". X11 forwarding (`ssh -X`) is used as-is if you enable it.
- **App already running:** in a terminal, a menu asks whether to restart it and log in (default No). With `-r` it restarts without asking. Otherwise (`-y`, or no terminal) the script leaves it alone and exits 0.
- **Restarting and stopping:** the running app is stopped only after you've entered your credentials. It gets a normal quit request (SIGTERM, which runs the app's shutdown hooks) and is forced to quit only if it is still running after 15 s. This ends the session and its API connections. Orders already placed stay on IBKR's servers.
- **2FA:** a code prompt is relayed to the terminal. With IBKR Mobile push approval there's no code to type: the script reports the prompt and waits up to 4 minutes for you to approve it on your phone.
- **Exit codes:** 0 when logged in, or when the form was filled with `--fill-only` or placeholders; 1 on any failure (rejected login, missing form, no code given, the app exiting, or a timeout). `ibkr-cli-stop.sh` exits 0 if nothing was running or everything stopped.
- **Logs:** app console output goes to `~/.local/state/ibkr-cli-login/<app>.log`, overwritten on each launch. TWS discards most of its console output itself.
- **Credentials** never appear in command-line arguments, the app's environment, logs, or any file outside the keyring.

## Troubleshooting

- **"No display found":** nobody is logged in to the desktop on that machine. Log in there once (the screen may be locked afterwards).
- **"No bundled Java 17 runtime found":** install IB Gateway, even if you only use TWS. Its bundled Java runtime is used to build the agent.
- **"login form not found" / "'Paper Trading' choice not found":** IBKR may have changed the login window. Run with `IBKR_CLI_LOGIN_DEBUG=1` and look at the `.dump` file.
- **"login rejected: …":** the app showed an error, and the script prints its text.
- **2FA prompt not detected:** run with `IBKR_CLI_LOGIN_DEBUG=1`. The dump of each new window shows what the prompt looks like, so the detection can be adjusted in `LoginAgent.findCodePrompt`.

## Tests

`test/run-fake.py` runs the script end to end against `test/FakeLogin.java`, a stand-in login window with a 2FA dialog. It checks paper mode, a wrong code followed by a retry, placeholders never being submitted, and rejection reporting. No IBKR app or account is used. Close any real TWS first.

The agent is built automatically on first run, and rebuilt when its source changes. To build it by hand: `agent/build.sh`.
