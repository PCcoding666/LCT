"""Paired, source-pinned macOS benchmark. Only aggregate counts and timings leave scratch space."""
import argparse
import hashlib
import json
import math
import os
import pathlib
import platform
import re
import statistics
import subprocess
import tempfile
import time
import urllib.request

Path = pathlib.Path
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
NEWS = json.loads((HERE / "news.json").read_text())
TIMES = ("startMs", "loadMs", "firstSourceMs", "firstTranslationMs", "wallMs")


def cases(holdout):
    return json.loads((HERE / "holdout.json").read_text()) if holdout else NEWS["cases"]


def words(text):
    text = " ".join(re.findall("[a-z0-9]+", text.lower()))
    for src, dst in (("thirty fifth", "35th"), ("twentieth", "20th"), ("forty three", "43"),
                     ("eight", "8"), ("seventy", "70"), ("mister", "mr")):
        text = re.sub(r"\b" + src + r"\b", dst, text)
    return text.split()


def counts(reference, observed):
    ref, hyp = words(reference), words(observed)
    row = list(range(len(hyp) + 1))
    for i, token in enumerate(ref, 1):
        nxt = [i]
        for j, other in enumerate(hyp, 1):
            nxt.append(min(row[j] + 1, nxt[-1] + 1, row[j - 1] + (token != other)))
        row = nxt
    return row[-1], len(ref)


def grade(case, sample, lane="pipeline"):
    raw = lane == "asr"
    source = " ".join(sample.get("segmentTexts", [])) if raw else sample.get("source", "")
    target = sample.get("translated", "").strip()
    started = bool(sample.get("started")) if not raw else sample.get("engine") == "qwen3" and not sample.get("error")
    valid = bool(started and source.strip() and not sample.get("failure"))
    if not raw:
        valid = valid and bool(target and sample.get("complete") and re.search("[一-鿿]", target)
                               and not re.search(r"🔤|</?think>|\[/?thinking\]", target, re.I))
    errors, total = counts(case["reference"], source)
    facts = [] if raw else case["facts"]
    hits = sum(bool(re.search(term, re.sub(r"\s+", "", target))) for term in facts) if valid else 0
    return dict(id=case["id"], lane=lane, started=started, ok=valid, errors=errors, words=total,
                hits=hits, facts=len(facts), failure=sample.get("failure", None if valid else "incomplete"),
                **{k: sample[k] for k in TIMES if k in sample})


def summarize(rows):
    def fraction(key, base):
        n = sum(r[base] for r in rows)
        return round(sum(r[key] for r in rows) / n, 4) if n else None
    stats = dict(samples=len(rows), started=sum(r["started"] for r in rows), completed=sum(r["ok"] for r in rows),
                 wordErrorRate=fraction("errors", "words"), factRecall=fraction("hits", "facts"))
    for key in ("errors", "words", "hits", "facts"):
        stats[key] = sum(r[key] for r in rows)
    rows = [dict(r, readyToTranslationMs=r.get("loadMs", 0) + r["startMs"] + r["firstTranslationMs"])
            if "startMs" in r and "firstTranslationMs" in r else r for r in rows]
    for key in (*TIMES, "readyToTranslationMs"):
        times = sorted(r[key] for r in rows if r["ok"] and r.get(key) is not None)
        if times:
            stats[key] = statistics.median(times)
            stats[key + "P95"] = times[math.ceil(0.95 * len(times)) - 1]
            stats[key + "N"] = len(times)
    return stats


def command(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def build(revision, scratch):
    tree = subprocess.check_output(["git", "archive", revision, "macos", "LICENSE"], cwd=ROOT)
    command("tar", "-xf", "-", "-C", scratch, input=tree)
    package = scratch / "macos"
    files = package / "LCTMac"
    entry = files / "App/LCTMacApp.swift"
    entry.write_text(entry.read_text().replace("@main\n", "", 1))
    embedded = (files / "Services/EmbeddedTranslationService.swift").is_file()
    runner = (HERE / "Replay.swift").read_text().replace("#if HAS_EMBEDDED_ENGINE", "#if " + str(embedded).lower())
    (files / "App/Replay.swift").write_text(runner)
    if subprocess.run(["pgrep", "-x", "LCTMac"], stdout=subprocess.DEVNULL).returncode == 0:
        raise RuntimeError("Quit the running LCTMac before benchmarking.")
    command("./Scripts/dev-run.sh", "--no-launch", cwd=package)
    return package / "LCTMac.app"


def sample(app, audio, output, lane, video, case):
    params = (["--speech-selftest", audio, "--selftest-engine", "qwen3", "--selftest-output", output]
              if lane == "asr" else ["--replay", audio, output])
    start = time.monotonic()
    if lane in ("offline", "live"):
        params.append("--offline")
    if lane == "live":
        params.append("--live")
    # Use LaunchServices so the packaged app owns any TCC decisions.
    process = subprocess.Popen(["open", "-n", "-g", "-W", app, "--args", *params])
    if lane == "live":
        while process.poll() is None and time.monotonic() - start < 60:
            if Path(str(output) + ".ready").exists():
                command("ffplay", "-loglevel", "error", "-autoexit", "-ss", str(case["start"]),
                        "-t", str(case["length"]), "-x", "640", video, timeout=30)
                break
            time.sleep(.02)
    try:
        code = process.wait(timeout=120)
    except subprocess.TimeoutExpired:
        process.terminate()
        raise RuntimeError("App did not exit. Stop this session before another run.")
    data = json.loads(output.read_text()) if not code and output.exists() else {"failure": "launch"}
    data["wallMs"] = round((time.monotonic() - start) * 1000)
    return grade(case, data, lane)


def schedule(clips, repeat, builds, live):
    for i in range(clips):
        for rep in range(repeat):
            lanes = ["live"] if live else (["asr"] if not rep else []) + ["offline", "pipeline"]
            for lane in lanes:
                for key in (builds if (i + rep) % 2 == 0 else builds[::-1]):
                    yield i, rep, lane, key


def failures(summary):
    issues = []
    for lane, candidate in summary["new"].items():
        if candidate["completed"] != candidate["samples"]:
            issues.append(f"new {lane}: incomplete")
        old = summary.get("base", {}).get(lane)
        if not old:
            continue
        if old["completed"] != old["samples"] and lane != "offline":
            issues.append(f"base {lane}: unavailable comparison")
        if candidate["wordErrorRate"] > old["wordErrorRate"]:
            issues.append(f"{lane}: higher word error rate")
        if old["factRecall"] is not None and candidate["factRecall"] < old["factRecall"]:
            issues.append(f"{lane}: lower term recall")
    return issues


def report(revisions, rows, holdout=False):
    summary = {key: {mode: summarize([r for r in samples if r["lane"] == mode])
                     for mode in sorted({r["lane"] for r in samples})} for key, samples in rows.items()}
    issues = failures(summary)
    for key, samples in rows.items():
        if any(r["failure"] == "launch" for r in samples):
            issues.append(f"{key}: missing result or offline isolation failed")
        if key == "base" and any(r["lane"] == "offline" and not r["ok"] and r["failure"] != "ollama"
                                 for r in samples):
            issues.append("base: unexpected offline failure")
    manifest = "holdout.json" if holdout else "news.json"
    return dict(revisions=revisions, fixture=NEWS["sha256"], suite=manifest,
                cases=hashlib.sha256((HERE / manifest).read_bytes()).hexdigest(),
                os=platform.mac_ver()[0],
                chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                memory=int(subprocess.check_output(["sysctl", "-n", "hw.memsize"])),
                summary=summary, issues=issues, rows=rows)


def resolve(ref):
    return subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}"],
                                   text=True, cwd=ROOT).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD")
    parser.add_argument("--baseline", help="Alternate with this commit for every case and repetition")
    parser.add_argument("--video", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--holdout", action="store_true", help="Run the second speaker, separate from development clips")
    parser.add_argument("--live", action="store_true", help="Capture system audio during playback. Silence other apps first.")
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be positive")
    if args.out.exists():
        parser.error("Choose a new output path")
    revisions = {"base": resolve(args.baseline)} if args.baseline else {}
    revisions["new"] = resolve(args.ref)
    with tempfile.TemporaryDirectory(prefix="lct-product-") as tmp:
        scratch = Path(tmp)
        video = args.video.resolve() if args.video else scratch / "source.ogv"
        if not args.video:
            urllib.request.urlretrieve(NEWS["url"], video)
        if hashlib.sha256(video.read_bytes()).hexdigest() != NEWS["sha256"]:
            raise ValueError("Video checksum mismatch")
        apps = {}
        for key, revision in revisions.items():
            (scratch / key).mkdir()
            apps[key] = build(revision, scratch / key)
        rows = {key: [] for key in apps}
        clips = cases(args.holdout)
        for i, rep, lane, key in schedule(len(clips), args.repeat, list(apps), args.live):
            case = clips[i]
            audio = scratch / (case["id"] + ".wav")
            if not audio.exists():
                command("ffmpeg", "-loglevel", "error", "-ss", str(case["start"]), "-i", video,
                        "-t", str(case["length"]), "-ac", "1", "-ar", "16000", "-vn", audio)
            out = scratch / f"{key}-{case['id']}-{rep}-{lane}.json"
            row = sample(apps[key], audio, out, lane, video, case)
            rows[key].append(dict(row, repeat=rep + 1))
            print(key, row, flush=True)
        result = report(revisions, rows, args.holdout)
        with args.out.open("x") as stream:
            json.dump(result, stream, indent=2)
            stream.write("\n")
        from scorecard import table
        print(table(result))
        if result["issues"]:
            raise SystemExit(", ".join(result["issues"]))


if __name__ == "__main__":
    main()
