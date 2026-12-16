#!/bin/zsh
set -euo pipefail

APP_BUNDLE="${1:-}"
SUPPORT="$HOME/Library/Application Support/GPT TouchBar HUD"
LOCK_FILE="$SUPPORT/manual-quit.lock"
LEGACY_LOCK_FILE="$HOME/Library/Application Support/TouchBarCodexToken/manual-quit.lock"
RETRY_FILE="$SUPPORT/auto-launch.retry"
[[ -n "$APP_BUNDLE" && -d "$APP_BUNDLE" ]] || exit 0

# A healthy HUD is the common case. Avoid reading preferences and scanning for
# hosts on every interval. Never infer a missing process from a failed scan.
if /usr/bin/pgrep -x -u "$UID" '(GPTTouchBarHUD|TouchBarCodexToken)' >/dev/null 2>&1; then
    exit 0
else
    [[ $? == 1 ]] || exit 0
fi

if hosts="$(/usr/bin/pgrep -x -u "$UID" '(Codex|ChatGPT|GPT)' 2>/dev/null)"; then
    [[ -n "$hosts" ]] || exit 0
else
    [[ $? == 1 ]] || exit 0
    if [[ -f "$LOCK_FILE" || -f "$LEGACY_LOCK_FILE" || -f "$RETRY_FILE" ]]; then
        /bin/rm -f "$LOCK_FILE" "$LEGACY_LOCK_FILE" "$RETRY_FILE" >/dev/null 2>&1 || true
    fi
    exit 0
fi

[[ ! -f "$LOCK_FILE" && ! -f "$LEGACY_LOCK_FILE" ]] || exit 0
# A saved opt-out also protects against a stale or restored registration.
AUTO_LAUNCH_ENABLED="$(/usr/bin/defaults read io.github.zz-zed.GPTTouchBarHUD hostAutoLaunchEnabled 2>/dev/null || true)"
case "$AUTO_LAUNCH_ENABLED" in
    0|false|FALSE|NO) exit 0 ;;
esac

# Only automatic attempts participate in backoff. Keep a single local record
# across launchd invocations. A new host session starts immediately.
zmodload zsh/datetime
now=$EPOCHSECONDS
host_pids=("${(@f)hosts}")
host_pid=$host_pids[1]
delay=10
if [[ -f "$RETRY_FILE" && ! -L "$RETRY_FILE" ]] &&
   read -r previous_host last seconds < "$RETRY_FILE" &&
   [[ "$previous_host" == <-> && "$last" == <-> && "$seconds" == <-> &&
      ${#last} -le 12 && ${#seconds} -le 3 ]] &&
   (( seconds >= 10 && seconds <= 300 && now >= last && now - last < seconds + 120 )); then
    for pid in "${host_pids[@]}"; do
        if [[ "$pid" == "$previous_host" ]]; then
            (( now - last >= seconds )) || exit 0
            host_pid=$pid
            delay=$(( seconds < 150 ? seconds * 2 : 300 ))
            break
        fi
    done
fi

umask 077
[[ -d "$SUPPORT" ]] || /bin/mkdir -p "$SUPPORT"
[[ ! -L "$RETRY_FILE" && ! -d "$RETRY_FILE" ]] || exit 0
temporary="$(/usr/bin/mktemp "$SUPPORT/.retry.XXXXXXXX")"
trap '/bin/rm -f "$temporary"' EXIT
print -r -- "$host_pid $now $delay" > "$temporary"
/bin/mv -f "$temporary" "$RETRY_FILE"
trap - EXIT
/usr/bin/open "$APP_BUNDLE" >/dev/null 2>&1 || true
