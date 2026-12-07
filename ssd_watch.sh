#!/usr/bin/env bash
# ssd_watch.sh - continuously poll NVMe SMART/health via smartctl.
#
# Table shows the live numbers only: temperature and current read/write rates.
# Health counters (%USED, SPARE, MED_ERR, ERRLOG, UNSAFE_SD, CRIT) are printed
# once as a baseline at startup, then ONLY as "!!" event lines when they change
# - a jump mid-run is a hardware-event signal, not noise.
#
# Usage:
#   sudo ./ssd_watch.sh [options] [interval] [device ...]
#
# Options:
#   -h, --help   show this help
#
# Arguments:
#   interval    seconds between polls (default: 2)
#   device      NVMe devices to watch (default: all /dev/nvme*n1)
#
# Requirements: smartmontools (smartctl). Run as root.
#
# Output: fixed-width table on stdout; warnings on stderr; full per-poll data
# logged to results/ssd_watch_<timestamp>.csv for later plotting.
#
# Example: watch a single drive at 1s intervals while a benchmark runs
#   sudo ./ssd_watch.sh 1 /dev/nvme1n1

set -u

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

INTERVAL=2
DEVICES=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage;;
    -*) echo "unknown option: $1" >&2; usage;;
    *)  if [ -z "${DEVICES[*]}" ] && [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
          INTERVAL=$1
        else
          DEVICES+=("$1")
        fi;;
  esac
  shift
done
[ ${#DEVICES[@]} -eq 0 ] && DEVICES=(/dev/nvme*n1)
[ -e "${DEVICES[0]}" ] || { echo "no NVMe devices found" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || { echo "run with sudo (smartctl needs it)" >&2; exit 1; }
command -v smartctl >/dev/null || { echo "smartctl not found" >&2; exit 1; }

OUTDIR="$(cd "$(dirname "$0")" && pwd)/results"
mkdir -p "$OUTDIR"
CSV="$OUTDIR/ssd_watch_$(date +%Y%m%d_%H%M%S).csv"
echo "timestamp,model,device,temp_c,pct_used,avail_spare,du_read,du_written,crit_warn,mbps_read,mbps_written" > "$CSV"

HEADER_FMT='%-9s %-9s %-9s %5s %9s %9s\n'
ROW_FMT='%-9s %-9s %-9s %5s %9s %9s\n'
print_header() { printf "$HEADER_FMT" TIME MODEL DEV TEMP R_MB/s W_MB/s; }

# watched health fields (key|smartctl-regex|display-label)
FIELDS=(
  "temp|^Temperature:"
  "pct_used|^Percentage Used:|%USED"
  "spare|^Available Spare:|SPARE"
  "media_err|^Media and Data Integrity Errors:|MED_ERR"
  "err_log|^Error Information Log Entries:|ERRLOG"
  "unsafe_sd|^Unsafe Shutdowns:|UNSAFE_SD"
  "du_read|^Data Units Read:"
  "du_written|^Data Units Written:"
  "crit_warn|^Critical Warning:|CRIT"
)
HEALTH_KEYS=(pct_used spare media_err err_log unsafe_sd crit_warn)
declare -A HEALTH_LABEL=([pct_used]=%USED [spare]=SPARE [media_err]=MED_ERR [err_log]=ERRLOG [unsafe_sd]=UNSAFE_SD [crit_warn]=CRIT)

declare -A PREV RATE_N NAME SEEN
ROW_COUNT=0

# friendly model name per device (from smartctl identity)
for dev in "${DEVICES[@]}"; do
  model=$(smartctl -i "$dev" 2>/dev/null | awk '/^(Model Number|Device Model):/ {$1=$2=""; sub(/^ +/,""); print; exit}')
  case "$model" in
    *PX600*)  n="PX600";;
    *MZVPV256*|*PM951*) n="PM951";;
    *MZVL[0-9]*|*980*)  n="Samsung980";;
    *) n="${model:0:10}";;
  esac
  NAME[$dev]="${n:-unknown}"
done

poll() {
  local dev=$1 short key val now ts
  short=$(basename "$dev")
  ts=$(date +%T)
  now=$(date +%s)

  # fetch once per device per poll
  local out; out=$(smartctl -A "$dev" 2>/dev/null)
  [ -z "$out" ] && { echo "$ts $short: smartctl returned nothing" >&2; return; }

  local -A CUR=()
  for spec in "${FIELDS[@]}"; do
    key="${spec%%|*}"
    # take first numeric token on the matching line: 45 Celsius, 12,345,678
    # [87.2 TB], 99%, 0x00 -> 45 / 12345678 / 99 / 0x00
    val=$(awk -v re="${spec#*|}" '$0 ~ re {
      for (i = 2; i <= NF; i++)
        if ($i ~ /^0x[0-9A-Fa-f]+$/ || $i ~ /^[0-9][0-9,]*%?$/) {
          gsub(/,|%/, "", $i); print $i; exit
        }
    }' <<<"$out")
    CUR[$key]=${val:-NA}
  done

  # MB/s rates since last poll (1 data unit = 512,000 bytes)
  local rb=0 wb=0
  for pair in "du_read:rb" "du_written:wb"; do
    key="${pair%%:*}"; local var="${pair#*:}"
    if [ -n "${PREV[$short.$key]:-}" ] && [ "$now" -gt "${RATE_N[$short]:-0}" ]; then
      local d=$(( CUR[$key] - PREV[$short.$key] ))
      local dt=$(( now - RATE_N[$short] ))
      printf -v "$var" '%d' $(( d * 512000 / 1024 / 1024 / dt ))
    fi
  done
  RATE_N[$short]=$now

  # temperature, flagged when hot
  local t=${CUR[temp]}
  [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" -ge 70 ] && t="${t}!"

  printf "$ROW_FMT" "$ts" "${NAME[$dev]}" "$short" "$t" "$rb" "$wb"
  ROW_COUNT=$((ROW_COUNT + 1))
  [ $((ROW_COUNT % 10)) -eq 0 ] && print_header

  if [ -z "${SEEN[$short]:-}" ]; then
    # baseline: current health snapshot, no change events
    SEEN[$short]=1
    echo "   baseline ${NAME[$dev]}/$short: $(
      for k in "${HEALTH_KEYS[@]}"; do printf '%s=%s ' "${HEALTH_LABEL[$k]}" "${CUR[$k]}"; done)"
  else
    # event lines only when a health counter actually moves
    for k in "${HEALTH_KEYS[@]}"; do
      if [ "${PREV[$short.$k]:-}" != "${CUR[$k]}" ]; then
        echo "!! $ts ${NAME[$dev]}/$short: ${HEALTH_LABEL[$k]} ${PREV[$short.$k]:-NA}→${CUR[$k]}"
      fi
    done
  fi

  # stderr warnings
  if [ "${CUR[crit_warn]}" != "0x00" ]; then
    echo "$ts $short: *** CRITICAL WARNING ${CUR[crit_warn]} (0x01 spare low, 0x02 over-temp, 0x04 degraded, 0x08 read-only, 0x10 volatile-mem) ***" >&2
  fi
  if [[ "${CUR[temp]}" =~ ^[0-9]+$ ]] && [ "${CUR[temp]}" -ge 70 ]; then
    echo "$ts $short: *** ${CUR[temp]}°C — write throttling likely ***" >&2
  fi

  echo "$ts,${NAME[$dev]},$short,${CUR[temp]},${CUR[pct_used]},${CUR[spare]},${CUR[du_read]},${CUR[du_written]},${CUR[crit_warn]},$rb,$wb" >> "$CSV"

  for spec in "${FIELDS[@]}"; do
    PREV["$short.${spec%%|*}"]="${CUR[${spec%%|*}]}"
  done
}

echo "Watching: ${DEVICES[*]} every ${INTERVAL}s — CSV: $CSV  (Ctrl+C to stop)"
print_header
while true; do
  for dev in "${DEVICES[@]}"; do poll "$dev"; done
  sleep "$INTERVAL"
done
