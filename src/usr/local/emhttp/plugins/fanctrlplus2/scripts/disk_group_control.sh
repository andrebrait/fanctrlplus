#!/bin/bash

# shellcheck disable=SC2034,SC2154

# Sourced alongside aux_sensors.sh, whose fcp_clamp_temp is used below.

# Curve evaluation for every source. Loaded beside this file, so the loop,
# the manual run and the tests reach it the same way.
source "$(dirname "${BASH_SOURCE[0]}")/curve_control.sh"

# Whole degrees Celsius from one drive's smartctl -A output, or nothing when
# the output carries no temperature. Shared by the fan-control loop and the
# manual run; the reading is clamped like every other source.
disk_temp_from_smart() {
  local output="$1" is_nvme="${2:-0}" temp

  if [[ "$is_nvme" == "1" ]]; then
    temp=$(awk '/Temperature:/ {print $2; exit}' <<< "$output")
  else
    temp=$(awk '
      $1 == 190 || $1 == 194                  { print $10; exit }
      $1 == "Temperature_Celsius"             { print $10; exit }
      $1 == "Airflow_Temperature_Cel"         { print $10; exit }
      $1 == "Current" && $3 == "Temperature:" { print $4; exit }
    ' <<< "$output")
  fi

  fcp_clamp_temp "$temp"
}

# Seconds one smartctl call may take before it is stopped (and killed two
# seconds later if it ignores that). A drive that stalls has no reading this
# round, as a spun-down one has none.
fcp_smart_timeout="${fcp_smart_timeout:-10}"

# Whole degrees Celsius of one drive, or nothing. One smartctl call does it
# all: -n standby leaves a sleeping drive asleep (it prints "Device is in
# STANDBY" instead of the attributes) and on a drive that is awake prints what
# a plain -A would. The exit status is not looked at: smartctl sets bits for a
# failing disk or errors in its log while the attributes are still good, and a
# call stopped by the timeout leaves no temperature to read.
disk_temp_read() {
  local real_path="$1" is_nvme=0 output
  [[ "$real_path" == /dev/nvme* ]] && is_nvme=1
  output=$(timeout -k 2 "$fcp_smart_timeout" smartctl -n standby -A "$real_path")
  [[ "$output" == *"Device is in STANDBY"* ]] && return 0
  disk_temp_from_smart "$output" "$is_nvme"
}

# Reads smartctl temp for a comma-separated disk-by-id list; echoes the max
# valid temp found (spun-down/unreadable disks skipped), or nothing if no
# disk in the list had a valid temp. Shared by the legacy single-range path
# and each disk group's own range.
disk_group_max_temp() {
  local disks_csv="$1" disk disk_path real_path temp max_valid found=0
  local -a disks_list

  IFS=',' read -ra disks_list <<< "$disks_csv"
  for disk in "${disks_list[@]}"; do
    [[ -z "$disk" ]] && continue
    disk_path="/dev/disk/by-id/$disk"
    real_path=$(realpath "$disk_path" 2>/dev/null)
    [[ ! -b "$real_path" ]] && continue

    temp=$(disk_temp_read "$real_path")

    if [[ "$temp" =~ ^[0-9]+$ ]]; then
      (( found == 0 || temp > max_valid )) && max_valid=$temp
      found=1
    fi
  done
  (( found == 1 )) && echo "$max_valid"
}

# Each disk group's hottest valid temperature (the legacy disk list is group
# 0), keyed by group index, with nothing for a group that gave no reading, and
# the time each group's read began (fcp_stamp_now, taken before its drives are
# read) in fcp_disk_stamps, which the curve state orders the sample by.
# Slow: it reads the drives. Call it before taking the curve-state lock, then
# hand the result to calculate_disk_pwm.
declare -gA fcp_disk_temps=() fcp_disk_stamps=()

sample_disk_temps() {
  local g dvar g_disks
  fcp_disk_temps=()
  fcp_disk_stamps=()
  if [[ "${disk_group_count:-0}" -gt 0 ]]; then
    for ((g=0; g<disk_group_count; g++)); do
      dvar="disk_group_${g}_disks"
      g_disks="${!dvar:-}"
      [[ -z "$g_disks" ]] && continue
      fcp_stamp_now
      fcp_disk_stamps[$g]=$fcp_now
      fcp_disk_temps[$g]=$(disk_group_max_temp "$g_disks")
    done
  elif [[ -n "${disks:-}" ]]; then
    fcp_stamp_now
    fcp_disk_stamps[0]=$fcp_now
    fcp_disk_temps[0]=$(disk_group_max_temp "$disks")
  fi
}

# The disk PWM from the temperatures sample_disk_temps read. Quick, and runs
# the curve state, so it belongs inside the lock.
calculate_disk_pwm() {
  disk_pwm_val=0
  disk_max="*"
  disk_group_name=""
  disk_group_index=""
  disk_curve_readings=()

  if [[ "${disk_group_count:-0}" -gt 0 ]]; then
    local g dvar nvar lvar hvar g_disks g_name g_low g_high
    local g_temp g_pwm
    local disk_group_hit=0

    for ((g=0; g<disk_group_count; g++)); do
      dvar="disk_group_${g}_disks"
      nvar="disk_group_${g}_name"
      lvar="disk_group_${g}_low"
      hvar="disk_group_${g}_high"
      g_disks="${!dvar:-}"
      [[ -z "$g_disks" ]] && continue
      g_name="${!nvar:-}"
      [[ -z "$g_name" ]] && g_name="Group $((g + 1))"
      g_low="${!lvar:-40}"
      g_high="${!hvar:-60}"
      g_temp="${fcp_disk_temps[$g]:-}"
      [[ -z "$g_temp" ]] && continue

      fcp_curve_pwm "disk_group_${g}" "$g_temp" "$g_low" "$g_high" "${fcp_disk_stamps[$g]:-}"
      g_pwm=$curve_pwm
      disk_curve_readings+=("disk:${g}|${g_temp}|${g_pwm}")

      if (( disk_group_hit == 0 || g_pwm > disk_pwm_val )); then
        disk_pwm_val=$g_pwm
        disk_max=$g_temp
        disk_group_name=$g_name
        disk_group_index=$g
        disk_group_hit=1
      fi
    done
  elif [[ -n "${disks:-}" ]]; then
    local disk_max_valid
    disk_max_valid="${fcp_disk_temps[0]:-}"
    if [[ -n "$disk_max_valid" ]]; then
      disk_max=$disk_max_valid

      # The legacy range has no curve fields of its own: this is its straight ramp.
      fcp_curve_pwm disk "$disk_max" "${low:-40}" "${high:-60}" "${fcp_disk_stamps[0]:-}"
      disk_pwm_val=$curve_pwm
      disk_curve_readings+=("disk:0|${disk_max}|${disk_pwm_val}")
      disk_group_index=0
    fi
  fi
}

write_curve_readings() {
  local cache_file="$1"
  local tmp_file="${cache_file}.tmp.$$"
  local reading

  {
    for reading in "${disk_curve_readings[@]}"; do
      printf '%s\n' "$reading"
    done
    if [[ "${cpu_temp:-}" =~ ^[0-9]+$ && "${cpu_pwm_val:-}" =~ ^[0-9]+$ ]]; then
      printf 'cpu|%s|%s\n' "$cpu_temp" "$cpu_pwm_val"
    fi
    if [[ "${aux_temp:-}" =~ ^[0-9]+$ && "${aux_pwm_val:-}" =~ ^[0-9]+$ ]]; then
      printf 'aux|%s|%s\n' "$aux_temp" "$aux_pwm_val"
    fi
  } > "$tmp_file" && mv -f "$tmp_file" "$cache_file"
}

disk_temperature_origin() {
  local group_name="${1:-}"
  group_name="${group_name//)/]}"
  if [[ -n "$group_name" ]]; then
    printf '(Disk: %s)' "$group_name"
  else
    printf '(Disk)'
  fi
}

# Puts the fan's controller (the cfg's controller, and its _enable file when
# there is one) in manual mode and writes the PWM value $1. Succeeds only when
# the PWM write did, so a caller records an output as applied only then. The
# mode write stays best effort, as it always was.
fcp_write_pwm() {
  if [[ -f "$controller_enable" ]]; then
    fcp_save_bios_mode "$controller"
    echo 1 > "$controller_enable"
  fi
  echo "$1" > "$controller"
}

# The mode (pwmN_enable) a controller had before fan control first set it to
# manual, so that it is given back once no Enabled fan drives it. Kept, with
# the controller's path, in a directory that plugin updates keep, until then
# or the next boot. A controller already manual (an older version, or another
# program, took it) has nothing to give back.
fcp_bios_mode_dir="${fcp_bios_mode_dir:-/var/tmp/fanctrlplus2/bios_mode}"
fcp_save_bios_mode() {
  local file="$fcp_bios_mode_dir/${1//\//_}" mode
  [[ -e "$file" ]] && return 0
  mode=$(cat "${1}_enable" 2>/dev/null)
  [[ "$mode" =~ ^[0-9]+$ && "$mode" != 1 ]] || return 0
  mkdir -p "$fcp_bios_mode_dir" && printf '%s\n%s\n' "$mode" "$1" > "$file"
}

# Gives every controller fan control took back to its saved mode, unless an
# Enabled fan among the configurations in $1 drives it: one whose fan is now
# Monitor only or Disabled, or was moved to another controller. Run only while
# no fan loop runs, since a loop would take it again.
fcp_give_back_unused() {
  local cfg file mode controller
  local -A driven=()
  for cfg in "$1"/fanctrlplus2_*.cfg; do
    [[ -f "$cfg" && $(grep -Po '^service="\K[^"]+' "$cfg") == 1 ]] || continue
    controller=$(grep -Po '^controller="\K[^"]+' "$cfg")
    [[ -n "$controller" ]] && driven[$controller]=1
  done
  for file in "$fcp_bios_mode_dir"/*; do
    [[ -f "$file" ]] || continue
    { read -r mode; read -r controller; } < "$file"
    [[ -n "$controller" && -n "${driven[$controller]:-}" ]] && continue
    # A number path is never written (#41); a missing controller keeps its
    # mode for when it returns.
    [[ "$controller" == */class/hwmon/* ]] && { rm -f "$file"; continue; }
    [[ -e "${controller}_enable" ]] || continue
    # The saved mode stays until a write succeeds, so the next start or stop retries.
    if echo "$mode" 2>/dev/null > "${controller}_enable"; then
      rm -f "$file"
      logger -t fanctrlplus2 "Gave $(basename "$controller") back to mode $mode: no enabled fan drives it"
    else
      logger -t fanctrlplus2 "Could not give $(basename "$controller") back to mode $mode; trying again at the next start or stop"
    fi
  done
}

# ===== Fan-history recording (dashboard history widget) =====
# One line per loop tick: epoch|source|label|temp|pwm, where source is the
# machine key (cpu / aux / idle / disk:<group index>) driving the PWM.

# The widest chart window is 4 hours and the fastest interval is 5 seconds, so
# the cap has to hold 2880 ticks for that window to be shown in full.
fcp_history_max_lines=3000
fcp_labels_file="${fcp_labels_file:-/boot/config/plugins/fanctrlplus2/pwm_labels.cfg}"

# Collection follows the dashboard tile switch (__FCP_HISTORY__ in the labels
# file), re-read every tick so toggling needs no loop restart.
history_enabled() {
  grep -q '^__FCP_HISTORY__[[:space:]]*=[[:space:]]*1[[:space:]]*$' "$fcp_labels_file" 2>/dev/null
}

# Sticky tie-break: when the previous tick's driving source is tied with the
# current winner at the same PWM, the previous source keeps the attribution
# (a group cooling into a tie must not flip the chart color). Echoes
# "source|temp" from the candidate readings ("src|temp|pwm" triplets).
history_pick_source() {
  local prev_src="$1" winner_src="$2" winner_pwm="$3" reading src temp pwm
  shift 3

  if [[ -n "$prev_src" && "$prev_src" != "$winner_src" ]]; then
    for reading in "$@"; do
      IFS='|' read -r src temp pwm <<< "$reading"
      if [[ "$src" == "$prev_src" && "$pwm" == "$winner_pwm" ]]; then
        printf '%s|%s\n' "$src" "$temp"
        return
      fi
    done
  fi

  for reading in "$@"; do
    IFS='|' read -r src temp pwm <<< "$reading"
    if [[ "$src" == "$winner_src" ]]; then
      printf '%s|%s\n' "$src" "$temp"
      return
    fi
  done
  printf '%s|\n' "$winner_src"
}

# Display label for a source key; ")" and "|" in group names are replaced so
# labels stay safe inside "(...)" render contexts and the pipe-separated file.
history_source_label() {
  local src="$1" g nvar name
  case "$src" in
    cpu)  printf 'CPU' ;;
    aux)  printf 'Aux' ;;
    idle) printf 'Idle' ;;
    disk:*)
      g="${src#disk:}"
      nvar="disk_group_${g}_name"
      name="${!nvar:-}"
      if [[ "${disk_group_count:-0}" -eq 0 ]]; then
        printf 'Disk'
      elif [[ -n "$name" ]]; then
        name="${name//)/]}"
        printf 'Disk: %s' "${name//|//}"
      else
        printf 'Disk: Group %d' "$((g + 1))"
      fi
      ;;
    *) printf '%s' "$src" ;;
  esac
}

history_append() {
  local file="$1" epoch="$2" src="$3" label="$4" temp="$5" pwm="$6"
  local tmp_file="${file}.tmp.$$"

  printf '%s|%s|%s|%s|%s\n' "$epoch" "$src" "$label" "$temp" "$pwm" >> "$file"
  if (( $(wc -l < "$file") > fcp_history_max_lines )); then
    tail -n "$fcp_history_max_lines" "$file" > "$tmp_file" && mv -f "$tmp_file" "$file"
  fi
}

# ===== Loop cadence =====
# Configs written before the interval became a seconds value stored minutes in
# "interval"; those are grandfathered by converting them, so an existing fan
# keeps the cadence it was set to. The floor matters because each tick that
# changes the PWM already sleeps 4s to read the resulting RPM back; the ceiling
# is the one the settings page enforces, so a hand-edited config cannot put the
# loop outside the supported range.
fcp_interval_min_seconds=5
fcp_interval_max_seconds=3600
fcp_interval_default_seconds=120

interval_seconds() {
  local secs="${interval_sec:-}"

  if [[ "$secs" =~ ^[0-9]+$ ]] && (( 10#${secs} > 0 )); then
    secs=$((10#${secs}))
  elif [[ "${interval:-}" =~ ^[0-9]+$ ]] && (( 10#${interval} > 0 )); then
    secs=$((10#${interval} * 60))
  else
    secs=$fcp_interval_default_seconds
  fi

  (( secs < fcp_interval_min_seconds )) && secs=$fcp_interval_min_seconds
  (( secs > fcp_interval_max_seconds )) && secs=$fcp_interval_max_seconds
  printf '%s' "$secs"
}

# ===== MSI nct6687 stuck-fan check (#13) =====
# On MSI boards in the driver's msi_alt1 layout, system-fan channels (pwm3 and
# up) ignore speed changes unless the msi_fan_brute_force option is set, and
# stay at about 60%. Reading pwmN back returns the chip's actual output, so
# fcp_check_fan catches a fan driven above 60% that keeps reading back lower. Drivers
# that expose fan_control_watchdog run with the option set and are skipped.
fcp_nct6687_module="${fcp_nct6687_module:-/sys/module/nct6687}"

fcp_nct6687_msi_channel() {
  local controller="$1" chip
  [[ "$controller" =~ /pwm([0-9]+)$ ]] && (( BASH_REMATCH[1] >= 3 )) || return 1
  chip=$(cat "$(dirname "$controller")/name" 2>/dev/null)
  [[ "$chip" =~ ^nct668[367]$ ]] || return 1
  [[ ! -e "$(dirname "$controller")/fan_control_watchdog" ]] || return 1
  [[ "$(cat "$fcp_nct6687_module/parameters/fan_config" 2>/dev/null)" == "msi_alt1" ]]
}

# A PWM value as a whole percentage, rounded the way the dashboard shows it.
fcp_pwm_percent() {
  echo $(( ($1 * 100 + 127) / 255 ))
}

# ===== Fan problem alerts =====
# Problems with one fan never stop its loop or any other fan's: they only
# raise Unraid notifications, which the fan's "Problem Alerts" switch
# (notify=0 in its cfg) silences. The switch is read the way the loop reads
# its cfg, when a notification is due, so flipping it needs no restart.
fcp_notify_bin="${fcp_notify_bin:-/usr/local/emhttp/webGui/scripts/notify}"

fcp_alerts_enabled() {
  (unset notify; source "${cfg_file:-}" >/dev/null 2>&1; [[ "${notify:-1}" != 0 ]])
}

# Sends an Unraid notification (notify's -i, -s and -d options). A hung
# notify must not stall fan control. The event is "FanCtrl Plus 2" unless
# fcp_notify_event names another (see fcp_notify_frozen).
fcp_notify() {
  timeout 30 "$fcp_notify_bin" -e "${fcp_notify_event:-FanCtrl Plus 2}" -l "/Settings/fanctrlplus2" "$@"
}

# Default warning grace and the recovery grace for all problems. PWM
# mismatches have longer warning and notice delays in fcp_track_faults.
fcp_fault_grace_seconds=30
# Set above this share of full speed, a fan that spun before should spin. The
# default Min Speed is 40%, where some fans stop by design.
fcp_stopped_min_percent=40
fcp_controller_subject="has lost its PWM controller"
fcp_faults=()
fcp_ok=()

# shortcut: a directional RPM change is suggestive, not proof of control.
fcp_response_pending=''
fcp_response_start() {
  local old="$1" new="$2" rpm="$3" now="$4"
  fcp_response_pending=''
  [[ "$old" =~ ^[0-9]+$ && "$new" =~ ^[0-9]+$ && "$rpm" =~ ^[0-9]+$ ]] || return
  (( rpm > 0 && (new - old >= 51 || old - new >= 51) )) || return
  fcp_response_old=$old fcp_response_pending=$new fcp_response_baseline=$rpm fcp_response_time=$now
}

# Whether pwmN_enable mode $1 leaves the fan at the speed we last wrote ($3).
# Mode 0 means full speed, and nct6775-core reports manual output at 255 that
# way, so it is no loss of control while 255 is our target and the readback.
# Leaving 255 writes mode 1 again; a driver refusing that still warns.
fcp_manual_mode() {
  local mode="$1" controller="$2" target="$3"
  [[ "$mode" == 1 ]] && return 0
  [[ "$mode" == 0 && "$target" == 255 ]] || return 1
  [[ "${4-$(cat "$controller" 2>/dev/null)}" == 255 ]]
}

# One sample for both the fault checks and syslog. Keep the fault checks'
# raw inputs and log only numbers. Unavailable readings are logged as "?".
fcp_read_fan() {
  local actual='?' enable='?' mode='?' rpm='?'
  fcp_pwm_actual=$(cat "$1" 2>/dev/null) || :
  fcp_pwm_enable=$(cat "${1}_enable" 2>/dev/null) || :
  fcp_pwm_mode=$(cat "${1}_mode" 2>/dev/null) || :
  fcp_fan_rpm=$(cat "$2" 2>/dev/null) || :
  if [[ "$fcp_pwm_actual" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( fcp_pwm_actual <= 255 )); then actual=$fcp_pwm_actual; fi
  [[ "$fcp_pwm_enable" =~ ^[0-9]{1,9}$ ]] && enable=$fcp_pwm_enable
  [[ "$fcp_pwm_mode" =~ ^[0-9]$ ]] && mode=$fcp_pwm_mode
  [[ "$fcp_fan_rpm" =~ ^[0-9]{1,9}$ ]] && rpm=$fcp_fan_rpm
  fcp_fan_log="RPM=$rpm Readback=$actual Enable=$enable Mode=$mode"
}

# Checks one fan, set to target (the PWM value last written, or empty before
# any write succeeded; nct is 1 for a channel fcp_nct6687_msi_channel matched).
# Sets fcp_faults to this round's problems as "key|subject|details" entries,
# and fcp_ok to the recovery keys seen to be fine. Both PWM mismatch
# directions recover under the speed key. The fan's flag directory remembers
# across loop restarts that it has a tachometer.
fcp_check_fan() {
  local controller="$1" fan_input="$2" target="$3" nct="$4" dir="$5" want got
  fcp_read_fan "$controller" "$fan_input"
  local mode="$fcp_pwm_enable" actual="$fcp_pwm_actual" rpm="$fcp_fan_rpm"
  fcp_faults=()
  fcp_ok=()
  if [[ ! -e "$controller" ]]; then
    fcp_faults+=("controller|$fcp_controller_subject|${controller:-Its controller} no longer exists, so the fan speed cannot be set. The controller may have been unplugged or renumbered, or its driver unloaded. Check the controller on the FanCtrl Plus 2 settings page.")
    return
  fi
  fcp_ok+=(controller)
  # Something else drives the fan, so its speed and RPM say nothing about us.
  # An enable attribute that exists but cannot be read leaves all this unchecked.
  if [[ -e "${controller}_enable" ]]; then
    [[ -n "$mode" ]] || return
    if ! fcp_manual_mode "$mode" "$controller" "$target" "$actual"; then
      fcp_response_pending=''
      fcp_faults+=("mode|is no longer under FanCtrl Plus 2 control|${controller}_enable changed from manual (1) to $mode, so the BIOS or another program sets the fan speed. FanCtrl Plus 2 takes the fan back at its next speed change.")
      return
    fi
  fi
  fcp_ok+=(mode)
  # Speed and stopped compare against a written target; there is none yet.
  [[ -n "$target" ]] || return
  [[ "${fcp_response_pending:-}" == "$target" ]] || fcp_response_pending=''
  want=$(fcp_pwm_percent "$target")
  # Most drivers read back the value last written; a chip that ignores a
  # write, or a write that failed, reads back something else.
  if [[ "$actual" =~ ^[0-9]+$ ]]; then
    got=$(fcp_pwm_percent "$actual")
    if (( want - got >= 10 )); then
      if (( nct && want > 60 && got <= 60 )); then
        fcp_faults+=("underspeed|is running below its set speed|Set to $want% but the nct6687 controller reports $got%. On MSI boards this driver ignores system-fan speed changes unless its msi_fan_brute_force option is set. See the FanCtrl Plus 2 settings page.")
      else
        fcp_faults+=("underspeed|is running below its set speed|Set to $want% but the controller reports $got%. The controller may be ignoring speed changes, or another program may be setting it.")
      fi
    elif (( got - want >= 10 )); then
      fcp_faults+=("overspeed|is running above its set speed|Set to $want% but the controller reports $got%. The controller may be ignoring speed changes, or another program may be setting it.")
    else
      fcp_ok+=(speed)
    fi
  fi
  # A fan without a tachometer always reads 0, so only a fan seen spinning on
  # this controller (.spun names it) can count as stopped; at a low speed it
  # may have stopped by design.
  [[ "$rpm" =~ ^[0-9]+$ ]] || return
  if [[ ${fcp_response_pending:-} == "$target" && ${#fcp_faults[@]} -gt 0 ]] &&
     (( SECONDS - fcp_response_time >= 30 && rpm > 0 )); then
    local delta=$((rpm - fcp_response_baseline))
    if (( (target > fcp_response_old && delta >= 100 && delta * 5 >= fcp_response_baseline) ||
          (target < fcp_response_old && delta <= -100 && -delta * 5 >= fcp_response_baseline) )); then
      fcp_faults[${#fcp_faults[@]}-1]+=" RPM changed from ${fcp_response_baseline} to ${rpm} in the requested direction, suggesting the fan may have responded despite the PWM readback."
    fi
  fi
  if (( rpm > 0 )); then
    [[ "$(cat "$dir/.spun" 2>/dev/null)" == "$controller" ]] ||
      printf '%s' "$controller" > "$dir/.spun" 2>/dev/null
    fcp_ok+=(stopped)
  elif [[ "$(cat "$dir/.spun" 2>/dev/null)" == "$controller" ]] && (( want > fcp_stopped_min_percent )); then
    fcp_faults+=("stopped|has stopped|Set to $want% but the fan reports 0 RPM, although it was spinning earlier. It may have failed, stalled or been unplugged.")
  fi
}

# Problem key -> when the current stretch of it being bad, or being fine, began.
declare -gA fcp_fault_since=() fcp_clear_since=()
fcp_fault_target=''

# Once a problem lasts long enough, send an alert and keep its subject in a
# flag so restarting the loop does not repeat it or lose its recovery notice.
# Both PWM mismatch directions use the speed flag, and recover within tolerance.
# An unchecked key restarts both clocks. A failed alert is tried again.
fcp_track_faults() {
  local now="$1" name="$2" dir="$3" target="${4:-}" tick="${5:-0}"
  local fault key subject details flag grace importance
  local -A bad=() ok=()
  if [[ "$target" != "$fcp_fault_target" ]]; then
    unset 'fcp_fault_since[underspeed]'
    fcp_fault_target="$target"
  fi
  for key in "${fcp_ok[@]}"; do
    ok[$key]=1
    : "${fcp_clear_since[$key]:=$now}"
  done
  for fault in "${fcp_faults[@]}"; do
    IFS='|' read -r key subject details <<< "$fault"
    bad[$key]=1
    : "${fcp_fault_since[$key]:=$now}"
    grace=$fcp_fault_grace_seconds importance=warning flag="$dir/$key"
    case "$key" in
      underspeed)
        grace=$(( tick > 60 ? tick : 60 ))
        flag="$dir/speed"
        ;;
      overspeed)
        grace=3600 importance=normal flag="$dir/speed"
        ;;
    esac
    (( now - fcp_fault_since[$key] >= grace )) || continue
    if [[ -e "$flag" ]]; then
      # Keep one PWM incident and allow an alert for a sustained reversal.
      [[ "$flag" == "$dir/speed" && "$(cat "$flag" 2>/dev/null)" != "$subject" ]] || continue
    fi
    fcp_alerts_enabled || continue
    # Without a writable flag, every round would warn again.
    [[ -d "$dir" && -w "$dir" ]] || continue
    fcp_notify -i "$importance" -s "Fan $name $subject" -d "$details" &&
      printf '%s' "$subject" > "$flag" 2>/dev/null
  done
  for key in "${!fcp_fault_since[@]}"; do
    [[ -n "${bad[$key]:-}" ]] || unset 'fcp_fault_since[$key]'
  done
  for key in "${!fcp_clear_since[@]}"; do
    [[ -n "${ok[$key]:-}" ]] || unset 'fcp_clear_since[$key]'
  done
  for flag in "$dir"/*; do
    key=${flag##*/}
    [[ -f "$flag" && -n "${ok[$key]:-}" ]] || continue
    (( now - fcp_clear_since[$key] >= fcp_fault_grace_seconds )) || continue
    # Alerts switched off: drop the incident without a notice.
    if fcp_alerts_enabled; then
      fcp_notify -i normal -s "Fan $name has recovered" \
        -d "This earlier alert has cleared: Fan $name $(cat "$flag")." || continue
    fi
    rm -f "$flag"
  done
}

# A controller fan control may drive: writable, and not a /sys/class/hwmon
# path, which names a number whatever chip holds it (#41).
fcp_drivable_controller() {
  [[ -n "$1" && -w "$1" && "$1" != */class/hwmon/* ]]
}

# Warns once that a fan's loop could not start because its controller is
# missing. The flag directory is the loop's own, so the loop announces the
# recovery once the controller is back and the fan is started again.
fcp_warn_not_started() {
  local cfg_file="$1" name="$2" controller="$3" dir="$4"
  local details="${controller:-Its PWM controller} is missing or cannot be written, so FanCtrl Plus 2 did not start controlling this fan. The controller may be unplugged, renumbered or ambiguous, or its driver not loaded. Check the controller on the FanCtrl Plus 2 settings page, then apply."
  [[ "$controller" == */class/hwmon/* ]] &&
    details="$controller is saved by its hwmon number, which may now belong to another chip, so FanCtrl Plus 2 did not start controlling this fan. Select the controller again on the FanCtrl Plus 2 settings page, then apply."
  mkdir -p "$dir" 2>/dev/null
  [[ -e "$dir/controller" ]] && return 0
  fcp_alerts_enabled || return 0
  [[ -d "$dir" && -w "$dir" ]] || return 0
  fcp_notify -i warning -s "Fan $name $fcp_controller_subject" -d "$details" &&
    printf '%s' "$fcp_controller_subject" > "$dir/controller" 2>/dev/null
}

# ===== Configured sensors without a reading (#21) =====
# A sensor that gives no reading cannot drive the fan curve, so a fan whose
# only source is missing stays at Idle Speed (or Min Speed for an unreadable
# CPU file, which counts as 0 °C) and looks like a cool machine.
# Seconds a sensor may stay unread before a warning: long enough for a tool
# that the boot installs after the loop starts.
fcp_missing_grace_seconds=60

# Sensor -> when it was first unread in its current stretch. Each sensor has
# its own clock, so sensors failing on alternate rounds never add up to a
# warning none of them earned.
declare -gA fcp_missing_since=()
fcp_missing_overdue=()

# Records this round's unread sensors (the arguments after the time), forgets
# any that read again, and sets fcp_missing_overdue to those unread for the
# whole grace period. Call it in the loop's own shell, not in $(...): its
# state lives in these globals.
fcp_track_missing() {
  local now="$1" sensor start
  shift
  local -A since=()
  fcp_missing_overdue=()
  for sensor in "$@"; do
    start=${fcp_missing_since[$sensor]:-$now}
    since[$sensor]=$start
    (( now - start >= fcp_missing_grace_seconds )) && fcp_missing_overdue+=("$sensor")
  done
  fcp_missing_since=()
  for sensor in "${!since[@]}"; do
    fcp_missing_since[$sensor]=${since[$sensor]}
  done
}

# One Unraid notification per fan per boot, naming the sensors given after
# the flag. The flag lives on tmpfs; without one every tick would notify
# again, so no flag means no notification. A failed notification drops the
# flag, so the next tick tries again. A sensor that keeps dropping in and out
# warns only once.
fcp_notify_missing() {
  local name="$1" flag="$2" sensors
  shift 2
  printf -v sensors '%s, ' "$@"
  [[ -e "$flag" ]] && return 0
  fcp_alerts_enabled || return 0
  touch "$flag" 2>/dev/null || return 0
  fcp_notify -i warning -s "Fan $name has no reading from a configured sensor" \
    -d "No reading for at least $fcp_missing_grace_seconds seconds from: ${sensors%, }. The fan cannot react to these sensors while they are unread, and stays at its Idle or Min Speed when no other source has a reading." \
    || rm -f "$flag"
}

# ===== Configured sensors that never change =====
# Some firmware fills a temperature register with a fixed value instead of a
# measurement; ACPI thermal zones reading 27.8 °C (3010 deci-kelvin) are a
# common case. Such a sensor reads, so the missing-sensor warning above never
# sees it, but a fan curve on it never moves. A CPU or aux sensor of a fan is
# taken for one when its reading, in the whole degrees the loop reads, has
# not changed at all for fcp_frozen_window_seconds of this loop's own
# readings, while another source of the same fan moved by fcp_frozen_swing
# degrees or more in that time. Any change ends the stretch. A placeholder
# never changes, so a long window only delays the conclusion, while a real
# sensor can hold one whole degree for most of a day: on a NAS logged every
# 10 s for 31 days, two NVMe drives held one reading for up to 19.6 hours
# while the CPU moved by 10 degrees or more, so a 6-hour window took them for
# frozen again and again; 2 days never did. The swing keeps a steady sensor
# in a steady machine from counting. The conclusion is only shown and, by the
# fan's "Frozen Sensors" switch (frozen_notify=0 in its cfg), notified: fan
# control is unchanged.
fcp_frozen_window_seconds=172800
fcp_frozen_swing=10

# Source -> "VALUE|SINCE|LAST": the reading of its current unchanged stretch,
# when that began, and when it was last read. "SOURCE>OTHER" -> "LO|HI": how
# far another source of the fan moved during that stretch.
declare -gA fcp_frozen_run=() fcp_frozen_range=()
# This round's conclusions, "SOURCE|VALUE|SINCE|LAST|OTHER|LO|HI".
fcp_frozen_found=()

# The loop's clock for this tracking, in whole seconds (fcp_frozen_now).
fcp_frozen_clock() {
  printf -v fcp_frozen_now '%(%s)T' -1
}

# How long a source may go unread before its stretch starts over
# (fcp_frozen_gap_seconds): two rounds, where a round is the interval's
# sleep plus what this round took before tracking (WORK seconds: reading
# the sensors, writing the controller and the 4 s it waits for the fan,
# checking the fan). A source of a running loop is read once a round, so a
# longer gap means the loop was not reading: stopped, restarted after a
# while, or the machine was suspended.
fcp_frozen_gap() {
  fcp_frozen_gap_seconds=$(( 2 * ($1 + $2) ))
}

# Records one round of readings and sets fcp_frozen_found. The arguments after
# the time and the gap are "SOURCE|TEMP|WATCHED" readings: every source that
# gave one (cpu, each aux sensor, disk:<group>), WATCHED being 1 for the
# sensors that can be judged (CPU and aux). A source read again only after
# more than gap seconds starts over: the loop was not running in between. Call
# it in the loop's own shell, not in $(...): its state lives in these globals.
fcp_track_frozen() {
  local now="$1" gap="$2" reading src temp watched other value since last lo hi key best span
  shift 2
  local -A temps=() judged=()
  fcp_frozen_found=()
  for reading in "$@"; do
    IFS='|' read -r src temp watched <<< "$reading"
    [[ "$temp" =~ ^[0-9]+$ ]] || continue
    # fcp_clamp_temp raises anything colder to the floor (0 °C), so a reading
    # there says only "this cold or colder": it may hide a sensor that moved
    # from -9 to -1 °C. It is neither judged nor taken as evidence.
    (( temp <= ${fcp_temp_floor:-0} )) && continue
    temps[$src]=$temp
    [[ "$watched" == 1 ]] && judged[$src]=1
  done
  for src in "${!judged[@]}"; do
    temp=${temps[$src]}
    IFS='|' read -r value since last <<< "${fcp_frozen_run[$src]:-}"
    if [[ "$value" != "$temp" ]] || (( now - last > gap )); then
      value=$temp since=$now
      for key in "${!fcp_frozen_range[@]}"; do
        [[ "$key" == "$src>"* ]] && unset 'fcp_frozen_range[$key]'
      done
    fi
    fcp_frozen_run[$src]="$value|$since|$now"
    best=""
    for other in "${!temps[@]}"; do
      [[ "$other" == "$src" ]] && continue
      IFS='|' read -r lo hi <<< "${fcp_frozen_range[$src>$other]:-}"
      temp=${temps[$other]}
      [[ -z "$lo" ]] || (( temp < lo )) && lo=$temp
      [[ -z "$hi" ]] || (( temp > hi )) && hi=$temp
      fcp_frozen_range[$src>$other]="$lo|$hi"
    done
    (( now - since >= fcp_frozen_window_seconds )) || continue
    # The source that moved the most is the one named.
    span=$(( fcp_frozen_swing - 1 ))
    for key in "${!fcp_frozen_range[@]}"; do
      [[ "$key" == "$src>"* ]] || continue
      IFS='|' read -r lo hi <<< "${fcp_frozen_range[$key]}"
      (( hi - lo > span )) || continue
      span=$(( hi - lo ))
      best="${key#"$src>"}|$lo|$hi"
    done
    [[ -n "$best" ]] && fcp_frozen_found+=("$src|$value|$since|$now|$best")
  done
  # A source not read for longer than the gap starts over anyway.
  for src in "${!fcp_frozen_run[@]}"; do
    IFS='|' read -r value since last <<< "${fcp_frozen_run[$src]}"
    (( now - last > gap )) || continue
    unset 'fcp_frozen_run[$src]'
    for key in "${!fcp_frozen_range[@]}"; do
      [[ "$key" == "$src>"* ]] && unset 'fcp_frozen_range[$key]'
    done
  done
}

# Each fan's frozen-sensor files, one directory for all: KIND is "state"
# (the tracking), "found" (the conclusions, for the settings page) or "sent"
# (the warnings already sent). A fan name holds only letters, digits, "_"
# and "-", never ".", so no fan's file can be another fan's: "frozen_state_Bay"
# was both fan Bay's state and fan state_Bay's conclusions.
fcp_frozen_dir="${fcp_frozen_dir:-/var/tmp/fanctrlplus2/frozen}"
fcp_frozen_path() {
  printf '%s/%s.%s' "$fcp_frozen_dir" "$1" "$2"
}

# The tracking survives a loop restart (applying settings restarts every
# loop) in a RAM file: "id|SUM", "run|SOURCE|VALUE|SINCE|LAST" and
# "range|SOURCE>OTHER|LO|HI". The id (the second argument of save and load)
# is fcp_frozen_identity of which sensors and disks the fan is set to read,
# computed once per loop start: a stretch recorded for other ones says
# nothing about these, so it is not carried over.
fcp_frozen_identity() {
  local sum
  sum=$(printf '%s' "$1" | cksum)
  printf '%s' "${sum%% *}"
}

fcp_frozen_save() {
  local file="$1" key tmp="${1}.tmp.$$"
  {
    printf 'id|%s\n' "${2:-}"
    for key in "${!fcp_frozen_run[@]}"; do printf 'run|%s|%s\n' "$key" "${fcp_frozen_run[$key]}"; done
    for key in "${!fcp_frozen_range[@]}"; do printf 'range|%s|%s\n' "$key" "${fcp_frozen_range[$key]}"; done
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null
}

fcp_frozen_load() {
  local file="$1" kind key rest id
  fcp_frozen_run=()
  fcp_frozen_range=()
  [[ -f "$file" ]] || return 0
  id=${2:-}
  [[ -n "$id" ]] && grep -qxF -- "id|$id" "$file" 2>/dev/null || return 0
  while IFS='|' read -r kind key rest; do
    case "$kind" in
      run)   [[ "$rest" =~ ^[0-9]+\|[0-9]+\|[0-9]+$ ]] && fcp_frozen_run[$key]=$rest ;;
      range) [[ "$rest" =~ ^[0-9]+\|[0-9]+$ ]] && fcp_frozen_range[$key]=$rest ;;
    esac
  done < "$file"
}

# The conclusions, one fcp_frozen_found entry per line, for the settings page.
# The CPU sensor is written as "cpu:PATH", the sensor this loop read: the page
# shows a conclusion only beside the sensor it is about, not beside another
# CPU sensor chosen since.
fcp_frozen_publish() {
  local file="$1" tmp="${1}.tmp.$$" found
  {
    for found in "${fcp_frozen_found[@]}"; do
      [[ "$found" == cpu\|* ]] && found="cpu:${cpu_sensor:-}${found#cpu}"
      printf '%s\n' "$found"
    done
  } > "$tmp" 2>/dev/null
  mv -f "$tmp" "$file" 2>/dev/null
}

# A source key as a notification names it.
fcp_frozen_label() {
  case "$1" in
    cpu)    printf 'the CPU sensor %s' "${cpu_sensor:-}" ;;
    disk:*) history_source_label "$1" ;;
    *)      printf '%s' "$1" ;;
  esac
}

fcp_frozen_alerts_enabled() {
  (unset frozen_notify; source "${cfg_file:-}" >/dev/null 2>&1; [[ "${frozen_notify:-1}" != 0 ]])
}

# One Unraid warning per fan for the sensors it has not warned about yet
# this boot, all of them in one. Unraid's notify names its archive file after
# the event and the second, and when that file exists it returns success
# without sending, so a second warning with the same event in the same second
# is lost. The event is this fan's own, "FanCtrl Plus 2 frozen sensor NAME":
# none of this fan's other alerts share it, and neither does another fan's
# warning, except that notify turns "-" and spaces into "_" in the file name:
# fans Bay-1 and Bay_1 would share it. The page only saves names of letters,
# digits and "_"; only a restored backup can hold a "-". The sent list
# names the sensors already warned about; only a send that succeeded adds
# to it.
# The send runs in the background: notify may take up to its 30 s timeout,
# and the next temperature read and PWM write must not wait for it. A fan's
# sends start at least fcp_frozen_retry_seconds apart, longer than that
# timeout, so two never overlap, and a set of sensors is tried at most
# fcp_frozen_notify_tries times per loop start. The settings page shows the
# conclusion whether or not the warning got through.
# The send is its own bash, not a subshell of the loop: a subshell keeps the
# loop's command line, so the pkill -f that ends the loops on Apply
# (fanctrlplus2.end_loops) ended it mid-send, after notify had gone out but
# before the sent list was written, and the restarted loop sent it again.
fcp_frozen_notify_tries=3
fcp_frozen_retry_seconds=600
fcp_frozen_tried="" fcp_frozen_tries=0 fcp_frozen_next_try=0

fcp_notify_frozen() {
  local name="$1" sent="$2" now="$3" found src value since last other lo hi key
  local -a keys=() lines=()
  shift 3
  for found in "$@"; do
    IFS='|' read -r src value since last other lo hi <<< "$found"
    # The key names the physical sensor: "cpu" alone would stay listed
    # after the fan is pointed at another CPU sensor.
    key=$src
    [[ "$src" == cpu ]] && key="cpu:${cpu_sensor:-}"
    grep -qxF -- "$key" "$sent" 2>/dev/null && continue
    keys+=("$key")
    lines+=("$(fcp_frozen_label "$src") has read $value °C for $(( (last - since) / 3600 )) hours while $(fcp_frozen_label "$other") varied $lo–$hi °C.")
  done
  (( ${#keys[@]} )) || return 0
  fcp_frozen_alerts_enabled || return 0
  touch "$sent" 2>/dev/null || return 0
  if [[ "${keys[*]}" != "$fcp_frozen_tried" ]]; then
    fcp_frozen_tried="${keys[*]}" fcp_frozen_tries=0
  fi
  (( fcp_frozen_tries < fcp_frozen_notify_tries && now >= fcp_frozen_next_try )) || return 0
  fcp_frozen_tries=$(( fcp_frozen_tries + 1 ))
  fcp_frozen_next_try=$(( now + fcp_frozen_retry_seconds ))
  fcp_notify_bin=$fcp_notify_bin fcp_notify_event="FanCtrl Plus 2 frozen sensor $name" \
    bash -c "$(declare -f fcp_notify)"'
      sent=$1 subject=$2 details=$3; shift 3
      fcp_notify -i warning -s "$subject" -d "$details" && printf "%s\n" "$@" >> "$sent"' \
    fcp-frozen-send "$sent" "Fan $name has a temperature sensor that does not change" \
    "${lines[*]} A sensor that never changes may report a fixed value rather than a measurement. Fan control is unchanged; pick another sensor for this fan, ex. the CPU package or a board System sensor." \
    "${keys[@]}" &
}
