"""The arithmetic and the failure report of ci/xcloud_check.py. No network.

    python3 -m unittest discover -s ci -p 'test_*.py'
"""

import datetime as dt
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import xcloud_check as x  # noqa: E402

UTC = dt.timezone.utc


def at(*parts):
    return dt.datetime(*parts, tzinfo=UTC)


class CycleTests(unittest.TestCase):
    def test_the_cycle_holds_now_and_rolls_over_the_year(self):
        self.assertEqual(x.cycle_bounds(at(2026, 12, 24, 23, 0), day=21, hhmm="15:38"),
                         (at(2026, 12, 21, 15, 38), at(2027, 1, 21, 15, 38)))
        self.assertEqual(x.cycle_bounds(at(2027, 1, 21, 15, 37), day=21, hhmm="15:38"),
                         (at(2026, 12, 21, 15, 38), at(2027, 1, 21, 15, 38)))
        self.assertEqual(x.cycle_bounds(at(2027, 1, 21, 15, 38), day=21, hhmm="15:38"),
                         (at(2027, 1, 21, 15, 38), at(2027, 2, 21, 15, 38)))


class UsageTests(unittest.TestCase):
    def test_a_build_counts_from_start_to_finish_and_a_running_one_so_far(self):
        now = at(2026, 12, 24, 22, 10)
        done = {"startedDate": "2026-12-24T21:54:41.949Z", "finishedDate": "2026-12-24T22:04:35.938Z"}
        self.assertEqual(round(x.run_minutes(done, now), 1), 9.9)
        self.assertEqual(x.run_minutes({"startedDate": "2026-12-24T22:00:00Z", "finishedDate": None}, now), 10.0)
        self.assertEqual(x.run_minutes({"startedDate": None}, now), 0.0)

    def test_only_this_cycle_counts_and_today_is_the_owners_day(self):
        now = at(2026, 12, 25, 3, 0)  # still December 24 in New York
        runs = [
            {"attributes": {"createdDate": "2026-12-24T21:54:18Z", "startedDate": "2026-12-24T21:54:00Z",
                            "finishedDate": "2026-12-24T22:04:00Z"}},
            {"attributes": {"createdDate": "2026-12-22T10:00:00Z", "startedDate": "2026-12-22T10:00:00Z",
                            "finishedDate": "2026-12-22T10:20:00Z"}},
            {"attributes": {"createdDate": "2026-12-20T10:00:00Z", "startedDate": "2026-12-20T10:00:00Z",
                            "finishedDate": "2026-12-20T11:00:00Z"}},  # the cycle before
        ]
        used_cycle, used_today = x.used_minutes(runs, now)
        self.assertEqual((round(used_cycle), round(used_today)), (30, 10))


class AllowanceTests(unittest.TestCase):
    NOW = at(2026, 12, 24, 23, 0)  # day 4 of a 31 day cycle

    def test_unused_days_carry_over_up_to_the_days_ceiling(self):
        state = x.allowance(self.NOW, used_cycle=10, used_today=10, estimate=10)
        self.assertEqual((state["days_total"], state["day_index"]), (31, 4))
        self.assertEqual(round(state["rate"], 1), 46.5)
        self.assertTrue(state["ok"])
        self.assertEqual(round(state["available"]), 110)  # the day's ceiling, 120 - 10, is the limit

    def test_a_full_day_a_cycle_ahead_of_its_pace_and_a_spent_cycle_all_refuse(self):
        day_full = x.allowance(self.NOW, used_cycle=130, used_today=115, estimate=10)
        self.assertFalse(day_full["ok"])
        self.assertIn("today already used", day_full["reason"])
        ahead = x.allowance(self.NOW, used_cycle=180, used_today=0, estimate=10)
        self.assertFalse(ahead["ok"])
        self.assertIn("share", ahead["reason"])
        spent = x.allowance(at(2027, 1, 20, 12, 0), used_cycle=1435, used_today=0, estimate=10)
        self.assertFalse(spent["ok"])
        self.assertIn("cycle", spent["reason"])

    def test_a_typical_build_is_the_median_of_the_newest_five(self):
        self.assertEqual(x.typical_minutes([], default=20), 20)
        self.assertEqual(x.typical_minutes([9.8, 0.2, 11.0, 30.0, 10.0, 10.5, 99.0]), 10.5)


class FailureReportTests(unittest.TestCase):
    def test_errors_and_failed_tests_are_listed_once_and_warnings_are_not(self):
        issues = [
            {"attributes": {"issueType": "WARNING", "message": "unused variable"}},
            {"attributes": {"issueType": "ERROR", "message": "cannot find 'Foo'\n in scope",
                            "fileSource": {"path": "JarvisWatchApp/HomeView.swift", "lineNumber": 12}}},
            {"attributes": {"issueType": "ERROR", "message": "cannot find 'Foo'\n in scope",
                            "fileSource": {"path": "JarvisWatchApp/HomeView.swift", "lineNumber": 12}}},
        ]
        results = [
            {"attributes": {"status": "SUCCESS", "className": "A", "name": "testOne()"}},
            {"attributes": {"status": "FAILURE", "className": "WatchWireTests", "name": "testRoundTrip()",
                            "message": "XCTAssertEqual failed"}},
        ]
        self.assertEqual(x.describe_failures(issues, results), [
            "JarvisWatchApp/HomeView.swift:12: error: cannot find 'Foo' in scope",
            "Test case 'WatchWireTests.testRoundTrip()' failed: XCTAssertEqual failed",
        ])


class JudgeTests(unittest.TestCase):
    def test_a_few_failed_tests_go_to_github_and_errors_or_many_tests_fail(self):
        self.assertEqual(x.judge_failure(0, 1)[0], "fallback")
        self.assertEqual(x.judge_failure(0, x.FLAKY_LIMIT)[0], "fallback")
        self.assertEqual(x.judge_failure(0, x.FLAKY_LIMIT + 1)[0], "failed")
        self.assertEqual(x.judge_failure(2, 0)[0], "failed")
        self.assertEqual(x.judge_failure(1, 1)[0], "failed")
        self.assertEqual(x.judge_failure(0, 0)[0], "failed")


class NoKeyTests(unittest.TestCase):
    def test_without_the_key_the_verdict_is_fallback_and_nothing_is_called(self):
        saved = {k: os.environ.pop(k, None) for k in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_P8", "GITHUB_OUTPUT")}
        try:
            self.assertEqual(x.check("some-branch", "abc"), 0)
        finally:
            for key, value in saved.items():
                if value is not None:
                    os.environ[key] = value


if __name__ == "__main__":
    unittest.main()
