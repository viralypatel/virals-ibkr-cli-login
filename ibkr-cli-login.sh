#!/usr/bin/env bash
# Launch IB Gateway or TWS and log in: choose the app and live/paper mode,
# enter credentials, and answer a 2FA code prompt if one appears.
#
# The login form is driven by a small Java agent (agent/) loaded into the app.
# The script and the agent talk through a private run directory: credentials
# and codes go through a FIFO, never through arguments or the environment.
#
# Usage: ibkr-cli-login.sh [options] [-- extra args for the app launcher]
#   -a, --app gateway|tws     which app (default: gateway)
#   -m, --mode live|paper     trading mode (default: live)
#   -n, --fill-only           fill the form but don't click Log In
#   -r, --restart             if the app is already running, stop it without asking
#   -y, --yes                 don't prompt; use flags, keyring and defaults
#   -h, --help                show this help
#
# Credentials: IBKR_CLI_LOGIN_USER / IBKR_CLI_LOGIN_PASS env vars, else an
# account menu of the accounts saved in the GNOME keyring for the mode (or a
# username prompt), then the saved password or a password prompt with an offer
# to save it. Without credentials the placeholders "username" / "password" are
# filled in but never submitted.
#
# Other settings: IBKR_CLI_LOGIN_JTS_DIR (default ~/Jts),
# IBKR_CLI_LOGIN_KEYRING_SERVICE (default ibkr-cli-login),
# IBKR_CLI_LOGIN_DEBUG=1 (dump the login windows' component trees to the log dir).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
AGENT_JAR="$SCRIPT_DIR/agent/build/ibkr-cli-login-agent.jar"
AGENT_SRC="$SCRIPT_DIR/agent/src/ibkrclilogin/LoginAgent.java"
JTS_DIR="${IBKR_CLI_LOGIN_JTS_DIR:-$HOME/Jts}"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/ibkr-cli-login"
KEYRING_SERVICE="${IBKR_CLI_LOGIN_KEYRING_SERVICE:-ibkr-cli-login}"

die() { echo "$*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^#   -h/p' "$0" | sed 's/^# \{0,1\}//'; }

# ------------------------------------------------------------------ options
APP="" MODE="" SUBMIT=1 PROMPT=1 RESTART=0
[[ -t 0 ]] || PROMPT=0
while (( $# )); do
    case "$1" in
        -a|--app)       (( $# >= 2 )) || die "$1 needs a value: gateway or tws"; APP="$2"; shift 2 ;;
        -m|--mode)      (( $# >= 2 )) || die "$1 needs a value: live or paper"; MODE="$2"; shift 2 ;;
        -n|--fill-only) SUBMIT=0; shift ;;
        -r|--restart)   RESTART=1; shift ;;
        -y|--yes)       PROMPT=0; shift ;;
        -h|--help)      usage; exit 0 ;;
        --)             shift; break ;;
        *)              die "Unknown option: $1 (see --help)" ;;
    esac
done

# Over SSH there is no display: open the app on the user's desktop session,
# whose display variables gnome-session exports to the systemd user manager.
if [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
    while IFS='=' read -r name value; do
        case "$name" in DISPLAY|XAUTHORITY|WAYLAND_DISPLAY) export "$name=$value" ;; esac
    done < <(systemctl --user show-environment 2>/dev/null || true)
    [[ -n "${DISPLAY:-}" ]] || die "No display found. Log in to the desktop on this machine first (the app opens there)."
    echo "No display in this shell: opening the app on the desktop ($DISPLAY)."
fi

# Arrow-key menu: menu VAR "Title" value:label ...   (first entry is the default)
# Up/Down or j/k move, Enter selects; a number or an option's first letter jumps to it.
menu() {
    local var="$1" title="$2" key i sel=0
    shift 2
    local values=() labels=()
    for i in "$@"; do values+=("${i%%:*}"); labels+=("${i#*:}"); done
    local n=${#values[@]}
    printf '%s  \e[2m(↑/↓, Enter)\e[0m\n' "$title" >&2
    printf '\e[?25l' >&2   # hide cursor; restored on exit
    while true; do
        for i in "${!labels[@]}"; do
            if (( i == sel )); then
                printf '\e[2K  \e[1;36m❯ %s\e[0m\n' "${labels[i]}"
            else
                printf '\e[2K    %s\n' "${labels[i]}"
            fi
        done >&2
        IFS= read -rsn1 key || key=""
        case "$key" in
            $'\e')  # arrow keys arrive as ESC [ A / ESC [ B
                read -rsn2 -t 0.1 key || true
                case "$key" in
                    '[A') sel=$(( (sel - 1 + n) % n )) ;;
                    '[B') sel=$(( (sel + 1) % n )) ;;
                esac ;;
            k) sel=$(( (sel - 1 + n) % n )) ;;
            j) sel=$(( (sel + 1) % n )) ;;
            [1-9]) (( key <= n )) && sel=$(( key - 1 )) ;;
            '') break ;;   # Enter
            *)
                for i in "${!labels[@]}"; do
                    if [[ "${labels[i],,}" == "${key,,}"* ]]; then sel=$i; break; fi
                done ;;
        esac
        printf '\e[%dA' "$n" >&2   # back up to redraw the options
    done
    # Collapse the menu into a single summary line.
    printf '\e[%dA\e[J\e[?25h%s: \e[1m%s\e[0m\n' $(( n + 1 )) "$title" "${labels[sel]}" >&2
    printf -v "$var" '%s' "${values[sel]}"
}
show_cursor() { if [[ -t 2 ]]; then printf '\e[?25h' >&2; fi; }
trap show_cursor EXIT   # never leave the cursor hidden (e.g. after Ctrl-C)

if [[ -z "$APP" ]]; then
    if (( PROMPT )); then
        menu APP "App" "gateway:IB Gateway" "tws:TWS (Trader Workstation)"
    else
        APP=gateway
    fi
fi
if [[ -z "$MODE" ]]; then
    if (( PROMPT )); then
        menu MODE "Trading mode" "live:Live" "paper:Paper"
    else
        MODE=live
    fi
fi
[[ "$APP" == gateway || "$APP" == tws ]] || die "--app must be gateway or tws"
[[ "$MODE" == live || "$MODE" == paper ]] || die "--mode must be live or paper"

# ------------------------------------------------------------- app details
case "$APP" in
    gateway)
        NAME="IB Gateway"
        RUNNING_PATTERN='install4j.ibgateway.GWClient'
        # Newest numbered version folder with an executable launcher.
        LAUNCHER=""
        for dir in $(find "$JTS_DIR/ibgateway" -mindepth 1 -maxdepth 1 -type d -regex '.*/[0-9]+' 2>/dev/null | sort -V -r); do
            if [[ -x "$dir/ibgateway" ]]; then LAUNCHER="$dir/ibgateway"; break; fi
        done
        [[ -n "$LAUNCHER" ]] || die "No IB Gateway installation found in $JTS_DIR/ibgateway"
        NAME+=" $(basename "$(dirname "$LAUNCHER")")"
        ;;
    tws)
        NAME="TWS"
        RUNNING_PATTERN='install4j.jclient.Launcher'
        LAUNCHER="$JTS_DIR/tws"   # TWS updates itself in place
        [[ -x "$LAUNCHER" ]] || die "No TWS installation found at $LAUNCHER"
        ;;
esac

# Only a java process counts: pgrep -f alone also matches any command line that
# merely mentions the pattern (an editor, a grep, a shell running a script).
app_pids() {
    local pid
    for pid in $(pgrep -f "$RUNNING_PATTERN"); do
        if [[ "$(readlink "/proc/$pid/exe" 2>/dev/null)" == */java ]]; then echo "$pid"; fi
    done
}

# Ask the app to quit (SIGTERM runs its shutdown hooks), force it after 15 s.
stop_app() {
    local pids=("$@") alive=() pid _
    echo "Stopping the running $NAME..."
    kill -TERM "${pids[@]}" 2>/dev/null || true
    for _ in $(seq 30); do
        alive=()
        for pid in "${pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then alive+=("$pid"); fi
        done
        (( ${#alive[@]} )) || return 0
        sleep 0.5
    done
    echo "Still running after 15 s; forcing it to quit."
    kill -KILL "${alive[@]}" 2>/dev/null || true
    sleep 1
}

# Decide now, stop later: the old app keeps running until the credentials are
# in, so cancelling the prompts leaves it untouched.
mapfile -t RUNNING_PIDS < <(app_pids)
if (( ${#RUNNING_PIDS[@]} )); then
    if (( ! RESTART )) && (( PROMPT )); then
        menu restart "$NAME is already running. Restart it and log in?" "no:No, leave it running" "yes:Yes, restart it"
        if [[ "$restart" == yes ]]; then RESTART=1; fi
    fi
    if (( ! RESTART )); then
        echo "$NAME is already running." >&2
        exit 0
    fi
fi

# -------------------------------------------------------------- credentials
# Keyring layout: one entry per account, secret = password,
# attributes: service=ibkr-cli-login (IBKR_CLI_LOGIN_KEYRING_SERVICE) mode=<live|paper> user=<username>.
have_keyring() { command -v secret-tool >/dev/null; }
keyring_users() {  # saved usernames for $MODE, one per line
    # `search` prints labels and secrets on stdout and attributes on stderr:
    # keep stderr only, so the passwords go straight to /dev/null and never enter the pipe.
    have_keyring || return 0
    secret-tool search --all service "$KEYRING_SERVICE" mode "$MODE" 2>&1 >/dev/null |
        sed -n 's/^attribute\.user = //p' | sort -u
}
keyring_pass() {  # keyring_pass user
    have_keyring && secret-tool lookup service "$KEYRING_SERVICE" mode "$MODE" user "$1" 2>/dev/null || true
}
keyring_save() {  # keyring_save user password   (password goes in on stdin, never as an argument)
    printf '%s' "$2" | secret-tool store --label="IBKR $MODE: $1" service "$KEYRING_SERVICE" mode "$MODE" user "$1"
}
keyring_forget() {  # keyring_forget user
    secret-tool clear service "$KEYRING_SERVICE" mode "$MODE" user "$1"
}

# The last account used per mode is the menu default (username only, no secrets).
LAST_USER_FILE="$LOG_DIR/last-user-$MODE"
last_user() { cat "$LAST_USER_FILE" 2>/dev/null || true; }
remember_user() { mkdir -p "$LOG_DIR" && (umask 077 && printf '%s\n' "$1" > "$LAST_USER_FILE"); }

# Keep credentials out of child processes' environment (incl. the app).
export -n IBKR_CLI_LOGIN_USER IBKR_CLI_LOGIN_PASS
IBKR_CLI_LOGIN_USER="${IBKR_CLI_LOGIN_USER:-}" IBKR_CLI_LOGIN_PASS="${IBKR_CLI_LOGIN_PASS:-}"

if (( PROMPT )) && [[ -z "$IBKR_CLI_LOGIN_USER" ]]; then
    while true; do
        mapfile -t users < <(keyring_users)
        (( ${#users[@]} )) || break
        # Last-used account first, so Enter picks it.
        last=$(last_user)
        entries=()
        for u in "${users[@]}"; do if [[ "$u" == "$last" ]]; then entries+=("$u:$u"); fi; done
        for u in "${users[@]}"; do if [[ "$u" != "$last" ]]; then entries+=("$u:$u"); fi; done
        menu choice "Account ($MODE)" "${entries[@]}" "+other:Other user…" "+forget:Forget a saved account…"
        case "$choice" in
            +other) break ;;
            +forget)
                menu gone "Forget which $MODE account?" "${entries[@]}" "+cancel:Cancel"
                if [[ "$gone" != +cancel ]]; then
                    keyring_forget "$gone"
                    echo "Forgot $gone."
                    if [[ "$gone" == "$last" ]]; then rm -f "$LAST_USER_FILE"; fi
                fi ;;
            *) IBKR_CLI_LOGIN_USER="$choice"; break ;;
        esac
    done
    if [[ -z "$IBKR_CLI_LOGIN_USER" ]]; then
        read -r -p "Username ($MODE): " IBKR_CLI_LOGIN_USER
    fi
elif [[ -z "$IBKR_CLI_LOGIN_USER" ]]; then
    IBKR_CLI_LOGIN_USER=$(last_user)   # -y / no terminal: the last account used, if its password is saved
fi

if [[ -n "$IBKR_CLI_LOGIN_USER" && -z "$IBKR_CLI_LOGIN_PASS" ]]; then
    IBKR_CLI_LOGIN_PASS=$(keyring_pass "$IBKR_CLI_LOGIN_USER")
    if [[ -n "$IBKR_CLI_LOGIN_PASS" ]]; then echo "Using the saved password for $IBKR_CLI_LOGIN_USER."; fi
fi

if (( PROMPT )) && [[ -n "$IBKR_CLI_LOGIN_USER" && -z "$IBKR_CLI_LOGIN_PASS" ]]; then
    read -r -s -p "Password: " IBKR_CLI_LOGIN_PASS   # -s: no echo, nothing in scrollback or history
    echo
    if [[ -n "$IBKR_CLI_LOGIN_PASS" ]] && have_keyring; then
        menu save "Save to the GNOME keyring for next time?" "no:No" "yes:Yes"
        if [[ "$save" == yes ]]; then
            keyring_save "$IBKR_CLI_LOGIN_USER" "$IBKR_CLI_LOGIN_PASS"
            echo "Saved $IBKR_CLI_LOGIN_USER ($MODE)."
        fi
    fi
fi

if [[ -z "$IBKR_CLI_LOGIN_USER" || -z "$IBKR_CLI_LOGIN_PASS" ]]; then
    IBKR_CLI_LOGIN_USER=username IBKR_CLI_LOGIN_PASS=password
    if (( SUBMIT )); then
        echo "No credentials: filling placeholders only (failed logins can lock the account)."
        SUBMIT=0
    fi
fi

# ------------------------------------------------------------------ agent
if [[ ! -f "$AGENT_JAR" || "$AGENT_SRC" -nt "$AGENT_JAR" ]]; then
    "$SCRIPT_DIR/agent/build.sh"
fi

RUN_DIR=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/ibkr-cli-login.XXXXXX")   # mode 700
cleanup() { exec 3>&- 2>/dev/null || true; rm -rf "$RUN_DIR"; show_cursor; }
trap cleanup EXIT
mkfifo -m 600 "$RUN_DIR/in"

# The launcher word-splits INSTALL4J_ADD_VM_PARAMS, and the agent splits its options on commas.
[[ "$AGENT_JAR$RUN_DIR" != *[\ ,]* ]] || die "Agent or run path contains spaces or commas: $AGENT_JAR $RUN_DIR"

agent_opts="dir=$RUN_DIR,mode=$MODE"
(( SUBMIT )) && agent_opts+=",submit"
[[ "${IBKR_CLI_LOGIN_DEBUG:-}" == 1 ]] && agent_opts+=",dump"

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/$APP.log"
: > "$LOG_FILE"

if (( ${#RUNNING_PIDS[@]} )); then
    stop_app "${RUNNING_PIDS[@]}"
    if [[ -n "$(app_pids)" ]]; then die "$NAME could not be stopped."; fi
fi

echo "Launching $NAME ($MODE) from $LAUNCHER"
INSTALL4J_ADD_VM_PARAMS="${INSTALL4J_ADD_VM_PARAMS:-} -javaagent:$AGENT_JAR=$agent_opts" \
    nohup "$LAUNCHER" "$@" >>"$LOG_FILE" 2>&1 </dev/null &
APP_PID=$!
disown

# Read-write open never blocks, even before the agent opens its end.
exec 3<>"$RUN_DIR/in"
# printf is a Bash builtin, so the credentials never show up in `ps`.
printf '%s\n%s\n' "$IBKR_CLI_LOGIN_USER" "$IBKR_CLI_LOGIN_PASS" >&3
unset IBKR_CLI_LOGIN_PASS

# -------------------------------------------------- follow the agent's status
copy_dump() {
    if [[ -f "$RUN_DIR/dump" ]]; then
        cp "$RUN_DIR/dump" "$LOG_DIR/$APP.dump" && echo "Component dump: $LOG_DIR/$APP.dump"
    fi
    return 0
}
done_lines=0
started=$SECONDS
while true; do
    if [[ -f "$RUN_DIR/status" ]]; then
        mapfile -t lines < <(tail -n +"$((done_lines + 1))" "$RUN_DIR/status")
        # Skip a line still being written (no trailing newline yet); it is read on the next pass.
        if (( ${#lines[@]} )) && [[ -n "$(tail -c1 "$RUN_DIR/status")" ]]; then
            unset 'lines[-1]'
        fi
        for line in "${lines[@]}"; do
            done_lines=$((done_lines + 1))
            kind="${line%% *}" msg="${line#* }"
            case "$kind" in
                info) echo "  $msg" ;;
                need-code)
                    echo "  Code requested: $msg"
                    code=""
                    if [[ -t 0 ]]; then read -r -p "2FA code: " code; fi
                    printf '%s\n' "$code" >&3
                    ;;
                done)
                    echo "$msg"
                    if (( SUBMIT )) && [[ -n "$(keyring_pass "$IBKR_CLI_LOGIN_USER")" ]]; then
                        remember_user "$IBKR_CLI_LOGIN_USER"
                    fi
                    if [[ "${IBKR_CLI_LOGIN_DEBUG:-}" == 1 ]]; then copy_dump; fi
                    exit 0
                    ;;
                fail)
                    echo "Failed: $msg" >&2
                    copy_dump
                    echo "App output: $LOG_FILE" >&2
                    exit 1
                    ;;
            esac
        done
    fi
    kill -0 "$APP_PID" 2>/dev/null || die "$NAME exited. App output: $LOG_FILE"
    # The agent reports within its 120 s form timeout; silence means it never started.
    if (( done_lines == 0 && SECONDS - started > 180 )); then
        die "No response from the login agent. App output: $LOG_FILE"
    fi
    sleep 0.5
done
