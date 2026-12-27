#!/usr/bin/env bash
# Usage: tools/test_linux_single_instance.sh [path/to/bundle/KikoFlu]
# Requires dbus-run-session, gdbus, Sway and jq.
set -euo pipefail
app=$(realpath "${1:-build/linux/x64/release/bundle/KikoFlu}")
test -x "$app"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -m 700 "$root"/{runtime,.config,Documents}
echo 'XDG_DOCUMENTS_DIR="$HOME/Documents"' > "$root/.config/user-dirs.dirs"

# Keep the app, its data, and all window commands in a private desktop session.
env -i PATH="$PATH" HOME="$root" XDG_RUNTIME_DIR="$root/runtime" \
  LANG=C.UTF-8 GDK_BACKEND=wayland LIBGL_ALWAYS_SOFTWARE=1 \
  WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
  dbus-run-session -- bash -euo pipefail -s -- "$app" <<'TEST'
cd "$HOME"
printf 'xwayland disable\nexec env > session.env\n' > sway.conf
sway -c "$HOME/sway.conf" > sway.log 2>&1 &
compositor=$!
cleanup() {
  if [[ -n ${primary:-} ]]; then kill "$primary" 2>/dev/null || true; fi
  kill "$compositor" 2>/dev/null || true
  if [[ $1 != 0 ]]; then cat sway.log app.log >&2; fi
}
trap 'cleanup $?' EXIT

wait_until() {
  for ((i=0; i<150; i++)); do
    if "$@"; then return; fi
    sleep 0.1
  done
  echo "Timed out waiting for $*" >&2
  return 1
}
wait_until test -s session.env
WAYLAND_DISPLAY=$(sed -n 's/^WAYLAND_DISPLAY=//p' session.env)
SWAYSOCK=$(sed -n 's/^SWAYSOCK=//p' session.env)
export WAYLAND_DISPLAY SWAYSOCK

main_window() {
  swaymsg -rt get_tree | jq -er --argjson pid "$primary" '
    [.. | objects | select(.app_id == "com.meteor.kikoflu")] |
    select(length == 1 and .[0].pid == $pid) | .[0].id'
}
owner() {
  gdbus call --session --dest org.freedesktop.DBus \
    --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.GetConnectionUnixProcessID \
    com.meteor.kikoflu
}
profile_open() {
  [[ -n $(find "/proc/$primary/fd" -lname '*/settings.lock' -print -quit) ]]
}

# Reuse the same profile on restart to catch stale ownership and Hive locks.
for attempt in 1 2; do
  "$1" >> app.log 2>&1 &
  primary=$!
  wait_until main_window >/dev/null
  wait_until profile_open
  window=$(main_window)
  timeout -k 2 5 "$1" >> app.log 2>&1
  [[ $(owner) == "(uint32 $primary,)" && $(main_window) == "$window" ]]
  swaymsg "[con_id=$window] kill" >/dev/null
  timeout 10 tail --pid="$primary" -f /dev/null
  wait "$primary"
  unset primary
  if owner &>/dev/null; then exit 1; fi
done
if grep -qE 'settings\.lock|Resource temporarily unavailable|Unhandled Exception' app.log; then
  exit 1
fi
echo "Single-instance activation and restart passed."
TEST
