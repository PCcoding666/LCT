#!/bin/sh
set -eu
if [ "$#" -ne 1 ]; then
    echo "usage: version-stamp.sh <Info.plist>" >&2
    exit 1
fi
exec /usr/bin/python3 - "$1" "$(dirname "$0")/../VERSION" <<'PY'
import os
from pathlib import Path
import plistlib
import re
import stat
import sys
import tempfile

target, default = map(Path, sys.argv[1:])
if target.is_symlink() or not target.is_file():
    sys.exit("Expected a regular Info.plist")
version = os.getenv("RELEASE_VERSION") or default.read_text(encoding="ascii").removesuffix("\n")
build = os.getenv("BUILD_NUMBER") or "0"
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
    sys.exit("Expected an x.y.z release version")
if not re.fullmatch(r"[0-9]+", build):
    sys.exit("Expected a decimal build number")

original = target.read_bytes()
values = plistlib.loads(original)
if (values.get("CFBundleShortVersionString"), values.get("CFBundleVersion")) != ("__LCT_VERSION__", "__LCT_BUILD__"):
    sys.exit("Expected both version placeholders in an unstamped plist")
values.update(CFBundleShortVersionString=version, CFBundleVersion=build)
fmt = plistlib.FMT_BINARY if original.startswith(b"bplist") else plistlib.FMT_XML
data = plistlib.dumps(values, fmt=fmt, sort_keys=False)
with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as stream:
    tmp = Path(stream.name)
    try:
        stream.write(data)
        stream.close()
        tmp.chmod(stat.S_IMODE(target.stat().st_mode))
        os.replace(tmp, target)
    finally:
        tmp.unlink(missing_ok=True)
PY
