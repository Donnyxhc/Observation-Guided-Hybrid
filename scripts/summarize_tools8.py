"""Summarize native episode verdicts and observed public-tool coverage."""
import argparse
import csv
import json
from pathlib import Path

from hexashell.benches.robocasa.host import PUBLIC


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    root = parser.parse_args().root
    summaries, coverage = [], []
    for result_path in sorted(root.rglob("result.json")):
        result = json.loads(result_path.read_text())
        directory = result_path.parent
        calls = []
        calls_path = directory / "calls.jsonl"
        if calls_path.exists():
            calls = [json.loads(line) for line in calls_path.read_text().splitlines() if line.strip()]
        summaries.append({"record": str(directory.relative_to(root)),
                          **{k: result.get(k) for k in ("task", "seed", "split", "layout_id", "style_id",
                                                       "success", "end", "step", "turns", "seconds", "errors")},
                          "recording_status": (result.get("recording") or {}).get("status")})
        for name in PUBLIC:
            selected = [c for c in calls if c["name"] == name]
            returned = sum(c["status"] == "returned" for c in selected)
            stopped = sum(c.get("exception", {}).get("type") == "Stop" for c in selected)
            coverage.append({"record": str(directory.relative_to(root)), "task": result.get("task"),
                             "seed": result.get("seed"), "tool": name, "calls": len(selected),
                             "returned": returned, "episode_stopped": stopped,
                             "other_exceptions": len(selected)-returned-stopped,
                             "coverage": "called" if selected else "uncalled",
                             "operation_goal": "unassessed"})
    (root / "summary.json").write_text(json.dumps(summaries, ensure_ascii=False, indent=2))
    with (root / "tool_coverage.csv").open("w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=["record", "task", "seed", "tool", "calls", "returned",
                                                  "episode_stopped", "other_exceptions", "coverage", "operation_goal"])
        writer.writeheader()
        writer.writerows(coverage)
    print(f"{len(summaries)} episodes; summary.json, tool_coverage.csv -> {root}")


if __name__ == "__main__":
    main()
