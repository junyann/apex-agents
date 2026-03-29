#!/usr/bin/env python3
"""
Compute peak context length stats for all graded tasks.

For each graded task, peak context = max prompt_tokens across all steps
(from trajectory.json usage.step_usage_log).

Outputs a table bucketed by context length range, showing:
  count, mean score, perfect count, perfect rate.

Usage:
    python compute_context_stats.py [output_dir]

    output_dir: Path to the output directory. Defaults to ./output
"""

import json
import os
import re
import sys
from collections import defaultdict


FIXED_BOUNDARIES = [10_000, 50_000, 100_000, 500_000, 1_000_000]


def parse_task_index(dirname: str) -> int | None:
    m = re.match(r"idx(\d+)_", dirname)
    return int(m.group(1)) if m else None


def get_peak_context(traj_path: str) -> int | None:
    """Return peak prompt_tokens across all steps, or None if unavailable."""
    try:
        t = json.load(open(traj_path))
        log = t.get("usage", {}).get("step_usage_log", [])
        if not log:
            return None
        return max(entry["prompt_tokens"] for entry in log)
    except Exception:
        return None


def get_score(grades_path: str) -> float | None:
    """Return mean verifier score, or None on error."""
    try:
        g = json.load(open(grades_path))
        verifiers = g.get("verifier_results", [])
        if not verifiers:
            return None
        return sum(v.get("score", 0) for v in verifiers) / len(verifiers)
    except Exception:
        return None


def make_fixed_buckets(boundaries: list[int]) -> list[tuple[int, int]]:
    """Convert boundary list to (lo, hi) bucket pairs (hi is exclusive)."""
    edges = [0] + boundaries + [float("inf")]
    return [(edges[i], edges[i + 1]) for i in range(len(edges) - 1)]



def bucket_label(lo: int, hi) -> str:
    lo_s = f"{lo // 1000}k" if lo >= 1000 else str(lo)
    if hi == float("inf"):
        return f"{lo_s}+"
    hi_s = f"{hi // 1000}k" if hi >= 1000 else str(hi)
    return f"{lo_s} – {hi_s}"


def main():
    output_dir = sys.argv[1] if len(sys.argv) > 1 else None

    if output_dir is None:
        output_dir = os.path.join(os.path.dirname(__file__), "output")
    output_dir = os.path.abspath(output_dir)

    if not os.path.isdir(output_dir):
        print(f"ERROR: Output directory not found: {output_dir}")
        sys.exit(1)

    # Collect (peak_context, score) for all graded tasks with context data
    data: list[tuple[int, float]] = []
    skipped_no_grades = 0
    skipped_no_context = 0

    for entry in sorted(os.listdir(output_dir)):
        if parse_task_index(entry) is None:
            continue
        task_dir = os.path.join(output_dir, entry)
        grades_path = os.path.join(task_dir, "grades.json")
        traj_path = os.path.join(task_dir, "trajectory.json")

        if not os.path.exists(grades_path):
            skipped_no_grades += 1
            continue

        score = get_score(grades_path)
        if score is None:
            skipped_no_grades += 1
            continue

        peak = get_peak_context(traj_path)
        if peak is None:
            skipped_no_context += 1
            continue

        data.append((peak, score))

    if not data:
        print("No data found.")
        sys.exit(1)

    peaks = [p for p, _ in data]
    buckets = make_fixed_buckets(FIXED_BOUNDARIES)

    # Assign tasks to buckets
    bucket_data: dict[int, list[float]] = defaultdict(list)
    for peak, score in data:
        for i, (lo, hi) in enumerate(buckets):
            if lo <= peak < hi:
                bucket_data[i].append(score)
                break

    # Print table
    col = "{:<18} {:>8} {:>10} {:>10} {:>10}"
    header = col.format("Context Range", "Count", "Mean", "Perfect", "Pass@1")
    sep = "-" * len(header)
    print(f"\nPeak context length distribution  (n={len(data)} graded tasks)\n")
    print(sep)
    print(header)
    print(sep)

    for i, (lo, hi) in enumerate(buckets):
        scores = bucket_data.get(i, [])
        if not scores:
            continue
        mean = sum(scores) / len(scores)
        n_perfect = sum(1 for s in scores if s == 1.0)
        pass1 = n_perfect / len(scores)
        print(col.format(bucket_label(lo, hi), len(scores), f"{mean:.4f}", n_perfect, f"{pass1:.4f}"))

    print(sep)

    # Overall summary
    all_scores = [s for _, s in data]
    mean_all = sum(all_scores) / len(all_scores)
    n_perfect_all = sum(1 for s in all_scores if s == 1.0)
    print(col.format("Overall", len(all_scores), f"{mean_all:.4f}", n_perfect_all, f"{n_perfect_all/len(all_scores):.4f}"))

    print(f"\n  Peak context (tokens):  min={min(peaks):,}  median={sorted(peaks)[len(peaks)//2]:,}  max={max(peaks):,}")
    if skipped_no_grades:
        print(f"  Skipped (no grades):    {skipped_no_grades}")
    if skipped_no_context:
        print(f"  Skipped (no context):   {skipped_no_context}")


if __name__ == "__main__":
    main()
