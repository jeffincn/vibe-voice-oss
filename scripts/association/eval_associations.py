#!/usr/bin/env python3
"""Run Linghan's Swift AssociationBenchmarkTests and print a summary table."""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser(description="Evaluate Linghan post-commit associations.")
    parser.add_argument(
        "--benchmark",
        default=str(Path(__file__).resolve().parents[2] / "Tests/Fixtures/association_eval.jsonl"),
        help="Benchmark JSONL fixture path.",
    )
    parser.add_argument("--json-out", default="", help="Optional path to keep raw JSON report.")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
        report_path = Path(args.json_out) if args.json_out else Path(tf.name)

    env = os.environ.copy()
    env["LINGHAN_ASSOC_BENCH_FIXTURE"] = str(Path(args.benchmark).resolve())
    env["LINGHAN_ASSOC_BENCH_OUT"] = str(report_path.resolve())

    print(f"Running AssociationBenchmarkTests against {args.benchmark}...")
    proc = subprocess.run(
        ["swift", "test", "--filter", "AssociationBenchmarkTests"],
        cwd=str(repo_root),
        env=env,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        print(proc.stdout)
        print(proc.stderr, file=sys.stderr)
        sys.exit(proc.returncode)

    if not report_path.is_file():
        print("error: benchmark test did not produce JSON report", file=sys.stderr)
        sys.exit(1)

    report = json.loads(report_path.read_text(encoding="utf-8"))
    print("\n=== Linghan Association Offline Evaluation ===")
    print(f"Cases evaluated           : {report['totalCases']}")
    print(f"MRR@3                     : {report['mrrAt3']:.4f}")
    print(f"Recall@5                  : {report['recallAt5']:.4f}")
    print(f"Est. KSR (keystroke save) : {report['estimatedKSR']:.4f}")
    print(f"Bad-case violations       : {report['badCaseViolations']}")
    print(f"Negative suppression acc. : {report['negativeSuppressionAccuracy']:.4f}")
    print(f"Invalid intrusion rate    : {report['invalidIntrusionRate']:.4f}")
    if "offlineProxyAnnoyanceRate" in report:
        print(f"Proxy annoyance rate (pos): {report['offlineProxyAnnoyanceRate']:.4f}")
    print(f"Latency P50 / P95 / P99   : {report['latencyP50Ms']:.3f} / {report['latencyP95Ms']:.3f} / {report['latencyP99Ms']:.3f} ms")
    print("\nBy category:")
    for cat, stats in sorted(report.get("byCategory", {}).items()):
        print(f"  {cat:<22} n={stats['count']:<3} hit@5={stats['hitAt5']:.3f} mrr@3={stats['mrrAt3']:.3f} avg_out={stats['avgOutputCount']:.2f}")

    if report.get("failures"):
        print("\nFailures:")
        for fail in report["failures"]:
            print(f"  - {fail}")

    if not args.json_out:
        try:
            report_path.unlink()
        except OSError:
            pass


if __name__ == "__main__":
    main()
