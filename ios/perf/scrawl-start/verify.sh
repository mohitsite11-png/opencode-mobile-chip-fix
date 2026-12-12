#!/bin/bash
set -euo pipefail
bash perf/scrawl-start/test.sh
SCRAWL_BENCH_PREWARM=1 bash perf/scrawl-start/run.sh
