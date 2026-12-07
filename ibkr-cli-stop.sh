#!/usr/bin/env bash
# Stop running IB Gateway and/or TWS instances, if any.
#
# Usage: ibkr-cli-stop.sh [options]
#   -a, --app gateway|tws|all  which app to stop (default: all)
#   -y, --yes                  don't ask for confirmation
#   -h, --help                 show this help
#
# In a terminal it lists what is running and asks before stopping it, because
# stopping ends the session and its API connections. Without a terminal it
# stops without asking. Each app gets a normal quit request (SIGTERM, which
# runs its shutdown hooks) and is forced to quit if still running after 15 s.
# Exit status: 0 if nothing was running or everything stopped, 1 otherwise.
set -euo pipefail

die() { echo "$*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^#   -h/p' "$0" | sed 's/^# \{0,1\}//'; }

APP=all CONFIRM=1
[[ -t 0 ]] || CONFIRM=0
while (( $# )); do
    case "$1" in
        -a|--app)  (( $# >= 2 )) || die "$1 needs a value: gateway, tws or all"; APP="$2"; shift 2 ;;
        -y|--yes)  CONFIRM=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *)         die "Unknown option: $1 (see --help)" ;;
    esac
done

# The same patterns ibkr-cli-login.sh uses to detect a running app.
declare -A PATTERN=([gateway]='install4j.ibgateway.GWClient' [tws]='install4j.jclient.Launcher')
declare -A NAME=([gateway]='IB Gateway' [tws]='TWS')
case "$APP" in
    gateway|tws) APPS=("$APP") ;;
    all)         APPS=(gateway tws) ;;
    *)           die "--app must be gateway, tws or all" ;;
esac

# Only a java process counts: pgrep -f alone also matches any command line that
# merely mentions the pattern (an editor, a grep, a shell running a script).
app_pids() {
    local pid
    for pid in $(pgrep -f "$1"); do
        if [[ "$(readlink "/proc/$pid/exe" 2>/dev/null)" == */java ]]; then echo "$pid"; fi
    done
}

PIDS=() FOUND=()
for app in "${APPS[@]}"; do
    mapfile -t pids < <(app_pids "${PATTERN[$app]}")
    if (( ${#pids[@]} )); then
        PIDS+=("${pids[@]}")
        FOUND+=("${NAME[$app]} (pid ${pids[*]})")
    fi
done

if (( ! ${#PIDS[@]} )); then
    if [[ "$APP" == all ]]; then what="IB Gateway or TWS"; else what="${NAME[$APP]}"; fi
    echo "Nothing to stop: no $what running."
    exit 0
fi

printf 'Running: %s\n' "${FOUND[@]}"
if (( CONFIRM )); then
    read -r -p "Stop it? This ends the session and its API connections. [y/N] " answer
    [[ "$answer" == [yY]* ]] || { echo "Left running."; exit 0; }
fi

echo "Stopping..."
kill -TERM "${PIDS[@]}" 2>/dev/null || true
for _ in $(seq 30); do
    alive=()
    for pid in "${PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then alive+=("$pid"); fi
    done
    (( ${#alive[@]} )) || { echo "Stopped."; exit 0; }
    sleep 0.5
done

echo "Still running after 15 s; forcing it to quit."
kill -KILL "${alive[@]}" 2>/dev/null || true
sleep 1
for pid in "${alive[@]}"; do
    kill -0 "$pid" 2>/dev/null && die "Could not stop pid $pid."
done
echo "Stopped."
