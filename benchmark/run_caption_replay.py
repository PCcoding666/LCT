#!/usr/bin/env python3
"""Warm, real-time Qwen3-ASR → Ollama replay on macOS. No audio capture."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile


MACOS = Path(__file__).resolve().parents[1] / "macos"
SAMPLE = (
    "Today we will review [[slnc 180]] the latest sales numbers for our team. "
    "[[slnc 620]] Please check [[slnc 210]] the report before sending it to the client. "
    "[[slnc 620]] We can discuss the results together tomorrow morning."
)

# The test process can log private speech, local paths and model errors. Only
# publish the numeric fields from the benchmark's structured output.
METRICS = """
audioMs firstASRMs firstTranslationMs rows rowsWithVisibleTranslation
rowFirstTokenMaxMs rowFirstTokenP50Ms shortRows revoked incomplete asrErrors
turns turnsWithTranslation turnsUnder2s turnsOver3s turnASRP50Ms turnAfterASRP50Ms
turnFirstP50Ms turnFirstP90Ms turnFirstP95Ms turnFirstMaxMs
revokedWithTranslation insideCuts boundaries sourceEchoes termRows
termMismatches backlogEvents memoryWarnings
referenceCuts referenceBoundaries matchedWords referenceWords
""".split()


def read_metrics(line):
    try:
        record = json.loads(line.split(" ", 1)[1])
        metrics = {key: record[key] for key in METRICS}
        if any(type(value) is not int for value in metrics.values()):
            raise ValueError
        if not 0 <= metrics["turnsUnder2s"] <= metrics["turnsWithTranslation"] <= metrics["turns"]:
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise SystemExit("Invalid or incomplete caption metrics. Rebuild the release tests.") from None

    def rate(count, total):
        return count / total if total else None

    rows = metrics["rows"]
    metrics.update(
        under2sRate=rate(metrics["turnsUnder2s"], metrics["turns"]),
        shortRate=rate(metrics["shortRows"], rows),
        insideCutRate=rate(metrics["insideCuts"], metrics["boundaries"]),
        referenceCutRate=rate(metrics["referenceCuts"], metrics["referenceBoundaries"]),
        referenceCoverage=rate(metrics["matchedWords"], metrics["referenceWords"]),
        revokedRate=rate(metrics["revoked"], rows + metrics["revoked"]),
        sourceEchoRate=rate(metrics["sourceEchoes"], rows),
        termMismatchRate=rate(metrics["termMismatches"], metrics["termRows"]),
    )
    return metrics


def replay(audio, skip_build, include_turns=False, reference=None):
    command = ["swift", "test", "-c", "release", "--filter", "CaptionAudioBenchmarkTests"]
    if skip_build:
        command.append("--skip-build")
    env = dict(os.environ, LCT_CAPTION_AUDIO=str(audio))
    # Never compare against a stale reference inherited from another replay.
    if reference is None:
        env.pop("LCT_CAPTION_REFERENCE", None)
    else:
        env["LCT_CAPTION_REFERENCE"] = str(reference)
    result = subprocess.run(
        command, cwd=MACOS, env=env,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
    )
    timings = None
    for line in result.stdout.splitlines():
        if include_turns and line.startswith("LCT_CAPTION_TURNS "):
            try:
                timings = json.loads(line.split(" ", 1)[1])
            except ValueError:
                raise SystemExit("Invalid turn timings from the replay test.") from None
        if line.startswith("LCT_CAPTION_AUDIO "):
            metrics = read_metrics(line)
            if include_turns:
                if not isinstance(timings, list) or len(timings) != metrics["turns"] or any(
                    not isinstance(row, list) or len(row) != 3 or any(type(v) is not int for v in row)
                    for row in timings
                ):
                    raise SystemExit("Missing or invalid turn timings from the replay test.")
                metrics["turnTimingsMs"] = timings
            if result.returncode == 0:
                return metrics
            print(json.dumps(metrics, sort_keys=True))
            raise SystemExit("Replay failed an XCTest check. Review the metrics above.")
    raise SystemExit("Replay failed or produced no metrics. Check the local models and Swift test build.")


def count(value):
    number = int(value)
    if number < 0:
        raise argparse.ArgumentTypeError("expected a nonnegative integer")
    return number


def fraction(value):
    number = float(value)
    if not 0 <= number <= 1:
        raise argparse.ArgumentTypeError("expected a fraction between 0 and 1")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio", type=Path, help="local English audio, otherwise synthesize three sentences")
    parser.add_argument("--reference", type=Path, help="matching UTF-8 English transcript, one sentence per nonempty line")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--include-turns", action="store_true", help="include [onset, ASR delay, first translation delay] in ms")
    parser.add_argument("--max-first-ms", type=count, help="limit median time from file start to first translation")
    parser.add_argument("--expected-rows", type=count, help="required final caption count per run (built-in sample: 3)")
    limits = parser.add_argument_group("per-run limits (rates are fractions from 0 to 1)")
    limits.add_argument("--max-turn-p50-ms", type=count, help="median turn onset to first translation, requires all turns")
    limits.add_argument("--min-under-2s-rate", type=fraction, help="minimum fraction of all turns translated in <2000 ms")
    limits.add_argument("--max-turn-p95-ms", "--max-turn-first-p95-ms", type=count, help="turn onset to first translation")
    limits.add_argument("--max-turns-over-3s", type=count, help="turns waiting over three seconds")
    limits.add_argument("--max-inside-cut-rate", type=fraction, help="insideCuts / boundaries")
    limits.add_argument("--max-reference-cut-rate", type=fraction, help="referenceCuts / referenceBoundaries (requires --reference)")
    limits.add_argument("--max-revoked-rate", type=fraction, help="revoked / (rows + revoked)")
    limits.add_argument("--max-revoked-with-translation", type=count, help="revocations after a translation appeared")
    limits.add_argument("--max-short-rate", type=fraction, help="shortRows / rows")
    limits.add_argument("--max-backlog-events", type=count)
    limits.add_argument("--max-memory-warnings", type=count)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    if args.max_reference_cut_rate is not None and args.reference is None:
        parser.error("--max-reference-cut-rate requires --reference")
    if args.reference is not None:
        try:
            args.reference = args.reference.resolve()
            if not args.reference.is_file() or not args.reference.read_text(encoding="utf-8-sig").strip():
                parser.error("--reference must be a nonempty UTF-8 file")
        except (OSError, UnicodeError):
            parser.error("--reference must be a readable UTF-8 file")
    if args.expected_rows is None and not args.audio:
        args.expected_rows = 3
    budgets = {
        "turnFirstP50Ms": args.max_turn_p50_ms,
        "turnFirstP95Ms": args.max_turn_p95_ms,
        "turnsOver3s": args.max_turns_over_3s,
        "insideCutRate": args.max_inside_cut_rate,
        "referenceCutRate": args.max_reference_cut_rate,
        "revokedRate": args.max_revoked_rate,
        "revokedWithTranslation": args.max_revoked_with_translation,
        "shortRate": args.max_short_rate,
        "backlogEvents": args.max_backlog_events,
        "memoryWarnings": args.max_memory_warnings,
    }
    with tempfile.TemporaryDirectory() as folder:
        if args.audio:
            audio = args.audio.resolve()
            if not audio.is_file() or not os.access(audio, os.R_OK):
                parser.error("--audio must be a readable local file")
        else:
            audio = Path(folder) / "meeting.aiff"
            subprocess.run(["say", "-v", "Samantha", "-r", "175", "-o", audio, SAMPLE],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        runs = []
        for index in range(args.runs):
            metrics = replay(audio, skip_build=index > 0, include_turns=args.include_turns, reference=args.reference)
            runs.append(metrics)
            print(json.dumps(dict(metrics, run=index + 1), sort_keys=True), flush=True)

    median = statistics.median(run["firstTranslationMs"] for run in runs)
    print(json.dumps({"medianFirstTranslationMs": median, "runs": len(runs)}))
    if args.max_first_ms is not None and median > args.max_first_ms:
        raise SystemExit("First translation exceeded the latency budget")
    for index, run in enumerate(runs, 1):
        if args.expected_rows is not None and run["rows"] != args.expected_rows:
            raise SystemExit(f"Run {index}: unexpected number of final captions")
        if any(limit is not None for limit in (args.max_turn_p50_ms, args.max_turn_p95_ms, args.max_turns_over_3s)):
            if (not run["turns"] or run["turnsWithTranslation"] != run["turns"]
                    or run["turnFirstP50Ms"] < 0 or run["turnFirstP95Ms"] < 0):
                raise SystemExit(f"Run {index}: missing turn latency observations")
        if args.min_under_2s_rate is not None:
            if run["under2sRate"] is None:
                raise SystemExit(f"Run {index}: no turns to evaluate --min-under-2s-rate")
            if run["under2sRate"] < args.min_under_2s_rate:
                raise SystemExit(f"Run {index}: under2sRate below {args.min_under_2s_rate}")
        if args.max_reference_cut_rate is not None and not run["referenceBoundaries"]:
            raise SystemExit(f"Run {index}: no aligned boundaries to evaluate --max-reference-cut-rate")
        for key, limit in budgets.items():
            if limit is not None and run[key] is not None and run[key] > limit:
                raise SystemExit(f"Run {index}: {key} exceeded {limit}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError):
        raise SystemExit("Could not prepare audio or start the replay. Check macOS say, Swift and file access.") from None
