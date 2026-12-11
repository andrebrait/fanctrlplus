#!/bin/bash
# A configured sensor that reads the same for hours while another source of
# the same fan moves (fcp_track_frozen) and its one warning per boot.

set -u

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fcp_notify_bin="$tmp/notify"
source "$root/src/usr/local/emhttp/plugins/fanctrlplus2/scripts/aux_sensors.sh"
source "$root/src/usr/local/emhttp/plugins/fanctrlplus2/scripts/disk_group_control.sh"

failures=0
expect_equal() {
  local expected="$1" actual="$2" message="$3"
  if [[ "$expected" == "$actual" ]]; then
    return
  fi
  printf '%s\nExpected: %s\nActual: %s\n' "$message" "$expected" "$actual" >&2
  failures=$((failures + 1))
}

hour=3600
gap=300
expect_equal 172800 "$fcp_frozen_window_seconds" \
  "A sensor must read the same for 2 days: real NVMe drives held one reading for up to 19.6 hours."
acpi=/sys/class/hwmon/hwmon2/temp1_input
# One loop round at the given time: an Asustor NAS fan on its CPU sensor and
# the ACPI thermal zone, which this board fills with 27.8 °C.
round() { # time cpu acpi [disk]
  local -a readings=("cpu|$2|1" "$acpi|$3|1")
  [[ -n "${4:-}" ]] && readings+=("disk:0|$4|0")
  fcp_track_frozen "$1" "$gap" "${readings[@]}"
}
# shellcheck disable=SC2154
found() { printf '%s;' "${fcp_frozen_found[@]}"; }
# Rounds every 2 minutes from start to end, the CPU swinging between lo and hi.
run() { # start end lo hi acpi
  local t cpu
  for (( t = $1; t <= $2; t += 120 )); do
    cpu=$(( $3 + (t / 120) % ($4 - $3 + 1) ))
    round "$t" "$cpu" "$5"
  done
}

# Measured on a NAS: an NVMe drive on one whole degree for 20 hours while
# the CPU swings is a real sensor, not a conclusion.
run 0 $(( 20 * hour )) 48 71 41
expect_equal ';' "$(found)" "20 hours unchanged is not yet a conclusion."
fcp_frozen_run=() fcp_frozen_range=()

# The rest checks the rules on a 6-hour window, to keep the rounds few.
fcp_frozen_window_seconds=$(( 6 * hour ))
run 0 $(( 6 * hour - 120 )) 48 71 27
expect_equal ';' "$(found)" "Under 6 hours unchanged is not yet a conclusion."
round $(( 6 * hour )) 55 27
expect_equal "$acpi|27|0|$(( 6 * hour ))|cpu|48|71;" "$(found)" \
  "Unchanged for 6 hours while the CPU moved 23 degrees: the sensor is named with the CPU's range."

round $(( 6 * hour + 120 )) 55 28
expect_equal ';' "$(found)" "One degree of change ends the stretch."
run $(( 6 * hour + 240 )) $(( 13 * hour )) 50 59 28
expect_equal ';' "$(found)" "Another source moving by less than 10 degrees is no evidence: a steady machine has steady sensors."

fcp_frozen_run=() fcp_frozen_range=()
run 0 $(( 3 * hour )) 48 71 27
run $(( 3 * hour + gap + 120 )) $(( 7 * hour )) 48 71 27
expect_equal ';' "$(found)" "A gap longer than the interval allows (the loop was not running) starts the stretch over."

fcp_frozen_run=() fcp_frozen_range=()
for (( t = 0; t <= 6 * hour; t += 120 )); do round "$t" $(( 40 + (t / 120) % 3 )) 27 $(( 30 + (t / hour) * 2 )); done
expect_equal "$acpi|27|0|$(( 6 * hour ))|disk:0|30|42;" "$(found)" \
  "A disk group that warmed by 12 degrees is evidence too, and the source that moved most is named."
fcp_frozen_run=() fcp_frozen_range=()
for (( t = 0; t <= 6 * hour; t += 120 )); do round "$t" $(( 48 + (t / 120) % 24 )) $(( 27 + (t / 120) % 2 )) 35; done
expect_equal ';' "$(found)" "A disk group is never judged itself: its reading is the hottest of several drives."

fcp_frozen_run=() fcp_frozen_range=()
for (( t = 0; t <= 6 * hour; t += 120 )); do
  fcp_track_frozen "$t" "$gap" "cpu||1" "$acpi|27|1"
done
expect_equal ';' "$(found)" "A source without a reading is no evidence."

# A sensor below 0 °C reads as 0 °C (fcp_clamp_temp), whatever it does
# there: moving from -9 to -1 °C while the CPU moves 40-50 °C is not frozen.
cold="$tmp/cold_input"
fcp_frozen_run=() fcp_frozen_range=()
for (( t = 0; t <= 6 * hour; t += 120 )); do
  printf '%s\n' "-$(( 9 - (t / 120) % 9 ))000" > "$cold"
  reading=$(aux_temp_readings "$cold")
  fcp_track_frozen "$t" "$gap" "cpu|$(( 40 + (t / 120) % 11 ))|1" "$reading|1"
done
expect_equal "$cold|0" "$reading" "The cold sensor reads as the 0 °C floor."
expect_equal ';' "$(found)" "A reading at the 0 °C floor is not taken for a frozen sensor."

# The tracking survives a loop restart, and is published for the page.
fcp_frozen_run=() fcp_frozen_range=()
run 0 $(( 4 * hour )) 48 71 27
fcp_frozen_save "$tmp/state" "$(fcp_frozen_identity "cpu1|aux")"
fcp_frozen_run=() fcp_frozen_range=()
fcp_frozen_load "$tmp/state" "$(fcp_frozen_identity "cpu1|aux")"
run $(( 4 * hour + 120 )) $(( 6 * hour )) 48 71 27
expect_equal "$acpi|27|0|$(( 6 * hour ))|cpu|48|71;" "$(found)" "A restarted loop must keep the hours already seen."
fcp_frozen_publish "$tmp/frozen_Bay"
expect_equal "$acpi|27|0|$(( 6 * hour ))|cpu|48|71" "$(cat "$tmp/frozen_Bay")" "The conclusion is published for the settings page."
fcp_frozen_load "$tmp/state" "$(fcp_frozen_identity "cpu2|aux")"
expect_equal 0 "$(( ${#fcp_frozen_run[@]} + ${#fcp_frozen_range[@]} ))" "Tracking recorded for other sensors is not carried over."
fcp_frozen_load "$tmp/state"
expect_equal 0 "$(( ${#fcp_frozen_run[@]} + ${#fcp_frozen_range[@]} ))" "Tracking without a matching identity is not carried over."
fcp_frozen_load "$tmp/state" "$(fcp_frozen_identity "cpu1|aux")"
round $(( 6 * hour + 120 )) 55 28
fcp_frozen_publish "$tmp/frozen_Bay"
expect_equal "" "$(cat "$tmp/frozen_Bay")" "A sensor that changed is no longer shown."
# The header matches, so the records are read: the damaged ones are skipped.
printf 'id|%s\nrun|cpu|x|1|2\nrange|cpu>a|1\nrun|good|41|1|2\n' "$(fcp_frozen_identity "cpu1|aux")" > "$tmp/bad_state"
fcp_frozen_load "$tmp/bad_state" "$(fcp_frozen_identity "cpu1|aux")"
expect_equal "good 0" "${!fcp_frozen_run[*]} ${#fcp_frozen_range[@]}" "Damaged records in a state file are skipped, good ones kept."

# A CPU conclusion is published with the sensor the loop read, so the page
# can tell it from a CPU sensor chosen since.
cpu_sensor=/sys/class/hwmon/hwmon4/temp1_input
fcp_frozen_found=("cpu|41|0|$(( 6 * hour ))|disk:0|30|42" "$acpi|27|0|$(( 6 * hour ))|cpu|48|71")
fcp_frozen_publish "$tmp/published"
expect_equal "cpu:$cpu_sensor|41|0|$(( 6 * hour ))|disk:0|30|42;$acpi|27|0|$(( 6 * hour ))|cpu|48|71;" "$(tr '\n' ';' < "$tmp/published")" \
  "The published CPU conclusion names the CPU sensor it is about."

# Fan Bay's state and fan state_Bay's conclusions are different files: they
# once were both frozen_state_Bay, so a publish by one fan emptied the other's
# tracking.
fcp_frozen_dir="$tmp/frozen"
mkdir -p "$fcp_frozen_dir"
expect_equal "/var/tmp/fanctrlplus2/frozen/Bay.found" "$(fcp_frozen_dir=/var/tmp/fanctrlplus2/frozen fcp_frozen_path Bay found)" \
  "The page reads the conclusions where the loop publishes them (fcp_frozen_file in Common.php)."
fcp_frozen_run=() fcp_frozen_range=()
run 0 $(( 4 * hour )) 48 71 27
fcp_frozen_save "$(fcp_frozen_path Bay state)" "$(fcp_frozen_identity "cpu1|aux")"
fcp_frozen_found=()
fcp_frozen_publish "$(fcp_frozen_path state_Bay found)"
fcp_frozen_load "$(fcp_frozen_path Bay state)" "$(fcp_frozen_identity "cpu1|aux")"
expect_equal 2 "${#fcp_frozen_run[@]}" "Another fan's publish must not touch this fan's tracking."
names=()
for fan in Bay state_Bay; do for kind in state found sent; do names+=("$(fcp_frozen_path "$fan" "$kind")"); done; done
expect_equal 6 "$(printf '%s\n' "${names[@]}" | sort -u | wc -l)" "Each fan's state, conclusions and sent list are separate files."

# A comparison source that stopped reporting: the stretch it moved in is still
# what it did, so the conclusion stands and names the readings it had.
fcp_frozen_run=() fcp_frozen_range=()
run 0 $(( hour )) 48 71 27
for (( t = hour + 120; t <= 6 * hour; t += 120 )); do fcp_track_frozen "$t" "$gap" "$acpi|27|1"; done
expect_equal "$acpi|27|0|$(( 6 * hour ))|cpu|48|71;" "$(found)" "A comparison source that went quiet keeps the movement it showed."

# ===== The warning =====
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "%s/calls"\n' "$tmp" > "$fcp_notify_bin"
chmod +x "$fcp_notify_bin"
cfg_file="$tmp/fan.cfg"
echo 'custom="Bay"' > "$cfg_file"
cpu_sensor=/sys/class/hwmon/hwmon4/temp1_input
conclusion="$acpi|27|0|$(( 6 * hour ))|cpu|48|71"
sent() { grep -c '^-s$' "$tmp/calls" 2>/dev/null; }

# One round of a freshly started loop (no earlier send attempts), waiting
# for the background send to finish.
notify_fresh() {
  fcp_frozen_tried="" fcp_frozen_tries=0 fcp_frozen_next_try=0
  fcp_notify_frozen "$1" "$2" 0 "${@:3}"
  wait
}

notify_fresh Bay "$tmp/flag" "$conclusion"
notify_fresh Bay "$tmp/flag" "$conclusion"
expect_equal 1 "$(sent)" "A frozen sensor is warned about once per boot, by default."
expect_equal 1 "$(grep -cF "$acpi has read 27 °C for 6 hours while the CPU sensor $cpu_sensor varied 48–71 °C." "$tmp/calls")" \
  "The warning names the sensor, how long, and what moved meanwhile."
notify_fresh Bay "$tmp/flag" "cpu|27|0|$(( 6 * hour ))|disk:0|30|42"
expect_equal 2 "$(sent)" "Another sensor of the same fan gets its own warning."
cpu_sensor=/sys/class/hwmon/hwmon5/temp1_input
notify_fresh Bay "$tmp/flag" "cpu|27|0|$(( 6 * hour ))|disk:0|30|42"
expect_equal 3 "$(sent)" "A CPU sensor chosen later is warned about on its own."
notify_fresh Bay "$tmp/flag" "cpu|27|0|$(( 6 * hour ))|disk:0|30|42"
expect_equal 3 "$(sent)" "The same CPU sensor is still warned about only once."
cpu_sensor=/sys/class/hwmon/hwmon4/temp1_input
: > "$tmp/calls"
echo 'frozen_notify="0"' > "$cfg_file"
notify_fresh Bay "$tmp/off_flag" "$conclusion"
expect_equal 0 "$(sent)" "With the Frozen Sensors switch off, nothing is sent."
echo 'notify="0"' > "$cfg_file"
notify_fresh Bay "$tmp/off_flag" "$conclusion"
expect_equal 1 "$(sent)" "The switch is its own: Problem Alerts off does not silence it."
: > "$tmp/calls"
good_notify=$fcp_notify_bin fcp_notify_bin=false
notify_fresh Bay "$tmp/retry_flag" "$conclusion"
fcp_notify_bin=$good_notify
fcp_notify_frozen Bay "$tmp/retry_flag" 60 "$conclusion"; wait
expect_equal 0 "$(sent)" "A failed send is not retried in the very next rounds."
fcp_notify_frozen Bay "$tmp/retry_flag" "$fcp_frozen_retry_seconds" "$conclusion"; wait
expect_equal 1 "$(sent)" "A warning that failed to send is tried again later."
notify_fresh Bay "$tmp/missing/flag" "$conclusion"
expect_equal 1 "$(sent)" "Without a flag file, no warning is sent, so rounds cannot repeat it."

# Unraid's notify keys its archive by event and second, and returns success
# without sending when that archive exists (webGui/scripts/notify, "add").
# This stub keeps that contract with every call in the same second.
cat > "$tmp/unraid_notify" <<SH
#!/bin/bash
while getopts e:s:d:i:l: opt; do [[ \$opt == e ]] && event=\$OPTARG; [[ \$opt == d ]] && text=\$OPTARG; done
archive="$tmp/archive/\${event// /_}-1800000000.notify"
[[ -e "\$archive" ]] && exit 0
printf '%s\n' "\$text" > "\$archive"
SH
chmod +x "$tmp/unraid_notify"
mkdir -p "$tmp/archive"
fcp_notify_bin="$tmp/unraid_notify"
echo 'custom="Bay"' > "$cfg_file"
two_sensors=("$conclusion" "custom:ambient|30|0|$(( 6 * hour ))|cpu|48|71")
notify_fresh Bay "$tmp/same_second" "${two_sensors[@]}"
notify_fresh Bay2 "$tmp/same_second2" "$conclusion"
fcp_notify -i warning -s "Fan Bay has lost its PWM controller" -d "controller"
expect_equal 3 "$(ls "$tmp/archive" | wc -l)" \
  "Warnings in the same second must not collide: per fan, and with the plugin's other alerts."
expect_equal 1 "$(grep -l "$acpi has read" "$tmp/archive"/*frozen_sensor_Bay-* | wc -l)" "The fan's warning names its first sensor."
expect_equal 1 "$(grep -l "custom:ambient has read" "$tmp/archive"/*frozen_sensor_Bay-* | wc -l)" \
  "Sensors found in the same round share the fan's one warning, so none is recorded as sent without being sent."
expect_equal "$acpi custom:ambient" "$(sort "$tmp/same_second" | tr '\n' ' ' | sed 's/ $//')" "Both sensors are recorded as sent."

# A notify that hangs and fails (the real one is cut off after 30 s) must
# not hold the fan loop: the send runs in the background, a failed one is
# retried only fcp_frozen_retry_seconds later, and at most
# fcp_frozen_notify_tries times.
printf '#!/bin/bash\necho call >> "%s/slow_calls"\nsleep 3\nexit 1\n' "$tmp" > "$tmp/slow_notify"
chmod +x "$tmp/slow_notify"
fcp_notify_bin="$tmp/slow_notify"
three=("$conclusion" "custom:ambient|30|0|$(( 6 * hour ))|cpu|48|71" "cpu|41|0|$(( 6 * hour ))|disk:0|30|42")
fcp_frozen_tried="" fcp_frozen_tries=0 fcp_frozen_next_try=0
started=${EPOCHREALTIME/[.,]/}
fcp_notify_frozen Bay "$tmp/slow_sent" 0 "${three[@]}"
took=$(( ${EPOCHREALTIME/[.,]/} - started ))
expect_equal 1 "$(( took < 1000000 ))" "A slow notify must not hold the round (took ${took} us)."
for t in 10 20 "$fcp_frozen_retry_seconds" $(( 2 * fcp_frozen_retry_seconds )) $(( 3 * fcp_frozen_retry_seconds )) $(( 4 * fcp_frozen_retry_seconds )); do
  fcp_notify_frozen Bay "$tmp/slow_sent" "$t" "${three[@]}"
done
wait
expect_equal 3 "$(wc -l < "$tmp/slow_calls")" \
  "Three sensors failing to send make one attempt per retry period, three in all, not one per sensor per round."
expect_equal 0 "$(wc -l < "$tmp/slow_sent")" "A failed send records no sensor as warned about."

if (( failures > 0 )); then
  printf '%d frozen sensor assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
echo "frozen sensor tests passed"
