#!/usr/bin/env bash
# Local feat launcher; outputs and the shared Python environment may live elsewhere.
set -euo pipefail

LAUNCH_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHARED_ROOT="/home/qg/data/python_project/brain/HexaShell"
export HEXASHELL_FEAT_SOURCE_ROOT="${HEXASHELL_FEAT_SOURCE_ROOT:-$LAUNCH_ROOT}"
export HEXASHELL_FEAT_OUTPUT_ROOT="${HEXASHELL_FEAT_OUTPUT_ROOT:-$SHARED_ROOT/outputs}"
if [[ -x "$LAUNCH_ROOT/.venvs/hexashell/bin/python" ]]; then
    default_python="$LAUNCH_ROOT/.venvs/hexashell/bin/python"
else
    default_python="$SHARED_ROOT/.venvs/hexashell/bin/python"
fi
export HEXA_PY="${HEXA_PY:-$default_python}"
export CASA_PY="${CASA_PY:-/home/qg/miniconda3/envs/robocasa312/bin/python}"
export PYTHONPATH="$HEXASHELL_FEAT_SOURCE_ROOT${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONDONTWRITEBYTECODE=1
export SUITE="${SUITE:-composite_unseen}"
[[ "$SUITE" == composite_unseen || "$SUITE" == rc50 ]] || {
    echo 'SUITE 必须是 composite_unseen 或 rc50' >&2; exit 2;
}
export SEEDS="${SEEDS:-${SEED:-1}}"
read -r -a feat_seed_list <<< "$SEEDS"
((${#feat_seed_list[@]})) || { echo 'SEEDS 不能为空' >&2; exit 2; }
declare -A feat_seen_seeds=()
for feat_seed in "${feat_seed_list[@]}"; do
    [[ "$feat_seed" =~ ^[0-9]+$ ]] || { echo 'SEEDS 必须是空格分隔的非负整数' >&2; exit 2; }
    feat_seed=$((10#$feat_seed))
    [[ -z "${feat_seen_seeds[$feat_seed]:-}" ]] || { echo 'SEEDS 不能重复' >&2; exit 2; }
    feat_seen_seeds[$feat_seed]=1
done
export HEXASHELL_FEAT_EPISODES_PER_TASK="${#feat_seed_list[@]}"
if ((${#feat_seed_list[@]} == 1)); then
    export HEXASHELL_FEAT_SEED_TAG="s${feat_seed_list[0]}"
else
    export HEXASHELL_FEAT_SEED_TAG="s${feat_seed_list[0]}-${feat_seed_list[-1]}_n${#feat_seed_list[@]}"
fi
export SKILLS="${SKILLS:-false}"
export PARALLEL="${PARALLEL:-1}"
[[ "$PARALLEL" =~ ^([1-9]|1[0-6])$ ]] || { echo 'PARALLEL 必须为 1..16 的整数' >&2; exit 2; }
export SPLIT="${SPLIT:-target}"
export PLANNER_API="${PLANNER_API:-responses}"
export PLANNER_ENV="${PLANNER_ENV:-/dev/null}"
[[ "$PLANNER_API" == openai || "$PLANNER_API" == responses ]] || {
    echo 'PLANNER_API 必须是 openai 或 responses' >&2; exit 2;
}
export HEXASHELL_XIAOMI_ENDPOINT="${HEXASHELL_XIAOMI_ENDPOINT:-grpc://10.6.20.73:31528}"
export HEXASHELL_XIAOMI_PROTO_ROOT="${HEXASHELL_XIAOMI_PROTO_ROOT:-/home/qg/data/python_project/brain/tmp/lerobot/lerobot_distributed}"
export HEXASHELL_FEAT_PARALLEL_RUNNER="$LAUNCH_ROOT/scripts/robocasa_feat_parallel.py"

runner=$(mktemp /tmp/hexashell-feat-unseen-XXXXXX.sh)
trap 'rm -f "$runner"' EXIT
"$HEXA_PY" - "$runner" <<'PY'
import os
from pathlib import Path
import sys

source = Path(os.environ['HEXASHELL_FEAT_SOURCE_ROOT']) / 'scripts/robocasa_unseen.sh'
text = source.read_text()

def replace_once(old, new):
    global text
    if text.count(old) != 1:
        raise SystemExit(f'Feat runner changed; refusing to launch with an unverified replacement: {old}')
    text = text.replace(old, new, 1)

replace_once('ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"',
             'ROOT="${HEXASHELL_FEAT_SOURCE_ROOT:?}"')
replace_once('mkdir -p "$ROOT/outputs"', 'mkdir -p "$HEXASHELL_FEAT_OUTPUT_ROOT"')
# Include the launcher, scheduler and non-secret defaults in the experiment snapshot.
replace_once('hexashell prompts/robocasa skills/robocasa scripts/robocasa_unseen.sh scripts/summarize_tools8.py',
             'hexashell prompts/robocasa skills/robocasa config/benches.yml '
             'scripts/robocasa_unseen.sh scripts/summarize_tools8.py '
             'scripts/robocasa_feat_unseen.sh scripts/robocasa_feat_rc50.sh '
             'scripts/robocasa_feat_parallel.py scripts/check_xiaomi_vla.py monitor/monitor/gate.py')
replace_once('for t, _ in TASKS["composite_unseen"]',
             'for t, _ in (' + ('sum(TASKS.values(), ())' if os.environ['SUITE'] == 'rc50'
                                else 'TASKS["composite_unseen"]') + ')')
replace_once("printf 'composite_unseen:", "printf '" + os.environ['SUITE'] + ":")
replace_once('--set api=openai', '--set "api=${PLANNER_API:-openai}"')
replace_once('    out_dir="$TEST_ROOT/$task"',
             '    reply_limit=$("$HEXA_PY" -c \'import sys; from hexashell.benches.robocasa.protocol import REPLIES, task_set; print(REPLIES[task_set(sys.argv[1])])\' "$task")\n'
             '    out_dir="$TEST_ROOT/$task"')
replace_once('--set max_turns=100', '--set "max_turns=$reply_limit"')
replace_once('TEST_ROOT=$(mktemp -d "$ROOT/outputs/hexashell_unseen_${skill_tag}_$(TZ=Asia/Shanghai date +%Y%m%d-%H%M%S)_XXXXXX")',
             'TEST_ROOT=$(mktemp -d "$HEXASHELL_FEAT_OUTPUT_ROOT/hexashell_feat_xiaomi_${SUITE}_${skill_tag}_${HEXASHELL_FEAT_SEED_TAG}_$(TZ=Asia/Shanghai date +%Y%m%d-%H%M%S)_XXXXXX")\n'
             'printf "variant=feat_xiaomi\\nsource=%s\\nepisodes_per_task=%s\\nseeds=%s\\nxiaomi_endpoint=%s\\n" '
             '"$ROOT" "$HEXASHELL_FEAT_EPISODES_PER_TASK" "$SEEDS" "$RLDX_BACKEND_ENDPOINT" > "$TEST_ROOT/code_variant.txt"')
# Pin the selected Xiaomi endpoint AFTER the planner env is sourced.
replace_once(': "${PLANNER_BASE_URL:?请设置 PLANNER_BASE_URL（包含 /v1）}"',
             'export RLDX_BACKEND_ENDPOINT="$HEXASHELL_XIAOMI_ENDPOINT"\n'
             'export RLDX_POLICY_ROOT="$HEXASHELL_XIAOMI_PROTO_ROOT"\n'
             ': "${PLANNER_BASE_URL:?请设置 PLANNER_BASE_URL（包含 /v1）}"')
replace_once('command -v ffmpeg >/dev/null',
             'command -v ffmpeg >/dev/null\n"$CASA_PY" "$ROOT/scripts/check_xiaomi_vla.py"')
if int(os.environ['PARALLEL']) > 1:
    # Reuse the native runner's setup, preflight checks, plan and source snapshot.
    # Replace only the sequential loop; every child still runs the feat native episode.
    marker = '\nindex=0\nfor task in "${tasks[@]}"; do\n'
    if text.count(marker) != 1:
        raise SystemExit('Feat runner changed; parallel loop marker not unique')
    text = text.split(marker, 1)[0] + '''
cp "$HEXASHELL_FEAT_PARALLEL_RUNNER" "$TEST_ROOT/parallel_launcher.py"
"$HEXA_PY" "$HEXASHELL_FEAT_PARALLEL_RUNNER" \\
    --source "$ROOT" --out "$TEST_ROOT" --python "$HEXA_PY" --casa-python "$CASA_PY" \\
    --suite "$SUITE" \\
    --seeds "${seed_list[@]}" --parallel "$PARALLEL" --split "$SPLIT" --skills "$SKILLS" \\
    --gpu "${CUDA_DEVICE:-0}" --sam3-url "${sam_url%/}" \\
    --base-url "$PLANNER_BASE_URL" --model "${PLANNER_MODEL:-gpt-6.3-astra}" \\
    --max-tokens "${OPENAI_MAX_TOKENS:-8192}"
'''
Path(sys.argv[1]).write_text(text)
PY

bash "$runner"
