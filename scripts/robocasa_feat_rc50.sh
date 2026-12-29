#!/usr/bin/env bash
# The full native RC50 registry; ten test seeds per task by default.
set -euo pipefail
MAIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUITE=rc50
export SEEDS="${SEEDS:-20 21 22 23 24 25 26 27 28 29}"
export PARALLEL="${PARALLEL:-5}"
exec bash "$MAIN_ROOT/scripts/robocasa_feat_unseen.sh"
