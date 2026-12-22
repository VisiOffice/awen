#!/usr/bin/env python3
"""Sample a running desktop app and its children, or record a no-app baseline.

Example: python3 scripts/measure-linux-idle.py --pid 1234 --seconds 900 > awen.csv
Repeat without --pid for a matched baseline. Battery readings cover the entire
laptop. Hold brightness, power profile, network and other workloads constant.
Use an unplugged laptop and alternate the order of multiple trials. For a
long-running memory sample use --seconds 28800 --interval 60.
"""

import argparse
import csv
import os
from pathlib import Path
import sys
import time

PROC = Path("/proc")
TICKS = os.sysconf("SC_CLK_TCK")


def battery_energy():
    """Return remaining Wh only when all batteries are discharging."""
    batteries = list(Path("/sys/class/power_supply").glob("BAT*"))
    try:
        if not batteries or any((b / "status").read_text().strip() != "Discharging"
                                for b in batteries):
            return None
        return sum(int((b / "energy_now").read_text()) for b in batteries) / 1e6
    except OSError:
        return None


def process_tree(root):
    pending = [root]
    seen = set()
    while pending:
        pid = pending.pop()
        if pid in seen:
            continue
        seen.add(pid)
        yield pid
        for children in (PROC / str(pid) / "task").glob("*/children"):
            try:
                pending.extend(map(int, children.read_text().split()))
            except (FileNotFoundError, ProcessLookupError):
                continue


def gpu_clients(directory):
    """Per-engine runtime where a DRM driver exports it, deduplicated by client."""
    counters = {}
    for entry in (directory / "fdinfo").glob("*"):
        try:
            if not os.readlink(directory / "fd" / entry.name).startswith("/dev/dri/"):
                continue
            fields = dict(line.split(":", 1) for line in entry.read_text().splitlines()
                          if ":" in line)
        except OSError:
            continue
        if "drm-client-id" not in fields:
            continue
        device = fields.get("drm-pdev", fields.get("drm-driver"))
        for field, value in fields.items():
            if field.startswith("drm-engine-") and value.endswith(" ns"):
                counters[device, fields["drm-client-id"], field] = int(value.split()[0])
    return counters


def sample(root):
    ticks, switches, engines = {}, {}, {}
    pss = 0
    for pid in process_tree(root):
        directory = PROC / str(pid)
        try:
            fields = (directory / "stat").read_text().rsplit(")", 1)[1].split()
            if fields[0] == "Z":
                continue
            # Include process start time so reused PIDs do not alias.
            ticks[pid, fields[19]] = int(fields[11]) + int(fields[12])
            engines.update(gpu_clients(directory))
            for line in (directory / "smaps_rollup").read_text().splitlines():
                if line.startswith("Pss:"):
                    pss += int(line.split()[1])
            for status in (directory / "task").glob("*/status"):
                try:
                    for line in status.read_text().splitlines():
                        if line.startswith("voluntary_ctxt_switches:"):
                            switches[pid, status.parent.name] = int(line.split()[1])
                except (FileNotFoundError, ProcessLookupError):
                    continue
        except (FileNotFoundError, ProcessLookupError):
            if pid == root:
                raise SystemExit("Target exited during sampling.")
    if not any(pid == root for pid, _ in ticks):
        raise SystemExit("Target is no longer running.")
    return ticks, switches, engines, round(pss * 1024 / 1e6, 2)


def delta(before, after):
    # Short-lived tasks that exit between samples can be missed.
    return sum(max(0, value - before.get(key, 0)) for key, value in after.items())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pid", type=int, help="main app PID, omit for battery baseline")
    parser.add_argument("--seconds", type=int, default=900)
    parser.add_argument("--interval", type=int, default=5)
    args = parser.parse_args()
    if args.seconds < 1 or args.interval < 1 or (args.pid is not None and args.pid < 1):
        parser.error("Use positive values.")

    start_wh = battery_energy()
    if start_wh is None:
        if not args.pid:
            parser.error("No discharging battery with readable energy. Cannot run baseline.")
        print("Battery data unavailable. Recording process metrics only.", file=sys.stderr)
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["elapsed_s", "processes", "pss_MB", "one_core_percent",
                  "voluntary_switches_per_s", "gpu_engine_ms", "laptop_remaining_Wh"])
    start = time.monotonic()
    previous = None
    target = 0
    while True:
        now = time.monotonic()
        energy = battery_energy()
        if energy is None:
            start_wh = None
        count = pss = cpu = switches = gpu = ""
        if args.pid:
            ticks, counts, engines, pss = sample(args.pid)
            count = len(ticks)
            if previous:
                last, old_ticks, old_counts, old_engines = previous
                cpu = round(100 * delta(old_ticks, ticks) / TICKS / (now - last), 3)
                switches = round(delta(old_counts, counts) / (now - last), 2)
                if engines and old_engines:
                    gpu = round(delta(old_engines, engines) / 1e6, 3)
            previous = now, ticks, counts, engines
        out.writerow([round(now - start, 3), count, pss, cpu, switches, gpu, energy])
        sys.stdout.flush()
        if target >= args.seconds:
            break
        target = min(args.seconds, target + args.interval)
        time.sleep(max(0, start + target - time.monotonic()))
    if start_wh is not None and energy < start_wh:
        print(f"Whole laptop averaged {(start_wh - energy) * 3600 / (now - start):.2f} W",
              file=sys.stderr)
    else:
        print("No continuous measurable discharge. No watt result.", file=sys.stderr)


if __name__ == "__main__":
    main()
