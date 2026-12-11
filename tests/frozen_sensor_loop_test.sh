#!/bin/bash
# The real loop's frozen-sensor gap: a stretch continues from round to round,
# however long the round's own reads take, and starts over after a pause.
# Runs fanctrlplus2_loop.sh against file-backed sensors and a fake clock.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
custom="frozen_loop_test_$$"
cleanup() {
  rm -rf "$tmp" "/var/tmp/fanctrlplus2/faults_$custom"
  rm -f /var/tmp/fanctrlplus2/*_"$custom" /var/tmp/fanctrlplus2/*_"$custom".lock /var/tmp/fanctrlplus2/*_"$custom".tmp.*
}
trap cleanup EXIT
export FCP_TEST_ROOT="$root/src/usr/local/emhttp/plugins/fanctrlplus2" FCP_TEST_TMP="$tmp"
export fcp_frozen_dir="$tmp/frozen"
# Each line of $tmp/steps is one round: how many seconds its aux read takes,
# then how long the sleep after it lasts. The clock moves only when the test
# says so.
cat > "$tmp/env.sh" <<'SH'
source() {
  case "$1" in
    /usr/local/emhttp/plugins/fanctrlplus2/*) builtin source "$FCP_TEST_ROOT/${1#/usr/local/emhttp/plugins/fanctrlplus2/}" ;;
    *) builtin source "$1" ;;
  esac
  if [[ "$1" == */aux_sensors.sh ]]; then
    eval "fcp_test_aux_temp_readings() $(declare -f aux_temp_readings | tail -n +2)"
    aux_temp_readings() {
      local read_secs
      read -r read_secs _ < <(sed -n "$(( ${fcp_test_round:-0} + 1 ))p" "$FCP_TEST_TMP/steps")
      echo $(( $(cat "$FCP_TEST_TMP/clock") + read_secs )) > "$FCP_TEST_TMP/clock"
      fcp_test_aux_temp_readings "$@"
    }
  fi
  if [[ "$1" == */disk_group_control.sh ]]; then
    fcp_frozen_clock() { fcp_frozen_now=$(cat "$FCP_TEST_TMP/clock"); }
  fi
}
logger() { :; }
sleep() {
  if [[ "$1" == 4 ]]; then
    echo $(( $(cat "$FCP_TEST_TMP/clock") + 4 )) > "$FCP_TEST_TMP/clock"
    return 0
  fi
  local pause
  read -r _ pause < <(sed -n "$(( ${fcp_test_round:-0} + 1 ))p" "$FCP_TEST_TMP/steps")
  echo $(( $(cat "$FCP_TEST_TMP/clock") + pause )) > "$FCP_TEST_TMP/clock"
  fcp_test_round=$(( ${fcp_test_round:-0} + 1 ))
  (( fcp_test_round < $(wc -l < "$FCP_TEST_TMP/steps") )) || exit 0
}
SH

failures=0
# Runs the loop over the rounds in $tmp/steps and prints the aux sensor's
# stretch as "SINCE LAST" from the saved tracking.
run_loop() {
  echo 1000 > "$tmp/clock"
  printf '0\n' > "$tmp/pwm1"
  rm -rf "$fcp_frozen_dir"
  BASH_ENV="$tmp/env.sh" bash "$FCP_TEST_ROOT/scripts/fanctrlplus2_loop.sh" "$tmp/fan.cfg"
  grep "^run|$tmp/aux_input|" "$fcp_frozen_dir/$custom.state" | cut -d'|' -f4,5 | tr '|' ' '
}
expect_equal() {
  if [[ "$1" != "$2" ]]; then
    printf '%s\nExpected: %s\nActual: %s\n' "$3" "$1" "$2" >&2
    failures=$((failures + 1))
  fi
}

printf '45000\n' > "$tmp/temp1_input"
printf '30000\n' > "$tmp/aux_input"
cat > "$tmp/fan.cfg" <<CFG
custom="$custom"
controller="$tmp/pwm1"
pwm="100"
max="255"
idle="0"
interval_sec="5"
notify="0"
syslog="0"
frozen_notify="0"
cpu_enable="1"
cpu_sensor="$tmp/temp1_input"
cpu_min_temp="30"
cpu_max_temp="60"
aux_enable="1"
aux_sensor="$tmp/aux_input"
aux_min_temp="20"
aux_max_temp="60"
disks=""
CFG

# A 5 s interval and an aux tool that takes 7 s: readings are 12 s apart,
# more than twice the interval, and still one stretch. The first round also
# waits 4 s for the fan after its write.
printf '7 5\n' > "$tmp/steps"
for _ in 1 2 3 4 5; do printf '7 5\n' >> "$tmp/steps"; done
expect_equal "1011 1071" "$(run_loop)" \
  "Rounds whose own reads take longer than the interval are still one stretch."

# A 60 s pause between two rounds is a gap: the loop was not reading, and the
# stretch starts over at the round after it. (The earlier fixed allowance of
# twice the interval plus 60 s kept it.)
printf '0 5\n0 5\n0 60\n0 5\n' > "$tmp/steps"
expect_equal "1074 1074" "$(run_loop)" "A 60 s pause at a 5 s interval starts the stretch over."
printf '0 5\n0 5\n0 9\n0 5\n' > "$tmp/steps"
expect_equal "1004 1023" "$(run_loop)" "A pause shorter than two rounds keeps the stretch."

if (( failures > 0 )); then
  printf '%d frozen sensor loop assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
echo "frozen sensor loop tests passed"
