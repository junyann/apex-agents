#!/bin/bash
#
# Robust evaluation pipeline: run all 480 tasks, then auto-retry
# environment/system failures (but NOT max-steps failures).
#
# Failure classification (based on trajectory.json):
#   - "error" status   → system/environment failure → RETRY
#   - no trajectory    → crashed before output       → RETRY
#   - no final_snapshot→ environment snapshot failed  → RETRY
#   - "failed" status with max_steps reached → model hit step limit → SKIP
#   - "completed" but no grades.json         → grading failed       → REGRADE only
#
# Usage:
#   ./run_all.sh                    # Full run + auto-retry
#   ./run_all.sh --retry-only       # Skip initial run, just retry failures
#   MAX_RETRIES=3 ./run_all.sh      # Custom retry rounds (default: 2)
#
# Worker limit: capped at 25 to avoid exhausting Docker's default IPv4 address
# pool (~30 /16 subnets). Each worker creates one Docker bridge network; running
# >28 concurrently causes "could not find an available IPv4 address pool" errors
# and silent NoExec failures. To raise the limit, configure default-address-pools
# in /etc/docker/daemon.json (e.g. {"base":"172.17.0.0/12","size":24}).
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIPELAGO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

START_TASK=0
END_TASK=479
NUM_WORKERS=25
BASE_PORT=8080
MAX_RETRIES="${MAX_RETRIES:-2}"

OUTPUT_BASE="${OUTPUT_BASE:-$SCRIPT_DIR/output}"
LOG_DIR="$OUTPUT_BASE/logs"
mkdir -p "$LOG_DIR"

RETRY_ONLY=false
if [[ "${1:-}" == "--retry-only" ]]; then
    RETRY_ONLY=true
fi

# ─── Helpers ──────────────────────────────────────────────────────────

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

# Classify a task result. Prints one of:
#   ok              - completed and graded
#   retry           - environment/system failure, should retry
#   max_steps       - hit step limit, do not retry
#   regrade         - completed but grading missing/failed
classify_task() {
    local task_idx="$1"
    local output_base="$2"

    # Find the task output directory
    local task_dir
    task_dir=$(find "$output_base" -maxdepth 1 -name "idx${task_idx}_*" -type d 2>/dev/null | head -1)

    if [[ -z "$task_dir" ]]; then
        echo "retry"  # No output dir at all - crashed early
        return
    fi

    local trajectory="$task_dir/trajectory.json"
    local final_snapshot="$task_dir/final_snapshot.zip"
    local grades="$task_dir/grades.json"

    # No trajectory = process crashed
    if [[ ! -f "$trajectory" ]]; then
        echo "retry"
        return
    fi

    # Read status from trajectory.json
    local status
    status=$(python3 -c "
import json, sys
try:
    with open('$trajectory') as f:
        print(json.load(f).get('status', 'unknown'))
except:
    print('unknown')
")

    case "$status" in
        completed)
            if [[ ! -f "$grades" ]]; then
                if [[ ! -f "$final_snapshot" ]]; then
                    echo "retry"  # Snapshot capture failed, can't regrade
                else
                    echo "regrade"  # Grading failed but snapshot available
                fi
            else
                echo "ok"
            fi
            ;;
        error)
            echo "retry"  # System/environment error
            ;;
        failed)
            # Check if it hit max steps by looking at the number of steps in usage
            local hit_max_steps
            hit_max_steps=$(python3 -c "
import json
try:
    with open('$trajectory') as f:
        data = json.load(f)
    usage = data.get('usage', {})
    step_log = usage.get('step_usage_log', [])
    max_steps = $MAX_STEPS
    # If step count >= max_steps, it hit the limit
    if len(step_log) >= max_steps:
        print('yes')
    else:
        print('no')
except:
    print('no')
")
            if [[ "$hit_max_steps" == "yes" ]]; then
                echo "max_steps"
            else
                echo "retry"  # Failed for other reason (e.g. fatal MCP error)
            fi
            ;;
        *)
            echo "retry"  # Unknown status
            ;;
    esac
}

# Read max_steps from agent config
MAX_STEPS=$(python3 -c "
import json
with open('$SCRIPT_DIR/agent_config.json') as f:
    print(json.load(f)['agent_config_values'].get('max_steps', 250))
")
log "Max steps from agent config: $MAX_STEPS"

# ─── Worker function ─────────────────────────────────────────────────

run_worker() {
    local worker_id="$1"
    shift
    local task_list=("$@")
    local port="$((BASE_PORT + worker_id))"
    local log_file="$LOG_DIR/worker_${port}.log"

    echo "[worker $worker_id] Starting on port $port, ${#task_list[@]} tasks" | tee -a "$log_file"

    for task_idx in "${task_list[@]}"; do
        echo "" | tee -a "$log_file"
        echo "============================================================" | tee -a "$log_file"
        echo "[worker $worker_id / port $port] Running task $task_idx" | tee -a "$log_file"
        echo "============================================================" | tee -a "$log_file"

        # Clean up old output for this task before retry
        local old_dir
        old_dir=$(find "$OUTPUT_BASE" -maxdepth 1 -name "idx${task_idx}_*" -type d 2>/dev/null | head -1)
        if [[ -n "$old_dir" ]]; then
            rm -rf "$old_dir"
        fi

        ENV_PORT="$port" \
        ENV_URL="http://localhost:$port" \
        EXAMPLE_DIR="$SCRIPT_DIR" \
        ENVIRONMENT_DIR="$ARCHIPELAGO_DIR/environment" \
        AGENTS_DIR="$ARCHIPELAGO_DIR/agents" \
        GRADING_DIR="$ARCHIPELAGO_DIR/grading" \
        ARCHIPELAGO_DIR="$ARCHIPELAGO_DIR" \
        OUTPUT_BASE="$OUTPUT_BASE" \
            bash "$SCRIPT_DIR/run.sh" "$task_idx" >> "$log_file" 2>&1 \
            && echo "[worker $worker_id] Task $task_idx: SUCCESS" | tee -a "$log_file" \
            || echo "[worker $worker_id] Task $task_idx: FAILED (exit $?)" | tee -a "$log_file"
    done

    echo "[worker $worker_id] All tasks done." | tee -a "$log_file"
}
export -f run_worker
export SCRIPT_DIR ARCHIPELAGO_DIR LOG_DIR OUTPUT_BASE BASE_PORT

# ─── Run tasks in parallel ───────────────────────────────────────────

run_tasks_parallel() {
    local label="$1"
    shift
    local task_list=("$@")
    local num_tasks=${#task_list[@]}

    if [[ $num_tasks -eq 0 ]]; then
        log "[$label] No tasks to run."
        return 0
    fi

    # Use fewer workers if we have fewer tasks
    local workers=$NUM_WORKERS
    if [[ $num_tasks -lt $workers ]]; then
        workers=$num_tasks
    fi

    log "============================================================"
    log "[$label] Running $num_tasks tasks with $workers workers"
    log "[$label] Tasks: ${task_list[*]}"
    log "============================================================"

    # Distribute tasks round-robin to workers
    local pids=()
    for ((w = 0; w < workers; w++)); do
        local worker_tasks=()
        for ((i = w; i < num_tasks; i += workers)); do
            worker_tasks+=("${task_list[$i]}")
        done
        if [[ ${#worker_tasks[@]} -gt 0 ]]; then
            run_worker "$w" "${worker_tasks[@]}" &
            pids+=($!)
            sleep 1
        fi
    done

    log "[$label] Launched ${#pids[@]} workers. Waiting..."

    local failed=0
    for i in "${!pids[@]}"; do
        if wait "${pids[$i]}"; then
            echo "[$label] Worker $i: completed"
        else
            echo "[$label] Worker $i: FAILED"
            failed=$((failed + 1))
        fi
    done

    log "[$label] All workers done. Failed workers: $failed"
    return 0
}

# ─── Classify all tasks and print summary ─────────────────────────────

classify_all_tasks() {
    local ok=0
    local retry_list=()
    local max_steps_list=()
    local regrade_list=()

    for ((idx = START_TASK; idx <= END_TASK; idx++)); do
        local result
        result=$(classify_task "$idx" "$OUTPUT_BASE")
        case "$result" in
            ok)        ok=$((ok + 1)) ;;
            retry)     retry_list+=("$idx") ;;
            max_steps) max_steps_list+=("$idx") ;;
            regrade)   regrade_list+=("$idx") ;;
        esac
    done

    log "============================================================"
    log "CLASSIFICATION SUMMARY"
    log "============================================================"
    log "  OK (completed + graded):   $ok"
    log "  Retry (env/system error):  ${#retry_list[@]}"
    if [[ ${#retry_list[@]} -gt 0 ]]; then
        log "    Tasks: ${retry_list[*]}"
    fi
    log "  Max steps (no retry):      ${#max_steps_list[@]}"
    if [[ ${#max_steps_list[@]} -gt 0 ]]; then
        log "    Tasks: ${max_steps_list[*]}"
    fi
    log "  Regrade (grading failed):  ${#regrade_list[@]}"
    if [[ ${#regrade_list[@]} -gt 0 ]]; then
        log "    Tasks: ${regrade_list[*]}"
    fi
    log "============================================================"

    # Export for caller
    RETRY_TASKS=("${retry_list[@]}")
    REGRADE_TASKS=("${regrade_list[@]}")
}

# ─── Regrade tasks that completed but have no grades ──────────────────

run_regrade() {
    local tasks=("$@")
    local num_tasks=${#tasks[@]}
    if [[ $num_tasks -eq 0 ]]; then
        return 0
    fi

    log "Regrading $num_tasks tasks..."
    local regrade_log_dir="$OUTPUT_BASE/logs_regrade"
    mkdir -p "$regrade_log_dir"

    local parallelism=20
    local running=0

    for task_idx in "${tasks[@]}"; do
        local task_dir
        task_dir=$(find "$OUTPUT_BASE" -maxdepth 1 -name "idx${task_idx}_*" -type d 2>/dev/null | head -1)
        [[ -z "$task_dir" ]] && continue

        local trajectory="$task_dir/trajectory.json"
        local verifiers="$task_dir/verifiers.json"
        local final_snapshot="$task_dir/final_snapshot.zip"
        local world_zip
        world_zip=$(find "$task_dir" -name "world_*.zip" 2>/dev/null | head -1)

        if [[ ! -f "$trajectory" || ! -f "$verifiers" || ! -f "$final_snapshot" || -z "$world_zip" ]]; then
            log "  Skipping task $task_idx: missing files"
            continue
        fi

        local trajectory_id
        trajectory_id=$(python3 -c "import json; print(json.load(open('$trajectory')).get('trajectory_id', 'unknown'))" 2>/dev/null || echo "regrade_idx${task_idx}")
        local grading_run_id="regrade_$(python3 -c 'import uuid; print(uuid.uuid4().hex[:8])')"

        (
            uv run python -m runner.main \
                --grading-run-id "$grading_run_id" \
                --trajectory-id "$trajectory_id" \
                --initial-snapshot "$world_zip" \
                --final-snapshot "$final_snapshot" \
                --trajectory "$trajectory" \
                --grading-settings "$SCRIPT_DIR/grading_settings.json" \
                --verifiers "$verifiers" \
                --eval-configs "$SCRIPT_DIR/eval_configs.json" \
                --scoring-config "$SCRIPT_DIR/scoring_config.json" \
                --output "$task_dir/grades.json" \
                > "$regrade_log_dir/idx${task_idx}.log" 2>&1 \
            && log "  Regrade task $task_idx: SUCCESS" \
            || log "  Regrade task $task_idx: FAILED"
        ) &

        running=$((running + 1))
        if [[ $running -ge $parallelism ]]; then
            wait -n
            running=$((running - 1))
        fi
    done

    wait
    log "Regrading done."
}

# ─── Main pipeline ────────────────────────────────────────────────────

main() {
    log "============================================================"
    log "EVALUATION PIPELINE"
    log "============================================================"
    log "Tasks:       $START_TASK - $END_TASK"
    log "Workers:     $NUM_WORKERS"
    log "Max retries: $MAX_RETRIES"
    log "Output:      $OUTPUT_BASE"
    log "Max steps:   $MAX_STEPS"
    log "============================================================"

    # Phase 1: Initial run
    if [[ "$RETRY_ONLY" == "false" ]]; then
        all_tasks=()
        for ((idx = START_TASK; idx <= END_TASK; idx++)); do
            all_tasks+=("$idx")
        done
        run_tasks_parallel "INITIAL" "${all_tasks[@]}"
    else
        log "Skipping initial run (--retry-only mode)"
    fi

    # Phase 2: Classify + retry loop
    for ((round = 1; round <= MAX_RETRIES; round++)); do
        log ""
        log "===== RETRY ROUND $round / $MAX_RETRIES ====="

        classify_all_tasks

        if [[ ${#RETRY_TASKS[@]} -eq 0 ]]; then
            log "No tasks to retry. Done!"
            break
        fi

        log "Retrying ${#RETRY_TASKS[@]} tasks..."
        LOG_DIR="$OUTPUT_BASE/logs_retry_round${round}"
        mkdir -p "$LOG_DIR"
        run_tasks_parallel "RETRY-R${round}" "${RETRY_TASKS[@]}"
    done

    # Phase 3: Final classification
    log ""
    log "===== FINAL STATUS ====="
    classify_all_tasks

    # Phase 4: Regrade any completed-but-ungraded tasks
    if [[ ${#REGRADE_TASKS[@]} -gt 0 ]]; then
        log ""
        log "===== REGRADING ====="
        cd "$ARCHIPELAGO_DIR/grading"
        run_regrade "${REGRADE_TASKS[@]}"
    fi

    # Phase 5: Final summary
    log ""
    log "===== FINAL CLASSIFICATION ====="
    classify_all_tasks

    log ""
    log "Pipeline complete. Results in: $OUTPUT_BASE"
}

main
