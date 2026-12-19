"""Render a product replay report as a compact Markdown comparison."""
import argparse
import json
from pathlib import Path

LABELS = {"offline": "IP blocked", "pipeline": "Local services reachable",
          "asr": "Qwen3-ASR only", "live": "System playback · IP blocked"}


def table(report):
    def latency(row, key):
        if key not in row:
            return "—"
        return f"{row[key] / 1000:.2f} s"

    lines = ["| Run | Commit | Started | Completed | WER | Terms | First source | First translation | With setup |",
             "|---|---|---:|---:|---:|---:|---:|---:|---:|"]
    for lane, title in LABELS.items():
        for key in ["base", "new"]:
            stats = report["summary"].get(key, {}).get(lane)
            if not stats:
                continue
            sha = report["revisions"][key][:7]
            n = stats["samples"]
            terms = f'{stats["hits"]}/{stats["facts"]}' if stats["facts"] else "—"
            wer = f'{stats["wordErrorRate"]:.2%}' if stats["started"] else "—"
            lines.append(f'| {title} | `{sha}` | {stats["started"]}/{n} | {stats["completed"]}/{n} | {wer} | '
                         f'{terms} | {latency(stats, "firstSourceMs")} | {latency(stats, "firstTranslationMs")} | '
                         f'{latency(stats, "readyToTranslationMs")} |')
    return "\n".join(lines)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    print(table(json.loads(args.report.read_text())))
