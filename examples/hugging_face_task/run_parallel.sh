#!/bin/bash
#
# Run tasks 5-479 in parallel with 10 workers.
# Each worker gets a dedicated port (8080-8089).
#
# Usage:
#   ./run_parallel.sh [start_task] [end_task] [num_workers]
#   ./run_parallel.sh 5 479 10   # default
#
# Logs written to: output/logs/worker_<port>.log
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIPELAGO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

START_TASK="${1:-5}"
END_TASK="${2:-479}"
NUM_WORKERS="${3:-10}"
BASE_PORT=8080

LOG_DIR="$SCRIPT_DIR/output/logs"
mkdir -p "$LOG_DIR"

echo "============================================================"
echo "PARALLEL HUGGING FACE TASK RUNNER"
echo "============================================================"
echo "Tasks:    $START_TASK - $END_TASK"
echo "Workers:  $NUM_WORKERS (ports ${BASE_PORT}-$((BASE_PORT + NUM_WORKERS - 1)))"
echo "Logs:     $LOG_DIR"
echo "============================================================"

# Worker function: runs tasks assigned to this worker
run_worker() {
    local worker_id="$1"
    local port="$((BASE_PORT + worker_id))"
    local log_file="$LOG_DIR/worker_${port}.log"

    echo "[worker $worker_id] Starting on port $port, log: $log_file"

    # Collect tasks for this worker (interleaved assignment)
    local tasks=()
    for ((task = START_TASK + worker_id; task <= END_TASK; task += NUM_WORKERS)); do
        tasks+=("$task")
    done

    echo "[worker $worker_id] Tasks: ${#tasks[@]} tasks assigned" | tee -a "$log_file"

    for task_idx in "${tasks[@]}"; do
        echo "" | tee -a "$log_file"
        echo "============================================================" | tee -a "$log_file"
        echo "[worker $worker_id / port $port] Running task $task_idx" | tee -a "$log_file"
        echo "============================================================" | tee -a "$log_file"

        ENV_PORT="$port" \
        ENV_URL="http://localhost:$port" \
        EXAMPLE_DIR="$SCRIPT_DIR" \
        ENVIRONMENT_DIR="$ARCHIPELAGO_DIR/environment" \
        AGENTS_DIR="$ARCHIPELAGO_DIR/agents" \
        GRADING_DIR="$ARCHIPELAGO_DIR/grading" \
        ARCHIPELAGO_DIR="$ARCHIPELAGO_DIR" \
            bash "$SCRIPT_DIR/run.sh" "$task_idx" >> "$log_file" 2>&1 \
            && echo "[worker $worker_id] Task $task_idx: SUCCESS" | tee -a "$log_file" \
            || echo "[worker $worker_id] Task $task_idx: FAILED (exit $?)" | tee -a "$log_file"
    done

    echo "[worker $worker_id] All tasks done." | tee -a "$log_file"
}

export -f run_worker
export START_TASK END_TASK NUM_WORKERS BASE_PORT SCRIPT_DIR ARCHIPELAGO_DIR LOG_DIR

# Launch all workers in parallel
pids=()
for ((worker_id = 0; worker_id < NUM_WORKERS; worker_id++)); do
    run_worker "$worker_id" &
    pids+=($!)
    # Small stagger to avoid simultaneous Docker/HuggingFace races
    sleep 2
done

echo "Launched ${#pids[@]} workers. Waiting for completion..."
echo "Monitor logs with: tail -f $LOG_DIR/worker_*.log"
echo ""

# Wait for all workers
failed=0
for i in "${!pids[@]}"; do
    pid="${pids[$i]}"
    if wait "$pid"; then
        echo "Worker $i (pid $pid): completed"
    else
        echo "Worker $i (pid $pid): FAILED"
        failed=$((failed + 1))
    fi
done

echo ""
echo "============================================================"
echo "ALL WORKERS DONE. Failed workers: $failed"
echo "============================================================"
exit $failed
