from collections import Counter
from html.parser import HTMLParser
import json
from pathlib import Path
import unittest
from urllib.parse import urlsplit


SITE = Path(__file__).resolve().parent
PUBLIC = SITE / "dist"


class Markup(HTMLParser):
    def __init__(self):
        super().__init__()
        self.tags = []
        self.text = []
        self.feed((PUBLIC / "index.html").read_text(encoding="utf-8"))

    def handle_starttag(self, tag, attrs):
        self.tags.append((tag, dict(attrs)))

    def handle_data(self, data):
        self.text.append(data)


class LandingPage(unittest.TestCase):
    def setUp(self):
        doc = Markup()
        self.tags = doc.tags
        self.text = " ".join(" ".join(doc.text).split())

    def test_unique_controls_and_valid_references(self):
        ids = Counter(attrs["id"] for _, attrs in self.tags if "id" in attrs)
        self.assertEqual([key for key, count in ids.items() if count > 1], [])
        for tag, attrs in self.tags:
            for name in ("aria-controls", "aria-labelledby"):
                for ref in attrs.get(name, "").split():
                    self.assertIn(ref, ids)
            for name in ("href", "src"):
                if name not in attrs:
                    continue
                link = urlsplit(attrs[name])
                if link.netloc:
                    self.assertEqual((tag, link.scheme), ("a", "https"))
                elif link.path:
                    asset = (PUBLIC / link.path).resolve()
                    self.assertTrue(asset.is_relative_to(PUBLIC) and asset.is_file(), asset)
                else:
                    self.assertIn(link.fragment, ids)

    def test_downloads_use_one_mac_release(self):
        links = [attrs for tag, attrs in self.tags if tag == "a"]
        primary = [a["href"] for a in links if "data-download" in a]
        self.assertTrue(primary)
        self.assertEqual(len(set(primary)), 1)
        dmg = primary[0]
        self.assertRegex(dmg, r"^https://github\.com/PCcoding666/LCT/releases/download/macos-[^/]+/LCT-[^/]+-arm64\.dmg$")
        hrefs = [a["href"] for a in links]
        self.assertIn(dmg + ".sha256", hrefs)
        self.assertIn(dmg[:-4] + ".zip", hrefs)
        self.assertIn(dmg.rsplit("/", 1)[0].replace("/download/", "/tag/"), hrefs)

    def test_public_metrics_match_product_benchmark(self):
        data = json.loads((SITE.parent / "benchmark/product/results.json").read_text())
        for build in ("base", "new"):
            ms = data["summary"][build]["pipeline"]["firstTranslationMs"]
            self.assertIn(f"{ms / 1000:.2f} s", self.text)
        offline = data["summary"]["new"]["offline"]
        self.assertIn(f'{offline["completed"]} / {offline["samples"]}', self.text)


if __name__ == "__main__":
    unittest.main()
