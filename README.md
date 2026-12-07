# ssd-bench

A small Linux toolkit for profiling SSD performance and watching drive health
in real time while the profile runs. No custom benchmarking logic: it wraps
[fio](https://github.com/axboe/fio), the industry-standard I/O tester, and
`smartctl` from smartmontools.

## What's in here

| Script | Purpose |
|---|---|
| `ssd_profile.sh` | Runs the standard fio workload matrix against one or more mounted filesystems and emits a side-by-side Markdown comparison report. |
| `ssd_watch.sh` | Live terminal table of NVMe temperature and read/write rates; health counters print once as a baseline, then only as `!!` event lines when they change. |
| `build_report.py` | Turns the raw fio JSON into the Markdown profile with workload-interpretation notes. |

## Requirements

- Linux, root (for direct-I/O benchmarks and SMART access)
- `fio`, `smartmontools` (`smartctl`), `util-linux` (`findmnt`, `lsblk`, `numfmt`)
- `python3` for the report generator
- Filesystems must be single-device (no multi-device btrfs/RAID arrays)

## Usage

```bash
# Profile one filesystem (defaults: 8G test file, 20s per test)
sudo ./ssd_profile.sh /home

# Profile two filesystems with a 4G file and 10s tests
sudo ./ssd_profile.sh -s 4G -r 10 /home /mnt/data

# Watch temperatures/throughput on all NVMe drives at 1s intervals
sudo ./ssd_watch.sh 1

# Watch a single drive while the profile runs
sudo ./ssd_watch.sh 1 /dev/nvme1n1
```

Mountpoints are enough - the backing block device and drive model are
auto-derived, and labels come from the model string. Results land in
`results/<timestamp>/` (gitignored): raw fio JSON per test, mount/temperature
context per drive, and `performance_profile.md`.

## Method and caveats

- Every test uses `direct=1` (page cache bypassed) and incompressible buffers
  (`refill_buffers=1`) so filesystem compression (e.g. btrfs zstd) cannot
  inflate numbers.
- The matrix covers what different workloads care about:
  - **Sequential 1M QD1** - large copies, media, game/asset loading
  - **4K QD1 latency** - boot, app launch, desktop responsiveness (the metric
    you *feel*)
  - **4K QD32** - databases, VMs, containers, parallel builds
- Results are measured *through each mount's real stack* (LUKS encryption,
  compression, etc.), i.e. what applications actually experience, not the raw
  drive ceiling.
- File-based, never raw-device, so it is safe on drives holding data. Short
  write runs stay inside the SLC write cache - sustained heavy writes settle
  lower on DRAM-less designs. For fresh-state numbers run `fstrim -v <mount>`
  before profiling, and let drives cool first: NVMe writes throttle when hot.
- `ssd_watch.sh` helps distinguish thermal throttling from capability: if
  TEMP hits 70C+ mid-run, write results are throttled, not representative.

## License

MIT - see [LICENSE](LICENSE).
