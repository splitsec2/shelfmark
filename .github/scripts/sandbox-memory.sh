#!/bin/bash
# Throwaway: the e2e "real Chrome solves the challenge" test with the sandbox off and on,
# alternating, in a fresh container each time, while the container's memory is sampled.
set -uo pipefail
root=$PWD
results=$root/results
mkdir -p "$results"
cd tests/e2e/platform || exit 1

cat > sandbox-on.yml <<'EOF'
services:
  shelfmark:
    environment:
      BYPASS_BROWSER_SANDBOX: "true"
    security_opt:
      - seccomp=../../../compose/shelfmark-browser-seccomp.json
EOF

set -a
# shellcheck disable=SC1091
source env/full.env
set +a
base=(docker compose --env-file env/full.env -f docker-compose.e2e.yml)
"${base[@]}" build || exit 1

failed=0
for run in 1 2 3 4 5 6; do
    for variant in off on; do
        compose=("${base[@]}")
        [ "$variant" = on ] && compose+=(-f sandbox-on.yml)
        "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1
        sudo rm -rf .state
        mkdir -p .state/config .state/books .state/downloads .state/tmp
        "${compose[@]}" up -d --no-build >/dev/null 2>&1 || { echo "up failed"; failed=1; continue; }
        for _ in $(seq 1 60); do
            curl -fsS --max-time 5 http://localhost:8084/api/health >/dev/null 2>&1 && break
            sleep 2
        done
        sleep 30
        id=$(docker inspect e2e-shelfmark --format '{{.Id}}')
        rm -f /tmp/stop
        sudo python3 "$root/.github/scripts/sandbox-memory-sampler.py" "$id" /tmp/stop "$results/$variant-$run.json" &
        sampler=$!
        sleep 3
        (cd "$root" && E2E_PROFILE=full E2E_BASE_URL=http://localhost:8084 \
            E2E_BOOKS_DIR="$root/tests/e2e/platform/.state/books" \
            E2E_TMP_DIR="$root/tests/e2e/platform/.state/tmp" \
            uv run pytest tests/e2e/platform/suite -m platform -o addopts="--tb=short" \
            -k real_chrome_solves -q) >"$results/$variant-$run.log" 2>&1
        rc=$?
        touch /tmp/stop
        wait "$sampler"
        echo "run $run sandbox=$variant test_exit=$rc $(cat "$results/$variant-$run.json")"
        if [ "$rc" != 0 ]; then
            failed=1
            tail -20 "$results/$variant-$run.log"
            docker logs e2e-shelfmark 2>&1 | grep -iE 'sandbox|namespace|browser|bypass' | tail -15
        fi
        "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1
    done
done

python3 - "$results" <<'EOF' || failed=1
import json, statistics, sys
from pathlib import Path

folder = Path(sys.argv[1])
mb = 1024 * 1024
data = {v: [json.loads(p.read_text()) for p in sorted(folder.glob(f"{v}-*.json"))] for v in ("off", "on")}
bad = []
for variant, runs in data.items():
    expected = variant == "off"
    for n, run in enumerate(runs, 1):
        if run["no_sandbox"] != [expected]:
            bad.append(f"{variant}#{n}: --no-sandbox seen as {run['no_sandbox']}")
        if variant == "on" and run["renderer_isolated"] != [True]:
            bad.append(f"{variant}#{n}: renderer isolation {run['renderer_isolated']}")
print("SUMMARY metric | sandbox off median (min-max) | sandbox on median (min-max)")
rows = [
    ("idle container, MB", lambda r: r["baseline"]["used"] / mb),
    ("peak container, MB", lambda r: r["peak"]["used"] / mb),
    ("peak minus idle, MB", lambda r: (r["peak"]["used"] - r["baseline"]["used"]) / mb),
    ("peak anonymous, MB", lambda r: r["peak"]["anon"] / mb),
    ("peak kernel, MB", lambda r: r["peak"]["kernel"] / mb),
    ("peak browser PSS, MB", lambda r: r["peak"]["chrome_pss"] / mb),
    ("peak browser processes", lambda r: r["peak"]["chrome_procs"]),
    ("samples with a browser", lambda r: r["chrome_samples"]),
]
for name, get in rows:
    cells = []
    for variant in ("off", "on"):
        values = [get(r) for r in data[variant]]
        cells.append(f"{statistics.median(values):.0f} ({min(values):.0f}-{max(values):.0f})" if values else "no runs")
    print(f"SUMMARY {name} | {cells[0]} | {cells[1]}")
print("RUNS", {v: len(r) for v, r in data.items()})
for line in bad:
    print("INVALID", line)
sys.exit(1 if bad else 0)
EOF
exit "$failed"
