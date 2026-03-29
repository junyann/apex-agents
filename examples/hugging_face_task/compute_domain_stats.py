#!/usr/bin/env python3
"""
Compute per-domain score breakdown from graded task outputs.

For each domain, reports:
  - Completed tasks: perfect (1.0), partial (0 < x < 1), zero (0.0)
  - Incomplete tasks: max_steps hit, env_error, not_executed, other

Mean and Pass@1 use total tasks in the output directory as the denominator,
treating ungraded tasks as 0 score.

Max steps threshold is read from agent_config.json (agent_config_values.max_steps).
A failed run is classified as max_steps if assistant turn count >= max_steps.

Usage:
    python compute_domain_stats.py [output_dir]

    output_dir: Path to the output directory containing task results.
                Defaults to ./output
"""

import json
import os
import re
import sys
from collections import defaultdict

from huggingface_hub import hf_hub_download

HF_DATASET = "mercor/apex-agents"
AGENT_CONFIG_PATH = os.path.join(os.path.dirname(__file__), "agent_config.json")


def load_domain_map() -> dict[int, str]:
    """Load task index -> domain mapping from HuggingFace."""
    tasks_path = hf_hub_download(HF_DATASET, "tasks_and_rubrics.json", repo_type="dataset")
    with open(tasks_path) as f:
        tasks = json.load(f)
    return {i: t["domain"] for i, t in enumerate(tasks)}


def parse_task_index(dirname: str) -> int | None:
    """Extract task index from directory name like 'idx42_...'."""
    m = re.match(r"idx(\d+)_", dirname)
    return int(m.group(1)) if m else None


def load_max_steps() -> int:
    """Load max_steps from agent_config.json."""
    with open(AGENT_CONFIG_PATH) as f:
        config = json.load(f)
    return config["agent_config_values"]["max_steps"]


def categorize_task(task_dir: str, max_steps: int) -> tuple[str, float | None, str | None]:
    """
    Categorize a task directory into one of:
      'perfect', 'partial', 'zero'                              -- graded, with score
      'max_steps', 'env_error', 'not_executed', 'other_failed'  -- ungraded

    Returns (category, score_or_None, detail_or_None).
    """
    grades_file = os.path.join(task_dir, "grades.json")
    traj_file = os.path.join(task_dir, "trajectory.json")

    if os.path.exists(grades_file):
        try:
            g = json.load(open(grades_file))
            verifiers = g.get("verifier_results", [])
            if not verifiers:
                return "other_failed", None, "no verifier results"
            score = sum(v.get("score", 0) for v in verifiers) / len(verifiers)
            if score == 1.0:
                return "perfect", score, None
            elif score == 0.0:
                return "zero", score, None
            else:
                return "partial", score, None
        except Exception as e:
            return "other_failed", None, str(e)

    if os.path.exists(traj_file):
        try:
            t = json.load(open(traj_file))
            status = t.get("status", "")
            # Use step_usage_log length as the authoritative step count.
            # Counting assistant messages in the messages array is unreliable
            # when ReSum is active: summarization prunes old messages from the
            # array, making the count appear much lower than actual steps taken.
            step_log = t.get("usage", {}).get("step_usage_log", [])
            if step_log:
                steps = len(step_log)
            else:
                steps = sum(1 for m in t.get("messages", []) if m.get("role") == "assistant")
            if status == "failed" and steps >= max_steps:
                return "max_steps", None, f"{steps} steps"
            elif status == "failed":
                return "env_error", None, f"{steps} steps"
            else:
                return "other_failed", None, f"status={status}"
        except Exception as e:
            return "other_failed", None, str(e)

    return "not_executed", None, None


def main():
    output_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "output")
    output_dir = os.path.abspath(output_dir)

    if not os.path.isdir(output_dir):
        print(f"ERROR: Output directory not found: {output_dir}")
        sys.exit(1)

    print("Loading domain mapping from HuggingFace...")
    domain_map = load_domain_map()
    max_steps = load_max_steps()

    # domain -> category -> list of (entry, score_or_None, detail_or_None)
    domain_stats: dict[str, dict[str, list]] = defaultdict(lambda: {
        "perfect": [], "partial": [], "zero": [],
        "max_steps": [], "env_error": [], "not_executed": [], "other_failed": [],
    })

    for entry in sorted(os.listdir(output_dir)):
        idx = parse_task_index(entry)
        if idx is None:
            continue
        domain = domain_map.get(idx, "unknown")
        task_dir = os.path.join(output_dir, entry)
        category, score, detail = categorize_task(task_dir, max_steps)
        domain_stats[domain][category].append((entry, score, detail))

    # Print table
    col = "{:<25} {:>8} {:>8} {:>8} {:>8} | {:>8} {:>8} {:>8} {:>8} | {:>6} {:>8} {:>8}"
    header = col.format(
        "Domain", "Perfect", "Partial", "Zero", "Graded",
        "MaxStep", "EnvErr", "NoExec", "Other",
        "Total", "Mean", "Pass@1",
    )
    sep = "=" * len(header)
    print(f"\n{sep}")
    print(header)
    print(sep)

    totals: dict[str, float] = defaultdict(float)
    all_scores_global: list[float] = []

    for domain in sorted(domain_stats.keys()):
        s = domain_stats[domain]
        n = {k: len(v) for k, v in s.items()}
        n_graded = n["perfect"] + n["partial"] + n["zero"]
        n_total = sum(n.values())

        graded_scores = [sc for _, sc, _ in s["perfect"] + s["partial"] + s["zero"]]
        n_ungraded = n_total - n_graded
        all_scores = graded_scores + [0.0] * n_ungraded
        mean = sum(all_scores) / n_total if n_total else 0.0
        pass1 = n["perfect"] / n_total if n_total else 0.0
        all_scores_global.extend(all_scores)

        for k in ("perfect", "partial", "zero", "max_steps", "env_error", "not_executed", "other_failed", "total"):
            totals[k] += n.get(k, n_total if k == "total" else 0)

        print(col.format(
            domain,
            n["perfect"], n["partial"], n["zero"], n_graded,
            n["max_steps"], n["env_error"], n["not_executed"], n["other_failed"],
            n_total, f"{mean:.4f}", f"{pass1:.4f}",
        ))

    print(sep)
    n_total_all = int(totals["total"])
    mean_all = sum(all_scores_global) / n_total_all if n_total_all else 0.0
    pass1_all = int(totals["perfect"]) / n_total_all if n_total_all else 0.0
    n_graded_all = int(totals["perfect"] + totals["partial"] + totals["zero"])
    print(col.format(
        "TOTAL",
        int(totals["perfect"]), int(totals["partial"]), int(totals["zero"]), n_graded_all,
        int(totals["max_steps"]), int(totals["env_error"]), int(totals["not_executed"]), int(totals["other_failed"]),
        n_total_all, f"{mean_all:.4f}", f"{pass1_all:.4f}",
    ))

    # Print incomplete task details
    print("\n--- Incomplete task details ---")
    for domain in sorted(domain_stats.keys()):
        s = domain_stats[domain]
        lines = []
        for entry, _, detail in s["max_steps"]:
            lines.append(f"  [MaxStep] {entry} ({detail})")
        for entry, _, detail in s["env_error"]:
            lines.append(f"  [EnvErr]  {entry} ({detail})")
        for entry, _, _ in s["not_executed"]:
            lines.append(f"  [NoExec]  {entry}")
        for entry, _, detail in s["other_failed"]:
            lines.append(f"  [Other]   {entry} ({detail})")
        if lines:
            print(f"\n{domain}:")
            for line in lines:
                print(line)

    # Summary
    n_ungraded_total = n_total_all - n_graded_all
    print(f"\n--- Summary ---")
    print(f"Total: {n_total_all}  |  Graded: {n_graded_all}  "
          f"(Perfect: {int(totals['perfect'])}, Partial: {int(totals['partial'])}, Zero: {int(totals['zero'])})")
    print(f"Ungraded: {n_ungraded_total}  "
          f"(MaxSteps: {int(totals['max_steps'])}, EnvError: {int(totals['env_error'])}, "
          f"NotExecuted: {int(totals['not_executed'])}, Other: {int(totals['other_failed'])})")
    print(f"Mean (all tasks): {mean_all:.4f}  |  Pass@1 (all tasks): {int(totals['perfect'])}/{n_total_all} = {pass1_all:.4f}")


if __name__ == "__main__":
    main()
