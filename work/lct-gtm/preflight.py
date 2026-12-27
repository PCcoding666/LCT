"""Read-only LCT desktop distribution inventory. No launch, account writes or network telemetry."""
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[2]
REPO = "PCcoding666/LCT"
DOCS = ["README.md", "macos/README.md", "macos/QUICK_START.md", "macos/USER_MANUAL.md", "macos/USER_GUIDE.md"]


def local_docs():
    warnings = []
    for filename in DOCS:
        path = ROOT / filename
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if re.search(r"github\.com/your-repo|support@example\.com|MIT License|使用 MIT 许可证|com\.yourcompany|系统音频.{0,20}无需任何?权限|自动保存所有翻译|2\.5GB|macOS 12\.0\+", line):
                warnings.append(f"{filename}#{number} check text")
            for url in re.findall(r'\]\(([^)]+)\)', line):
                if url.startswith(("http:", "https:", "mailto:", "#")):
                    continue
                if not (path.parent / unquote(url.split("#")[0])).exists():
                    warnings.append(f"{filename}#{number} broken relative link")
    return warnings


def gh_read(resource):
    """Only GET a fixed release resource. Do not return stderr, secrets or transcripts."""
    raw = subprocess.run(
        ["gh", "api", "--method", "GET", f"repos/{REPO}/{resource}"],
        cwd=ROOT, check=True, capture_output=True, text=True, timeout=25
    )
    return json.loads(raw.stdout)


def public_assets(releases):
    return [dict(tag=r["tag_name"], name=a["name"], url=a["browser_download_url"],
                 channel="beta" if r.get("prerelease") else "stable")
            for r in releases if r["draft"] is False for a in r["assets"]
            if a["name"].lower().endswith((".dmg", ".pkg")) and a["state"] == "uploaded"
            and a["size"] > 0 and a["browser_download_url"].startswith("https://github.com/"+REPO+"/releases/download/")]


def inventory(fetch=gh_read):
    report = {"repo": REPO, "checked": datetime.now().astimezone().isoformat(timespec="seconds"),
              "docs_flags": local_docs(), "installed_on_clean_mac": "unverified",
              "checkout_and_entitlement": "unverified"}
    failed = (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError, AttributeError)
    try:
        report["master"] = fetch("commits/master")["sha"][:12]
    except failed:
        report["master"] = "unknown"
    try:
        rows = []
        for page in range(1, 11):
            batch = fetch(f"releases?per_page=100&page={page}")
            if not isinstance(batch, list):
                raise TypeError()
            rows.extend(batch)
            if len(batch) < 100:
                break
        else:
            raise ValueError("incomplete pagination")
        assets = public_assets(rows)
        report["github_dmg_pkg"] = {"status": "candidate_only" if assets else "none_listed",
                                    "public_releases":sum(r["draft"] is False for r in rows),
                                    "assets":assets}
    except failed:
        report["github_dmg_pkg"] = {"status":"unknown"}
    try:
        data = fetch("actions/artifacts?name=LCT-macOS-dmg&per_page=100")
        report["actions_dmg"] = {"count":data["total_count"],
            "unexpired_first_page":sum(a["expired"] is False for a in data["artifacts"])}
    except failed:
        report["actions_dmg"] = {"status":"unknown"}
    return report


def self_test():
    def release(name, draft=False, beta=False):
        return {"tag_name":"test","draft":draft,"prerelease":beta,
                "assets":[{"name":name,"size":123,"state":"uploaded",
                           "browser_download_url":"https://github.com/"+REPO+"/releases/download/test/"+name}]}
    assert not public_assets([release("mac.dmg",True), release("win.exe"), release("src.zip")])
    assert public_assets([release("mac.DMG",beta=True)])[0]["channel"] == "beta"
    assert public_assets([release("mac.pkg")])[0]["channel"] == "stable"
    def offline(_):
        raise TimeoutError()
    assert inventory(offline)["github_dmg_pkg"]["status"] == "unknown"
    def many(endpoint):
        if "page=100&page=1" in endpoint:
            return [release("win.exe")] * 100
        if "page=100&page=2" in endpoint:
            return [release("mac.dmg")]
        raise TimeoutError()
    assert inventory(many)["github_dmg_pkg"]["status"] == "candidate_only"
    assert not local_docs(), local_docs()
    print("OK: excluded draft/Windows/source, beta, stable, unreachable, pagination, docs")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    elif not sys.argv[1:]:
        print(json.dumps(inventory(), indent=2, ensure_ascii=False))
    else:
        raise SystemExit("usage: python3 preflight.py [--self-test]")
