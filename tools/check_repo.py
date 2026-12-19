"""Small offline checks shared by the development and release jobs."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[1]
FORBIDDEN = re.compile(
    r"(^|/)(windows|\.build|DerivedData|\.codex|\.workbuddy-ai|xcuserdata|[^/]+\.app)/"
    r"|(^|/)(\.env(\..*)?|transcript(s)?\.(txt|jsonl?|srt)|history\.sqlite.*)$"
    r"|\.(log|xcarchive|dmg|pkg|p12|p8|key|mobileprovision|provisionprofile|selftest\.json)$", re.I)
CREDENTIAL = re.compile(
    r"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----|gh[pousr]_[a-zA-Z0-9]{36,}|github_pat_[A-Za-z0-9_]{60,}"
    r"|(?:sk-(?:proj-)?|AKIA)[A-Za-z0-9_-]{24,}|https?://[^/\s:@]+:[^/\s@]+@")
LAUNCH = re.compile(r"\bswift\s+run\b|\.build/[^\s]+/LCTMac[\"']?(?:\s|$)")
DECLARATION = re.compile(
    r"^(\s*)(?:(?:public|private|internal|static|final|mutating|override|fileprivate|nonisolated|class(?= +(?:func|var) )) +)*"
    r"(class|actor|struct|enum|protocol|func|var) +(\w+)")


def validate_title(title):
    return bool(re.fullmatch(r"[a-z]+\([\w./-]+\)!?: \S.*", title))


def release_signature(description):
    return all(re.search(rule, description, re.M) for rule in
               (r"^Authority=Developer ID Application: .+", r"^Timestamp=.+", r"flags=.*\bruntime\b"))


def missing_links(path, text):
    for link in re.findall(r"\]\(([^)\s]+)\)", text):
        url = urlsplit(link)
        if url.scheme or url.netloc or not url.path:
            continue
        target = (ROOT / path).parent / unquote(url.path)
        if not target.resolve().is_relative_to(ROOT) or not target.exists():
            yield f"missing local target {url.path}"


def violations(path, text):
    if path.endswith(".md"):
        yield from missing_links(path, text)
    if FORBIDDEN.search(path):
        yield "tracked private file, build artifact or archived target"
    if CREDENTIAL.search(text.replace("://user:pass@", "://") if "/Tests/" in path else text):
        yield "possible credential"
    if path.startswith(".github/workflows/") and re.search(r"\bwindows-(?:latest|\d+)", text, re.I):
        yield "archived runner"
    if path.startswith("macos/LCTMac/") and path.endswith(".swift"):
        if path.split("/")[2] not in {"Models", "Views", "ViewModels", "Services", "Utils", "App"}:
            yield "unassigned Swift source"
    for i, line in enumerate(text.splitlines(), 1):
        if path.endswith((".sh", ".yml", ".yaml")) and LAUNCH.search(line.split("#", 1)[0]):
            yield f"{i} unpackaged launch"
        if not path.endswith(".swift"):
            continue
        decl = DECLARATION.match(line)
        if not decl:
            continue
        indent, kind, name = decl.groups()
        if "\t" in indent or len(indent) % 4:
            yield f"{i} declaration indentation"
        if kind in ("class", "actor", "struct", "enum", "protocol") and name[0].islower():
            yield f"{i} type name"
        if kind in ("func", "var") and name[0].isupper():
            yield f"{i} member name"
        if kind == "func" and "/Tests/" in path and re.match("test[a-z]", name):
            yield f"{i} test name"


def check_release(app):
    contents = app / "Contents"
    with (contents / "Info.plist").open("rb") as f:
        info = plistlib.load(f)
    if (info.get("CFBundleIdentifier") != "com.lct.mac"
            or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", info["CFBundleShortVersionString"])
            or not re.fullmatch(r"[0-9]+", info["CFBundleVersion"])):
        sys.exit("Unexpected bundle identity or version")
    for rel in ("MacOS/LCTMac", "Frameworks/llama.framework/llama", "Resources/Licenses/llama.cpp-MIT.txt",
                "Resources/Licenses/LCT-Apache-2.0.txt", "Resources/Licenses/Qwen2.5-Apache-2.0.txt", "Resources/Licenses/THIRD-PARTY-NOTICES.txt"):
        if not (contents / rel).is_file():
            sys.exit(f"Missing release resource {rel}")
    if not any((contents / "Resources/mlx-swift_Cmlx.bundle").rglob("*.metallib")):
        sys.exit("Missing MLX Metal shaders")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    for item in (app, contents / "Frameworks/llama.framework"):
        description = subprocess.check_output(["codesign", "-dvvv", item], stderr=subprocess.STDOUT, text=True)
        if not release_signature(description):
            sys.exit(f"{item.name} requires Developer ID Application, hardened runtime and secure timestamp")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--release", type=Path)
    parser.add_argument("--title")
    args = parser.parse_args()
    if args.release:
        return check_release(args.release)
    title = args.title
    if os.getenv("GITHUB_EVENT_NAME") == "pull_request":
        title = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())["pull_request"]["title"]
    errors = []
    if title and not validate_title(title):
        errors.append("Expected a scoped PR title such as fix(macos): preserve captions")
    paths = subprocess.check_output(["git", "ls-files", "-z"], cwd=ROOT).decode().split("\0")
    for name in filter(None, paths):
        path = ROOT / name
        if not path.is_file() or path.is_symlink():
            continue
        data = path.read_bytes()
        text = "" if b"\0" in data else data.decode("utf8", errors="replace")
        errors.extend(f"{name} {msg}" for msg in violations(name, text))
    if errors:
        sys.exit("\n".join(errors))


if __name__ == "__main__":
    main()
