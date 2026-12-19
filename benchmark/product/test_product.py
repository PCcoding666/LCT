import unittest
from run import counts, grade, summarize


class ProductTests(unittest.TestCase):
    def test_counts_handle_insertions_and_spoken_numbers(self):
        self.assertEqual(counts("The thirty fifth president", "the 35th President."), (0, 3))
        self.assertEqual(counts("A B C D", "a X c d e"), (2, 4))

    def test_blocked_start_cannot_pass_or_vanish_from_denominator(self):
        case = dict(id="news", reference="at age 43", facts=["43", "岁"])
        missing = grade(case, {})
        partial = grade(case, dict(started=True, source="At age 43", translated="年龄43", complete=True,
                                   firstSourceMs=120, firstTranslationMs=450))
        self.assertEqual(partial["hits"], 1)
        self.assertEqual(missing["errors"], 3)
        self.assertFalse(missing["ok"])
        self.assertFalse(grade(case, dict(started=True, translated="43 岁"))["ok"])
        self.assertEqual(summarize([missing, partial])["factRecall"], 0.25)
        self.assertEqual(summarize([missing, partial])["firstSourceMs"], 120)
        self.assertNotIn("translated", partial)

    def test_lost_final_and_markers_are_failures(self):
        case = dict(id="a", reference="one", facts=["一"])
        row = dict(started=True, source="one", translated="一", complete=False)
        self.assertFalse(grade(case, row)["ok"])
        row.update(complete=True, translated="一</think>")
        self.assertFalse(grade(case, row)["ok"])
        row.update(translated="一")
        self.assertTrue(grade(case, row)["ok"])

    def test_pairs_keep_equal_work_and_alternate_order(self):
        from run import schedule
        rows = list(schedule(2, 3, ["base", "new"], False))
        self.assertEqual(len(rows), 28)
        self.assertEqual(rows[:2], [(0, 0, "asr", "base"), (0, 0, "asr", "new")])
        self.assertEqual(rows[6:8], [(0, 1, "offline", "new"), (0, 1, "offline", "base")])
        self.assertEqual(rows[14], (1, 0, "asr", "new"))
        self.assertEqual(list(schedule(1, 1, ["new"], True)), [(0, 0, "live", "new")])

    def test_regression_gate_handles_failed_launch_and_accuracy(self):
        from run import failures
        good = dict(completed=3, samples=3, wordErrorRate=0, factRecall=1)
        base = dict(pipeline=good, offline=dict(good, completed=0, wordErrorRate=1, factRecall=0))
        self.assertFalse(failures({"base": base, "new": {"pipeline": good, "offline": good}}))
        for key, value in [("completed", 2), ("wordErrorRate", .1), ("factRecall", .8)]:
            with self.subTest(key=key):
                self.assertTrue(failures({"base": base, "new": {"pipeline": dict(good, **{key:value})}}))
        self.assertTrue(failures({"base": {"pipeline": dict(good, completed=0)}, "new": {"pipeline": good}}))

    def test_holdout_is_distinct_and_uses_the_same_recording(self):
        from run import cases
        main = cases(False)
        fresh = cases(True)
        self.assertTrue(main and fresh)
        for item in fresh:
            self.assertTrue(all(i["start"] + i["length"] <= item["start"] for i in main))

    def test_offline_control_cannot_hide_a_broken_harness(self):
        from run import report
        case = dict(id="test", reference="test", facts=["测试"])
        candidate = grade(case, dict(started=True, source="test", translated="测试", complete=True), "offline")
        for error in ["launch", "speech", "capture", "ollama"]:
            baseline = grade(case, dict(failure=error), "offline")
            result = report({}, {"base": [baseline], "new": [candidate]})
            self.assertEqual(bool(result["issues"]), error != "ollama")

    def test_first_translation_total_preserves_paired_times_and_partial_samples(self):
        case = dict(id="x", reference="text", facts=["原文"])
        ready = dict(started=True, source="text", translated="原文", complete=True)
        rows = [grade(case, dict(ready, startMs=start, loadMs=load, firstTranslationMs=first))
                for start, load, first in [(1, 2, 900), (500, 3, 100), (400, 800, 1)]]
        stats = summarize(rows + [grade(case, {})])
        self.assertEqual(stats["readyToTranslationMs"], 903)
        self.assertEqual(stats["readyToTranslationMsP95"], 1201)
        self.assertEqual(stats["readyToTranslationMsN"], 3)
        self.assertEqual(stats["hits"], 3)
        self.assertEqual(stats["facts"], 4)

    def test_table_distinguishes_unavailable_performance_and_failed_attempts(self):
        from scorecard import table
        case = dict(id="x", reference="text", facts=["原文"])
        blocked = summarize([grade(case, {"failure": "ollama"}, "offline")])
        md = table(dict(revisions={"new": "ab123456"}, summary={"new": {"offline": blocked}}))
        self.assertIn("0/1", md)
        self.assertIn("—", md)
        self.assertNotIn("None", md)

    def test_published_table_matches_pinned_measurements(self):
        import hashlib
        import json
        from run import HERE, ROOT, NEWS
        from scorecard import table
        published = json.loads((HERE / "results.json").read_text())
        self.assertEqual(published["fixture"], NEWS["sha256"])
        self.assertEqual(published["cases"], hashlib.sha256((HERE / published["suite"]).read_bytes()).hexdigest())
        self.assertNotIn("rows", published)
        self.assertIn(table(published), (ROOT / "README.md").read_text())
