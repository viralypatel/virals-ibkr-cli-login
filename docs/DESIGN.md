# Design

## Goal

Log in to IB Gateway or TWS from the terminal with one command: choose the app and trading mode, enter credentials, and answer a 2FA code prompt. It should stay small enough to read in a few minutes and fix without outside help.

### Non-goals

- Unattended operation: daily auto-restart, scheduled shutdown, general dialog handling.
- macOS or Windows.

Those are what [IBC](https://github.com/IbcAlpha/IBC) provides. IBC was retired and archived on 1 September 2026, and its scope is far larger than needed here, so this project deliberately does not depend on it.

## Components

| File | Role |
|---|---|
| `ibkr-cli-login.sh` | Prompts, credential handling, app/launcher selection, launch, and relaying the agent's status and code requests |
| `ibkr-cli-stop.sh` | Stops running Gateway/TWS instances, detected and stopped the same way as for a restart |
| `agent/src/ibkrclilogin/LoginAgent.java` | Java agent loaded into the app's JVM: selects the mode, fills, clicks Log In, and watches for 2FA and rejections |
| `agent/build.sh` | Compiles the agent against the Gateway's bundled Java 17 runtime |
| `test/FakeLogin.java`, `test/run-fake.py` | Stand-in login UI and an end-to-end test driver |

## Flow

```
ibkr-cli-login.sh
  1. Options / menus           app (gateway|tws), mode (live|paper): arrow-key menus in plain Bash;
                               no display (SSH) -> import DISPLAY/XAUTHORITY from systemctl --user show-environment
  2. Already running?          a java process matching GWClient | jclient.Launcher:
                               menu "Restart it and log in?" (or -r) -> stop it just before launch (step 5);
                               otherwise exit 0
  3. Credentials               env -> account menu (saved accounts for the mode) or username prompt
                               -> saved password or password prompt (+ offer to save) -> placeholders (fill only)
  4. Run dir                   mktemp -d $XDG_RUNTIME_DIR/ibkr-cli-login.XXXXXX (0700), FIFO "in" (0600)
  5. Launch                    INSTALL4J_ADD_VM_PARAMS="-javaagent:jar=dir=...,mode=...,submit" nohup launcher &
  6. Send credentials          exec 3<>in; printf user\npass >&3
  7. Relay status              poll dir/status: info -> print; need-code -> prompt, write code >&3;
                               done -> exit 0; fail -> exit 1; app process gone -> exit 1;
                               no status at all within 180 s (agent never started) -> exit 1

LoginAgent (in the app's JVM, background daemon thread, Swing work on the EDT)
  a. Read username and password from dir/in
  b. Wait (<=120 s) for a showing window with a JTextField + JPasswordField
  c. Click the "Live Trading" / "Paper Trading" toggle if not selected; re-find the fields
  d. setText() both fields; without submit -> "done"
  e. Snapshot open windows, then doClick() the button whose label ends in "Log In"
     ("Paper Log In" in paper mode)
  f. Watch (<=240 s, extended after each code):
       new window            -> "info window '<title>': <text>"
       rejection while form up: a new window, or new text in the login form, matching
         fail|invalid|incorrect|denied|locked                    -> "fail login rejected: ..."
       code prompt           -> "need-code <text>", read code from dir/in, fill, click OK/Submit/...
                                (or Enter); re-ask if it reappears empty, max 3 attempts
       form gone for 5 s     -> "done login form closed: logged in"
```

## Decisions

### Fill from inside the JVM, not with synthetic input

The first version typed into the window with xdotool. On GNOME 50, XWayland runs with `-enable-ei-portal`, which routes synthetic X input through the Remote Desktop portal. Keystrokes were dropped even after the permission was approved. Synthetic input is also sensitive to focus and timing in general.

Both login windows are plain Swing. This was verified with the agent's dump on Gateway 10.46 and the current TWS. So the agent sets the fields directly, with no dependence on the display server, focus, permissions or timing. This is IBC's technique, cut down to the login form.

- **Loading the agent:** both apps use install4j launchers, which append `$INSTALL4J_ADD_VM_PARAMS` to the `java` command, so no IBKR files are modified. The value is word-split, so the jar and run paths must not contain spaces. The agent's options are comma-separated, so they must not contain commas either. The script checks both.
- **Finding controls:** by Swing type (`JTextField`, `JPasswordField`, `AbstractButton`) and visible labels. The apps' own class names are obfuscated and change between versions, so they are never used.
- **Mode toggles:** the Live/Paper choices are `AbstractButton`s with a selected state, and are clicked only if not already selected. In paper mode the login button reads "Paper Log In", hence the match on labels *ending* in "Log In".
- **Enabling Log In:** `setText()` fires document events, so the app enables its Log In button just as it would for typed input.

### The script–agent channel

TWS's launcher sends the JVM's stderr to `/dev/null` and doesn't keep stdin, so stdin/stderr can't carry messages. 2FA also needs a second exchange after launch. So the script creates a private run directory (mode 700, in `$XDG_RUNTIME_DIR`):

- **`in`:** a FIFO from the script to the agent. The script opens it read-write (`exec 3<>`), which never blocks even before the agent opens its end, then writes the credentials and later any codes. When the script exits, its end closes and a waiting agent gives up cleanly.
- **`status`:** a plain line file from the agent to the script. Each line is `info`, `need-code`, `done` or `fail`, followed by text. The script polls it and also checks that the app process is still alive.
- **`dump`:** component trees when debugging. These include label and button text, never text-field contents.

The directory is removed when the script exits.

### 2FA detection

A code prompt is a showing dialog (or the login window itself) whose title or label text mentions a code (second factor, authentication, security code, verification, one-time, passcode, challenge, code) and which has an empty editable `JTextField` other than the login fields. Main application windows are skipped on purpose: TWS's main window can have a search field near the word "code" without being a prompt.

The code is set, then the window's OK/Submit/Continue/Verify/Log In/Confirm/Send button is clicked, or Enter is simulated with `postActionEvent()` if there is none. If the prompt reappears empty, the code was rejected, and the script asks again, up to 3 times.

The real IBKR 2FA dialog has not been observed yet: it needs a real login. The detection is deliberately generic, and `IBKR_CLI_LOGIN_DEBUG=1` records each new window so it can be tightened once seen. IBKR Mobile push approval has no input field, so it is just reported and waited for.

### Credentials

- **Source:** environment variables, then the GNOME keyring, then a prompt.
- **Keyring layout:** one entry per account, `service ibkr-cli-login mode <live|paper> user <username>`, with the password as the secret. Several accounts per mode are supported.
- **Listing accounts:** `secret-tool search --all` prints labels and secrets on stdout and attributes on stderr. The script keeps only stderr (`2>&1 >/dev/null`), so listing accounts never puts a password into a pipe.
- **Last-used account:** stored as a username only in `~/.local/state/ibkr-cli-login/last-user-<mode>` (mode 600). It sets the menu default and the account `-y` uses, and is updated only after a successful login with a saved account.
- **Prompt:** the password is read with `read -s`, so it is not echoed and stays out of scrollback and history. On request, both values are saved to the keyring by piping them to `secret-tool store`, never as arguments.
- **Not exported:** `export -n` keeps them out of the app's environment even when they came from the environment.
- **Delivery:** they go to the agent through the FIFO with `printf`, a Bash builtin, so they never appear in `ps` output. The script unsets the password once it is sent.
- **Inside the JVM:** the password is a `char[]`, wiped afterwards. `JPasswordField.setText` takes a `String`, so a brief copy is unavoidable.
- **Placeholders:** they are used only for fill-only testing and are never submitted, because failed logins can lock the account.

**Threat model:** this protects against disk theft, backups and leaks into shell history, `ps` output, logs or config files. It does not protect against code already running as the user, which can read the unlocked keyring, the FIFO while in use, or the app's memory. Two-factor login is the backstop.

### Building and testing without a JDK install

Fedora's `java-25-openjdk` package has no `javac` binary and can't use `--release 17`. It does ship the `jdk.compiler` and `jdk.jartool` modules, so `build.sh` compiles with `java -m jdk.compiler/...` and `--system <Gateway's bundled JRE 17> -source 17 -target 17`. The system Java is also headless, so the test's fake app runs on that bundled JRE.

### Menus

The app, mode and save-to-keyring choices use a ~40-line Bash arrow-key menu (`menu` in `ibkr-cli-login.sh`) rather than `select`, `whiptail`, `fzf` or `gum`, so nothing has to be installed. It reads keys with `read -rsn1`, recognises the `ESC [ A/B` arrow sequences, redraws in place with ANSI cursor movement, and collapses to a summary line once a choice is made. An `EXIT` trap restores the hidden cursor even after Ctrl-C. With `-y` or no terminal, no menu is shown and defaults or flags apply.

### Running over SSH

An SSH shell has `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` (from `pam_systemd`), so the run dir and keyring work, but it has no `DISPLAY`, and the JVM exits without one. When neither `DISPLAY` nor `WAYLAND_DISPLAY` is set, the script imports `DISPLAY`, `XAUTHORITY` and `WAYLAND_DISPLAY` from `systemctl --user show-environment`, where gnome-session exports them, and the app opens on the desktop. AWT uses X11, so `DISPLAY` and the Xwayland auth file are what matter. A display already set (local terminal, `ssh -X`) is left alone.

### Detecting a running app

`pgrep -f` alone also matches any process whose command line merely mentions the class name: an editor, a `grep`, or a shell running a script. So a match only counts if `/proc/<pid>/exe` is a `java` binary.

### Restarting a running app

The decision is made up front, but the old app is stopped only after the credentials are in, so abandoning the prompts (Ctrl-C) leaves it running. The script sends SIGTERM first, which runs the JVM's shutdown hooks; a real Gateway quit this way in a few seconds. It sends SIGKILL only if the app is still running after 15 s, and refuses to launch if the old one survives even that. The default is "No", and `-y` alone never restarts: killing a logged-in session should always be an explicit choice.

### Version selection

Gateway installs each version into a numbered folder, and the script picks the highest number with `sort -V`. TWS updates itself in place at `~/Jts/tws`.

## Known risks and limitations

- **UI drift:** IBKR may change labels or layout, and both apps auto-update (`-Dchannel=latest`). Diagnose with `IBKR_CLI_LOGIN_DEBUG=1`; fixes are local to `LoginAgent`.
- **Real 2FA dialog unverified:** see above. The first real 2FA login should be run with `IBKR_CLI_LOGIN_DEBUG=1`.
- **"Logged in" heuristic:** success means the login form disappeared for 5 seconds. It does not check the API port or the account.
- **Rejection detection is keyword-based**, and only applies while the login form is still showing. It covers both error dialogs and error text that appears inside the form, since it isn't yet known which of these the real apps use.
- **Passwords containing a newline** are not supported, because the FIFO protocol is line-based.
