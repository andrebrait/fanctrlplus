#!/bin/bash
# A frozen-sensor warning that is being sent when Apply ends the fan loops
# (fanctrlplus2.end_loops, pkill -f on the loop script) is still recorded as
# sent, so the restarted loop does not send it again. Runs a stand-in loop
# script that sources the real disk_group_control.sh, and ends it with the
# real end_loops function taken from rc.fanctrlplus2.

set -u

root=$(cd "$(dirname "$0")/.." && pwd)
scripts="$root/src/usr/local/emhttp/plugins/fanctrlplus2/scripts"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

failures=0
expect_equal() {
  local expected="$1" actual="$2" message="$3"
  [[ "$expected" == "$actual" ]] && return
  printf '%s\nExpected: %s\nActual: %s\n' "$message" "$expected" "$actual" >&2
  failures=$((failures + 1))
}

# A notify that takes 1 s and succeeds; "start" and "call" mark its progress.
printf '#!/bin/bash\necho start >> %q\nsleep 1\necho call >> %q\nexit 0\n' \
  "$tmp/started" "$tmp/calls" > "$tmp/notify"
chmod +x "$tmp/notify"
echo 'custom="Bay" frozen_notify="1"' > "$tmp/fan.cfg"

# shellcheck disable=SC2034  # end_loops logs under it
plugin=fanctrlplus2
loop_script="$tmp/fanctrlplus2_loop.sh"
cat > "$loop_script" <<EOF
#!/bin/bash
fcp_notify_bin=$tmp/notify
source $scripts/aux_sensors.sh
source $scripts/disk_group_control.sh
cfg_file=$tmp/fan.cfg
fcp_notify_frozen Bay $tmp/Bay.sent 1000 "/sys/class/hwmon/hwmon2/temp1_input|27|0|172800|cpu|48|71"
exec sleep 300
EOF
chmod +x "$loop_script"

logger() { :; }
eval "$(sed -n '/^fanctrlplus2.end_loops() {/,/^}/p' "$scripts/rc.fanctrlplus2")"

# Waits up to 5 s for FILE to have N lines.
wait_lines() { local _; for _ in {1..25}; do [[ "$(cat "$2" 2>/dev/null | wc -l)" -ge $1 ]] && return; sleep 0.2; done; }

# The loop starts sending; Apply ends the loops while notify is running.
"$loop_script" &
wait_lines 1 "$tmp/started"
fanctrlplus2.end_loops
wait_lines 1 "$tmp/calls"
sleep 0.5
expect_equal "/sys/class/hwmon/hwmon2/temp1_input" "$(cat "$tmp/Bay.sent" 2>/dev/null)" \
  "A warning sent while the loops were ended is still recorded as sent."

# The restarted loop finds it recorded and sends nothing.
"$loop_script" &
sleep 2
fanctrlplus2.end_loops
expect_equal 1 "$(cat "$tmp/calls" 2>/dev/null | wc -l)" \
  "Ending the loops mid-send must not make the restarted loop send the same warning again."
expect_equal 0 "$(pgrep -fc "$loop_script")" "No loop is left running."

if (( failures )); then
  echo "$failures frozen sensor kill assertion(s) failed."
  exit 1
fi
echo "frozen sensor kill tests passed"
