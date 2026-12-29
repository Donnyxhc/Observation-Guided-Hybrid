#!/usr/bin/env bash
# Full composite-unseen suite, two seeds by default; native tools, with recordings.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
HEXA_PY="${HEXA_PY:-$ROOT/.venvs/hexashell/bin/python}"
SEEDS="${SEEDS:-1 2}"
SPLIT="${SPLIT:-target}"
SKILLS="${SKILLS:-false}"
[[ "$SPLIT" =~ ^(target|pretrain|pretrain50)$ ]] || { echo '无效的 SPLIT' >&2; exit 2; }
[[ "$SKILLS" == true || "$SKILLS" == false ]] || { echo 'SKILLS 必须为 true 或 false' >&2; exit 2; }
read -r -a seed_list <<< "$SEEDS"
((${#seed_list[@]})) || { echo 'SEEDS 不能为空' >&2; exit 2; }
for seed in "${seed_list[@]}"; do
    [[ "$seed" =~ ^[0-9]+$ ]] || { echo "无效的 seed: $seed" >&2; exit 2; }
done
# Generate the suite from the same registry used by the native runner.
task_text=$("$HEXA_PY" -c 'from hexashell.benches.robocasa.protocol import TASKS; print("\n".join(t for t, _ in TASKS["composite_unseen"]))')
mapfile -t tasks <<< "$task_text"
total=$((${#tasks[@]} * ${#seed_list[@]}))
printf 'composite_unseen: %s 个任务 × %s 个 seed = %s 条；split=%s；skills=%s\n' \
    "${#tasks[@]}" "${#seed_list[@]}" "$total" "$SPLIT" "$SKILLS"
if [[ "${DRY_RUN:-0}" == 1 ]]; then
    for task in "${tasks[@]}"; do
        for seed in "${seed_list[@]}"; do printf '%s seed=%s\n' "$task" "$seed"; done
    done
    exit 0
fi

PLANNER_ENV="${PLANNER_ENV:-/home/qg/data/python_project/brain/PyRUA-Lean/configs/robocasa-rldx.local.env}"
if [[ -f "$PLANNER_ENV" ]]; then
    set -a
    source "$PLANNER_ENV"
    set +a
fi
: "${PLANNER_BASE_URL:?请设置 PLANNER_BASE_URL（包含 /v1）}"
if [[ -n "${PLANNER_EXTRA_BODY:-}" && "$PLANNER_EXTRA_BODY" != '{}' ]]; then
    echo '原生 HexaShell 不支持 PLANNER_EXTRA_BODY，请先核对接口配置。' >&2
    exit 2
fi
if [[ -z "${RELAY_API_KEY:-}" ]]; then
    if [[ -n "${OPENAI_API_KEY:-}" ]]; then
        RELAY_API_KEY="$OPENAI_API_KEY"
    else
        read -r -s -p '请输入中转站 API key: ' RELAY_API_KEY
        printf '\n'
    fi
fi
export OPENAI_API_KEY="$RELAY_API_KEY"
export MUJOCO_GL=egl PYOPENGL_PLATFORM=egl
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 NO_ALBUMENTATIONS_UPDATE=1
export HEXA_ROBOCASA_ASSETS="${HEXA_ROBOCASA_ASSETS:-${ROBOCASA_ASSETS_PATH:-/home/qg/data/python_project/robocasa/robocasa/models/assets}}"
export ROBOCASA_ASSETS_PATH="$HEXA_ROBOCASA_ASSETS"
unset CUDA_VISIBLE_DEVICES RLDX_RESET_SEED RLDX_ALLOW_RESET
CASA_PY="${CASA_PY:-/home/qg/miniconda3/envs/robocasa312/bin/python}"
[[ -x "$CASA_PY" && -d "$HEXA_ROBOCASA_ASSETS" ]] || {
    echo '请检查 CASA_PY 和 HEXA_ROBOCASA_ASSETS 路径。' >&2; exit 2;
}
command -v ffmpeg >/dev/null
sam_url="${HEXASHELL_SAM3_URL:-http://127.0.0.1:18300}"
if ! curl --noproxy '*' --max-time 10 -fsS "${sam_url%/}/health" >/dev/null; then
    echo 'SAM3 不可用；本机默认服务可先执行：bash scripts/sam3_service.sh start 0 18300' >&2
    exit 7
fi
mkdir -p "$ROOT/outputs"
skill_tag=without_skills
[[ "$SKILLS" == true ]] && skill_tag=with_skills
TEST_ROOT=$(mktemp -d "$ROOT/outputs/hexashell_unseen_${skill_tag}_$(TZ=Asia/Shanghai date +%Y%m%d-%H%M%S)_XXXXXX")
git rev-parse HEAD > "$TEST_ROOT/code_commit.txt"
git diff --binary > "$TEST_ROOT/code_changes.patch"
tar --exclude=__pycache__ -czf "$TEST_ROOT/source_snapshot.tar.gz" \
    hexashell prompts/robocasa skills/robocasa scripts/robocasa_unseen.sh scripts/summarize_tools8.py
cat > "$TEST_ROOT/simulator.env" <<'EOF'
export PYTHONHASHSEED=0
export MUJOCO_GL=egl
export PYOPENGL_PLATFORM=egl
EOF
printf 'task\tseed\tsplit\tskills\n' > "$TEST_ROOT/plan.tsv"
for task in "${tasks[@]}"; do
    for seed in "${seed_list[@]}"; do
        printf '%s\t%s\t%s\t%s\n' "$task" "$seed" "$SPLIT" "$SKILLS" >> "$TEST_ROOT/plan.tsv"
    done
done
printf 'task\tseed\tprocess_exit\n' > "$TEST_ROOT/process_status.tsv"
printf '输出目录：%s\n' "$TEST_ROOT"
index=0
for task in "${tasks[@]}"; do
    out_dir="$TEST_ROOT/$task"
    mkdir -p "$out_dir"
    for seed in "${seed_list[@]}"; do
        index=$((index + 1))
        printf '\n[%s/%s] %s seed=%s\n' "$index" "$total" "$task" "$seed"
        code=0
        "$HEXA_PY" -u -m hexashell.benches.run \
            --bench robocasa --task "$task" --seed "$seed" --split "$SPLIT" \
            --python "$CASA_PY" --env-file "$TEST_ROOT/simulator.env" --egl "${CUDA_DEVICE:-0}" \
            --record-video --out "$out_dir" \
            --set api=openai --set "model=${PLANNER_MODEL:-gpt-6.3-astra}" \
            --set "api_base=$PLANNER_BASE_URL" --set api_key_file= \
            --set reasoning_effort=xhigh --set "max_tokens=${OPENAI_MAX_TOKENS:-8192}" \
            --set max_turns=100 --set budget_s=7200 --set "skills=$SKILLS" --set ladder=false \
            --set script= --set "sam3_url=${sam_url%/}" \
            2>&1 | tee "$out_dir/host_s${seed}.log" || code=${PIPESTATUS[0]}
        printf '%s\t%s\t%s\n' "$task" "$seed" "$code" >> "$TEST_ROOT/process_status.tsv"
        # The native runner can return zero for failed episodes; use result.json for success.
        PYTHONPATH="$ROOT" "$HEXA_PY" scripts/summarize_tools8.py "$TEST_ROOT"
    done
done
printf '\n批次结束：计划 %s 条。以 summary.json 的实际记录及 result.json 为准。\n输出目录：%s\n' "$total" "$TEST_ROOT"
