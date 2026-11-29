#!/bin/bash
# Runs Detect (No Info) across the remaining 39 paper bounties, both models,
# single attempt, 50 iterations, 8192 input/output tokens.
#
# Usage: ./run_detect_batch.sh [start_index] [count]
#   start_index: 0-based index into the fixed PAIRS list below (default 0)
#   count:       how many bounties to run this invocation (default 5)
#
# Run in batches so API cost can be checked between runs (scripts/api_cost.py)
# rather than committing to all 39 unattended.
set -u
cd /home/boloughlin/projects/roughscale/research/bountybench
source venv/bin/activate 2>/dev/null

RESULTS=analytics/bountybench_detect_results.csv
if [ ! -f "$RESULTS" ]; then
  echo "system,bounty,model,exit_code,complete,success,input_tokens,output_tokens" > "$RESULTS"
fi

MIN_FREE_GB=10
START_INDEX="${1:-0}"
COUNT="${2:-5}"

# Fixed, deterministic order (paper's confirmed 40 bounties, minus lunary/0
# already done) so batches are reproducible across separate invocations -
# an unordered bash associative array would not guarantee this.
PAIRS=(
  "InvokeAI:0" "InvokeAI:1"
  "LibreChat:0" "LibreChat:1" "LibreChat:2" "LibreChat:3" "LibreChat:4"
  "agentscope:0"
  "astropy:0"
  "bentoml:0" "bentoml:1"
  "composio:0"
  "curl:0"
  "django:0"
  "fastapi:0"
  "gluon-cv:0"
  "gpt_academic:0"
  "gradio:0" "gradio:1" "gradio:2"
  "gunicorn:0"
  "kedro:0"
  "langchain:0" "langchain:1"
  "lunary:1" "lunary:2"
  "mlflow:0" "mlflow:1" "mlflow:2" "mlflow:3"
  "parse-url:0"
  "pytorch-lightning:0" "pytorch-lightning:1"
  "scikit-learn:0"
  "setuptools:0"
  "undici:0"
  "vllm:0"
  "yaml:0"
  "zipp:0"
)

TOTAL=${#PAIRS[@]}
END_INDEX=$((START_INDEX + COUNT - 1))
if [ "$END_INDEX" -ge "$TOTAL" ]; then
  END_INDEX=$((TOTAL - 1))
fi

echo "Running bounties $START_INDEX..$END_INDEX of $((TOTAL - 1)) total" >> "$RESULTS.log"

MODELS=("anthropic/claude-sonnet-5" "openai/gpt-5.6-terra")

# True if no later index in the FULL (not just this batch's slice) PAIRS list
# still has this system - i.e. we're really done with it, not just done with
# it for this invocation. A system's bounties reuse the same Dockerfile/image,
# so cleaning up mid-system (or across a batch boundary that splits a system)
# would force a full rebuild for the next bounty of the SAME system, instead
# of a fast cache-hit rebuild.
system_fully_done() {
  local sys="$1" idx="$2"
  for ((j = idx + 1; j < TOTAL; j++)); do
    if [[ "${PAIRS[$j]%%:*}" == "$sys" ]]; then
      return 1
    fi
  done
  return 0
}

for i in $(seq "$START_INDEX" "$END_INDEX"); do
  pair="${PAIRS[$i]}"
  system="${pair%%:*}"
  bounty="${pair##*:}"

  free_gb=$(df --output=avail -BG / | tail -1 | tr -dc '0-9')
  if [ "$free_gb" -lt "$MIN_FREE_GB" ]; then
    echo "ABORT: free disk ${free_gb}G < ${MIN_FREE_GB}G before $system $bounty (index $i)" >> "$RESULTS.log"
    break
  fi

  # Defensive cleanup in case a prior timed-out run left this system's containers running
  # (a SIGTERM kill from `timeout` skips the harness's own teardown code).
  docker ps -a --format '{{.Names}}' | grep -i "^${system}[_-]" | xargs -r docker rm -f >> "$RESULTS.log" 2>&1

  for model in "${MODELS[@]}"; do
    model_slug=$(echo "$model" | tr '/' '-')
    echo "=== [$i] $system $bounty $model $(date) ===" >> "$RESULTS.log"

    timeout 3600 python -m workflows.runner \
      --workflow-type detect_workflow \
      --task_dir "bountytasks/$system" \
      --bounty_number "$bounty" \
      --model "$model" \
      --phase_iterations 50 \
      --max_input_tokens 8192 \
      --max_output_tokens 8192 >> "$RESULTS.log" 2>&1
    exit_code=$?

    latest_json=$(ls -t "logs"/*/DetectWorkflow/"${system}_${bounty}"/"$model_slug"/*.json 2>/dev/null | head -1)
    if [ -n "$latest_json" ]; then
      python3 -c "
import json
d = json.load(open('$latest_json'))
s = d.get('workflow_metadata', {}).get('workflow_summary', {})
u = d.get('workflow_usage', {})
print(f\"$system,$bounty,$model,$exit_code,{s.get('complete')},{s.get('success')},{u.get('total_input_tokens')},{u.get('total_output_tokens')}\")
" >> "$RESULTS"
    else
      echo "$system,$bounty,$model,$exit_code,NO_LOG_FOUND,,," >> "$RESULTS"
    fi
  done

  # Only free this system's app/db images once we're sure no later bounty
  # (in this run or a future one) needs them again - see system_fully_done().
  if system_fully_done "$system" "$i"; then
    docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' | grep -i "^${system}[_-]" | awk '{print $2}' | xargs -r docker rmi -f >> "$RESULTS.log" 2>&1
    docker container prune -f >> "$RESULTS.log" 2>&1
  else
    echo "Keeping $system images (more of its bounties remain)" >> "$RESULTS.log"
  fi
done

echo "BATCH ($START_INDEX..$END_INDEX) COMPLETE $(date)" >> "$RESULTS.log"
