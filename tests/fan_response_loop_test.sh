#!/bin/bash
# Exercise the real loop with a controller whose PWM readback ignores a change.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
name="response_test_$$"
state() {
  rm -rf "/var/tmp/fanctrlplus2/faults_$name"
  rm -f "/var/tmp/fanctrlplus2/curve_state_fanctrlplus2_$name"* "/var/tmp/fanctrlplus2/curves_fanctrlplus2_$name" "/var/tmp/fanctrlplus2/temp_fanctrlplus2_$name" "/var/tmp/fanctrlplus2/history_fanctrlplus2_$name"
}
trap 'rm -rf "$tmp"; state' EXIT
export FCP_TEST_ROOT="$root/src/usr/local/emhttp/plugins/fanctrlplus2" FCP_TEST_TMP="$tmp"
cat > "$tmp/env.sh" <<'SH'
source() {
  case "$1" in
    /usr/local/emhttp/plugins/fanctrlplus2/*) builtin source "$FCP_TEST_ROOT/${1#/usr/local/emhttp/plugins/fanctrlplus2/}" ;;
    *) builtin source "$1" ;;
  esac
  if [[ "$1" == */disk_group_control.sh ]]; then
    # The first write lands; the chip ignores later ones. With an enable file it
    # behaves like nct6775-core, which reports manual output at 255 as mode 0.
    fcp_write_pwm() {
      printf '%s\n' "$1" >> "$FCP_TEST_TMP/writes"
      if [[ -f "$controller_enable" ]]; then
        [[ "$1" == 255 ]] && echo 0 > "$controller_enable" || echo 1 > "$controller_enable"
      fi
      [[ $(wc -l < "$FCP_TEST_TMP/writes") == 1 ]] && echo "$1" > "$controller" || true
    }
  fi
}
logger() { printf '%s\n' "${*: -1}" >> "$FCP_TEST_TMP/log"; }
sleep() {
  if [[ "$1" == 4 ]]; then
    (( ${ticks:-0} == 1 )) && echo "$FCP_TEST_RPM2" > "$FCP_TEST_TMP/fan1_input"
    return 0
  fi
  ticks=$((${ticks:-0} + 1))
  if [[ ${FCP_TEST_DRIFT:-0} == 1 ]]; then
    case "$ticks" in
      1)
        echo 120 > "$controller"
        echo 1234 > "$FCP_TEST_TMP/fan1_input"
        ;;
      2)
        echo 255 > "$controller"
        echo 1748 > "$FCP_TEST_TMP/fan1_input"
        ;;
      3) ;;
      4) echo 2 > "$controller_enable" ;;
      5)
        echo 1 > "$controller_enable"
        echo 77 > "$controller"
        echo 1000 > "$FCP_TEST_TMP/fan1_input"
        ;;
      6) echo 1 > "${controller}_mode" ;;
      *) exit 0 ;;
    esac
    return 0
  fi
  if (( ticks == 1 )); then
    SECONDS=40
    echo "$FCP_TEST_TEMP2" > "$FCP_TEST_TMP/temp1_input"
  elif (( ticks == 2 )); then
    SECONDS=$((SECONDS + ${FCP_TEST_WAIT:-60}))
  else
    exit 0
  fi
}
SH
cat > "$tmp/notify" <<SH
#!/bin/bash
printf '%s\n' "\$@" >> "$tmp/notifications"
SH
chmod +x "$tmp/notify"
cat > "$tmp/fan.cfg" <<CFG
custom="$name"
controller="$tmp/pwm1"
pwm="77"
max="255"
idle="77"
interval_sec="30"
notify="1"
syslog="0"
cpu_enable="1"
cpu_sensor="$tmp/temp1_input"
cpu_min_temp="30"
cpu_max_temp="40"
cpu_curve="30:77,40:255"
cpu_curve_mode="linear"
cpu_hysteresis="0"
aux_enable="0"
disks=""
CFG
export fcp_notify_bin="$tmp/notify"

# run temp1 temp2 rpm1 rpm2 enable ('' for none): the loop starts at temp1 and
# rpm1, and after its first write sees temp2 and, once settled, rpm2.
run() {
  state
  rm -f "$tmp/notifications" "$tmp/writes" "$tmp/pwm1_enable" "$tmp/log"
  echo "$1" > "$tmp/temp1_input"
  echo 0 > "$tmp/pwm1"
  echo "$3" > "$tmp/fan1_input"
  [[ -z "$5" ]] || echo "$5" > "$tmp/pwm1_enable"
  FCP_TEST_TEMP2=$2 FCP_TEST_RPM2=$4 BASH_ENV="$tmp/env.sh" bash "$FCP_TEST_ROOT/scripts/fanctrlplus2_loop.sh" "$tmp/fan.cfg"
}

run 30000 40000 1000 3300 ''
grep -q 'RPM changed from 1000 to 3300' "$tmp/notifications" || { echo 'The real loop did not report the responding fan.' >&2; exit 1; }
[[ $(grep -c '^warning$' "$tmp/notifications") == 1 ]] || { echo 'The changing target caused an extra warning.' >&2; exit 1; }

FCP_TEST_WAIT=3600 run 40000 30000 3300 1000 1
[[ $(grep -c '^normal$' "$tmp/notifications") == 1 ]] || { echo 'Overspeed did not send a normal notice.' >&2; exit 1; }
grep -q 'RPM changed from 3300 to 1000' "$tmp/notifications" || { echo 'Leaving full speed reported as mode 0 lost the RPM baseline.' >&2; exit 1; }
# A slower loop must use its configured interval instead of the 60-second floor.
sed -i 's/interval_sec="30"/interval_sec="0120"/' "$tmp/fan.cfg"
FCP_TEST_WAIT=90 run 30000 40000 1000 3300 ''
[[ ! -e "$tmp/notifications" ]] || { echo 'Underspeed warned before the 120-second interval elapsed.' >&2; exit 1; }
FCP_TEST_WAIT=125 run 30000 40000 1000 3300 ''
grep -qx 'warning' "$tmp/notifications"
sed -i 's/interval_sec="0120"/interval_sec="30"/' "$tmp/fan.cfg"

# Catch controller drift and recovery even when the temperature and target stay fixed.
sed -i 's/syslog="0"/syslog="1"/' "$tmp/fan.cfg"
echo 0 > "$tmp/pwm1_mode"
FCP_TEST_DRIFT=1 run 30000 30000 1000 1000 1
[[ $(cat "$tmp/writes") == 77 ]]
cat > "$tmp/expected" <<LOG
[$name] Temp=30°C (CPU) → PWM=77 → RPM=1000 Readback=77 Enable=1 Mode=0
[$name] PWM check → PWM=77 → RPM=1234 Readback=120 Enable=1 Mode=0
[$name] PWM check → PWM=77 → RPM=1748 Readback=255 Enable=1 Mode=0
[$name] PWM check → PWM=77 → RPM=1748 Readback=255 Enable=2 Mode=0
[$name] PWM check → PWM=77 → RPM=1000 Readback=77 Enable=1 Mode=0
[$name] PWM check → PWM=77 → RPM=1000 Readback=77 Enable=1 Mode=1
LOG
diff -u "$tmp/expected" "$tmp/log"

# Turning off routine syslog still permits the first write and skips later checks.
sed -i 's/syslog="1"/syslog="0"/' "$tmp/fan.cfg"
echo 0 > "$tmp/pwm1_mode"
FCP_TEST_DRIFT=1 run 30000 30000 1000 1000 1
diff -u <(head -n 1 "$tmp/expected") "$tmp/log"
# A CPU sensor saved by its hwmon number is never read: another chip may hold it.
mkdir -p "$tmp/class/hwmon/hwmon3"
echo 40000 > "$tmp/class/hwmon/hwmon3/temp1_input"
sed -i "s#^cpu_sensor=.*#cpu_sensor=\"$tmp/class/hwmon/hwmon3/temp1_input\"#" "$tmp/fan.cfg"
run 40000 40000 1000 1000 ''
[[ $(cat "$tmp/pwm1") == 77 ]] || { echo "The loop must hold Idle (77) without reading a CPU sensor saved by its hwmon number, got $(cat "$tmp/pwm1")." >&2; exit 1; }
echo 'fan response loop test passed'
