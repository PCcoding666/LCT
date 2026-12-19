import unittest
from check_repo import violations, validate_title, release_signature


class RepositoryContracts(unittest.TestCase):
    def test_rejects_archived_targets_and_unsafe_launchers(self):
        for path, text in (
            ("windows/LCT.csproj", ""), (".github/workflows/build.yaml", "    runs-on: windows-2025"),
            ("macos/test.sh", "exec swift run -c release LCTMac"),
            ("macos/Scripts/check.sh", '    "$ROOT/.build/release/LCTMac" --test'),
            ("macos/Tests/LCTMacTests/BrokenTests.swift", "    func testinvalid() {}"),
            ("macos/LCTMac/App/Bad.swift", "class name {}"),
            ("macos/LCTMac/Services/A.swift", "  struct Thing {}"),
            ("macos/LCTMac/Models/B.swift", "    var WrongCase = true"),
        ):
            with self.subTest(path=path):
                self.assertTrue(list(violations(path, text)))

    def test_artifacts_secrets_and_private_data(self):
        for path in ["LCT.dmg", "LCT.pkg", "tmp/test.log", ".env.local", "key.p12",
                     "report.selftest.json", "macos/LCTMac.app/Contents/MacOS/LCTMac",
                     ".codex/config.toml", "transcript.jsonl", "history.sqlite-shm"]:
            with self.subTest(path=path):
                self.assertTrue(list(violations(path, "")))
        self.assertTrue(list(violations("src.py", 'token = "gh' + 'p_' + 'X' * 36 + '"')))
        self.assertFalse(list(violations("macos/package-app.sh", 'cp "$BIN_PATH/LCTMac" "$APP"')))
        self.assertFalse(list(violations("docs/WINDOWS_ARCHIVE.md", "Do not use swift run.")))

    def test_scoped_change(self):
        self.assertTrue(validate_title("fix(macos): preserve captions on stop"))
        self.assertFalse(validate_title("fix: caption"))

    def test_release_requires_timestamp_developer_id_and_runtime(self):
        good = "Authority=Developer ID Application: Example (TEAM)\nTimestamp=Dec 19\nCodeDirectory v=20500 flags=0x10000(runtime)\n"
        self.assertTrue(release_signature(good))
        for field in ("Timestamp=", "Developer ID Application", "runtime"):
            self.assertFalse(release_signature(good.replace(field, "")))

    def test_missing_local_guide_is_rejected_but_urls_and_anchors_are_skipped(self):
        from check_repo import missing_links
        text = "[ok](../README.md#usage) [url](https://example.org/doc) [broken](./missing.md) [part](#here)"
        self.assertEqual(list(missing_links("macos/TESTING.md", text)), ["missing local target ./missing.md"])
