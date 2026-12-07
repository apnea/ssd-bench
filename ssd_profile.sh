#!/usr/bin/env bash
# ssd_profile.sh - SSD performance profile using fio
#
# Runs the standard workload matrix (sequential throughput + random 4K at
# QD1/QD32) against one or more mounted filesystems and emits a Markdown
# comparison report. File-based only: never writes to raw devices, so it is
# safe to run against filesystems holding data.
#
# Usage:
#   sudo ./ssd_profile.sh [options] [mountpoint ...]
#
# Options:
#   -s SIZE      fio test-file size per drive, e.g. 4G (default: 8G)
#   -r RUNTIME   seconds per individual test (default: 20)
#   -h, --help   show this help
#
# Arguments:
#   One or more MOUNTPOINTS to benchmark (default: /). The block device and
#   drive model are auto-derived from the mount; labels come from the model.
#   Only single-device filesystems are supported (no multi-device btrfs/RAID).
#
# Requirements: fio, smartmontools (smartctl), util-linux (findmnt/lsblk).
#
# Output: results/<timestamp>/ containing
#   - <label>.<test>.json  raw fio JSON per test
#   - <label>.env          mount/temperature context per drive
#   - performance_profile.md   side-by-side comparison + workload notes
#
# Method notes:
#   - direct=1 (bypasses page cache) and time_based runs
#   - refill_buffers=1 keeps test data incompressible so fs compression
#     (e.g. btrfs zstd) cannot inflate results
#   - results are measured through each mount's real stack (LUKS, compression,
#     etc.), i.e. what applications actually experience
#   - short write runs stay inside the SLC write cache; sustained-write
#     behaviour will settle lower on DRAM-less drives
#   - TRIM the filesystem (fstrim <mount>) before a run for fresh-state
#     numbers, and let hot drives cool first - NVMe writes throttle at high
#     temperature
set -euo pipefail

SIZE=8G
RUNTIME=20

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; [ "${1:-}" = err ] && exit 2 || exit 0; }
[ $# -gt 0 ] || set -- /
while [ $# -gt 0 ]; do
  case "$1" in
    -s) SIZE=$2; shift 2;;
    -r) RUNTIME=$2; shift 2;;
    -h|--help) usage;;
    -*) echo "unknown option: $1" >&2; usage err;;
    *)  break;;
  esac
done
MOUNTS=("$@")

for m in "${MOUNTS[@]}"; do
  mountpoint -q "$m" || { echo "not a mountpoint: $m" >&2; exit 1; }
done
command -v fio  >/dev/null || { echo "fio not found" >&2; exit 1; }
command -v smartctl >/dev/null || { echo "smartctl not found" >&2; exit 1; }

STAMP=$(date +%Y%m%d_%H%M%S)
OUTDIR="$(cd "$(dirname "$0")" && pwd)/results/$STAMP"
mkdir -p "$OUTDIR"

FIO_COMMON=(--direct=1 --ioengine=libaio --time_based=1 --randrepeat=0
            --refill_buffers=1 --output-format=json)

# resolve a mountpoint to its backing nvme/sata device, e.g. / -> nvme0n1
resolve_dev() {
  local src pk
  src=$(findmnt -no SOURCE "$1") || return 1
  src=${src%%\[*} # strip btrfs subvolume suffix: /dev/mapper/xx[/home] -> /dev/mapper/xx
  # walk the ancestor chain (handles dm-crypt, partitions) to the physical disk
  pk=$(lsblk -s -rno NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" {print $1; exit}')
  [ -n "$pk" ] && echo "$pk"
}

# short friendly label from the drive model
label_of() {
  local model
  model=$(smartctl -i "/dev/$1" 2>/dev/null | awk '/^(Model Number|Device Model):/ {$1=$2=""; sub(/^ +/,""); print; exit}')
  case "$model" in
    "" ) echo "unknown";;
    *PX600*|*P400*) echo "Goodram_${model:0:10}";;
    *MZVPV256*|*PM951*) echo "Samsung_PM951";;
    *) echo "$(echo "$model" | tr -dc 'A-Za-z0-9._-' | cut -c1-16)";;
  esac
}

temp_of() { smartctl -A "$1" 2>/dev/null | awk '/^Temperature:/ {print $2; exit}'; }

echo "=== SSD performance profile $(date) ==="
echo "Test file size: $SIZE, runtime per test: ${RUNTIME}s"

for DIR in "${MOUNTS[@]}"; do
  DEV=$(resolve_dev "$DIR") || { echo "SKIP: cannot resolve device for $DIR" >&2; continue; }
  LABEL=$(label_of "$DEV")
  echo
  echo "--- $LABEL ($DIR -> /dev/$DEV) ---"

  avail_kb=$(df --output=avail -k "$DIR" | tail -1 | tr -d ' ')
  need_kb=$(numfmt --from=iec "$SIZE" | awk '{print int($1/1024)*3}')
  if [ "$need_kb" -gt "$avail_kb" ]; then
    echo "SKIP: $LABEL needs ~$(numfmt --to=iec $((need_kb*1024))) free, has $(numfmt --to=iec $((avail_kb*1024)))" >&2
    continue
  fi

  { echo "label=$LABEL"; echo "dir=$DIR"; echo "dev=$DEV"
    echo "fstype=$(findmnt -no FSTYPE "$DIR")"
    echo "mount_opts=$(findmnt -no OPTIONS "$DIR")"
    echo "temp_before=$(temp_of "/dev/$DEV")"; } > "$OUTDIR/$LABEL.env"

  TESTFILE="$DIR/.fio_profile_data"

  # Prefill the test file with incompressible random data (defeats fs compression)
  fio --name=precond --filename="$TESTFILE" --rw=write --bs=1M --direct=1 \
      --ioengine=libaio --iodepth=16 --size="$SIZE" --output=/dev/null

  run_test() { # name extra-args...
    local name=$1; shift
    fio --name="$name" --filename="$TESTFILE" --runtime="$RUNTIME" \
        --size="$SIZE" "${FIO_COMMON[@]}" "$@" \
        > "$OUTDIR/$LABEL.$name.json" 2>"$OUTDIR/$LABEL.$name.err"
    echo "  $name done (temp: $(temp_of "/dev/$DEV")C)"
  }

  run_test seq_read_1M_qd1    --rw=read        --bs=1M --iodepth=1
  run_test rand_read_4k_qd1   --rw=randread    --bs=4k --iodepth=1
  run_test rand_read_4k_qd32  --rw=randread    --bs=4k --iodepth=32
  run_test seq_write_1M_qd1   --rw=write       --bs=1M --iodepth=1 --unlink=1
  run_test rand_write_4k_qd1  --rw=randwrite   --bs=4k --iodepth=1 --unlink=1
  run_test rand_write_4k_qd32 --rw=randwrite   --bs=4k --iodepth=32 --unlink=1

  echo "temp_after=$(temp_of "/dev/$DEV")" >> "$OUTDIR/$LABEL.env"
  rm -f "$TESTFILE"
done

echo
echo "=== Generating report ==="
python3 "$(dirname "$0")/build_report.py" "$OUTDIR"
echo "Report: $OUTDIR/performance_profile.md"
