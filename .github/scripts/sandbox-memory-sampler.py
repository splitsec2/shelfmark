"""Throwaway: sample a container's memory until a stop file appears, then print the peaks."""

import json
import os
import sys
import time
from pathlib import Path

container_id, stop_file, out_file = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
cgroup = Path(f"/sys/fs/cgroup/system.slice/docker-{container_id}.scope")


def read(path):
    try:
        return Path(path).read_text(errors="ignore")
    except OSError:
        return ""


def stats():
    values = dict(line.split() for line in read(cgroup / "memory.stat").splitlines())
    current = int(read(cgroup / "memory.current") or 0)
    # What `docker stats` shows: usage without the reclaimable file cache.
    used = current - int(values.get("inactive_file", 0))
    return used, int(values.get("anon", 0)), int(values.get("kernel", 0))


def processes():
    found = []
    pids = read(cgroup / "cgroup.procs").split()
    for pid in pids:
        cmd = read(f"/proc/{pid}/cmdline").replace("\0", " ")
        rollup = read(f"/proc/{pid}/smaps_rollup")
        pss = next((int(line.split()[1]) * 1024 for line in rollup.splitlines() if line.startswith("Pss:")), 0)
        try:
            netns = os.readlink(f"/proc/{pid}/ns/net")
        except OSError:
            netns = ""
        found.append((pid, cmd, pss, netns))
    return found


peak = {"used": 0, "anon": 0, "kernel": 0, "chrome_pss": 0, "all_pss": 0, "chrome_procs": 0}
baseline = None
chrome_samples = 0
no_sandbox = set()
renderer_isolated = set()
app_netns = None
while True:
    used, anon, kernel = stats()
    procs = processes()
    if baseline is None:
        baseline = {"used": used, "anon": anon, "all_pss": sum(p[2] for p in procs)}
    app_netns = app_netns or next((p[3] for p in procs if "gunicorn" in p[1]), None)
    # Chrome rewrites some process titles, so match the program name and the process type.
    chrome = [p for p in procs if "chrom" in p[1].split(" --")[0].lower() or " --type=" in p[1]]
    for _pid, cmd, _pss, netns in chrome:
        program = (cmd.split() or [""])[0].rsplit("/", 1)[-1]
        if "--type=" not in cmd and program in {"chrome", "chromium"}:
            no_sandbox.add("--no-sandbox" in cmd)
        if "--type=renderer" in cmd and netns and app_netns:
            renderer_isolated.add(netns != app_netns)
    chrome_pss = sum(p[2] for p in chrome)
    chrome_samples += bool(chrome)
    for key, value in (
        ("used", used),
        ("anon", anon),
        ("kernel", kernel),
        ("chrome_pss", chrome_pss),
        ("all_pss", sum(p[2] for p in procs)),
        ("chrome_procs", len(chrome)),
    ):
        peak[key] = max(peak[key], value)
    if stop_file.exists():
        break
    time.sleep(0.1)

out_file.write_text(
    json.dumps(
        {
            "baseline": baseline,
            "peak": peak,
            "chrome_samples": chrome_samples,
            "no_sandbox": sorted(no_sandbox),
            "renderer_isolated": sorted(renderer_isolated),
        }
    )
)
