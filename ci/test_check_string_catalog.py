"""Tests for ci/check_string_catalog.py. Run: python3 -m unittest discover -s ci -p 'test_*.py'"""

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check_string_catalog.py"
sys.path.insert(0, str(SCRIPT.parent))
import check_string_catalog  # noqa: E402

PHONE_TARGETS = ("HermesMobile", "HermesLiveActivityWidget", "HermesNotificationService")
WATCH = "JarvisWatchApp"
WATCH_TARGETS = (WATCH, "JarvisWatchWidgets")
TARGETS = PHONE_TARGETS + WATCH_TARGETS


class CheckStringCatalogTests(unittest.TestCase):
    """Runs the script the way CI does, against a fake DerivedData and catalog."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.source = self.root / "View.swift"
        self.source.write_text("// source\n")

    def tearDown(self):
        self.directory.cleanup()

    def stringsdata(self, target, keys, source=None, arch="arm64", table="Localizable", platform=None):
        """Write one source's .stringsdata for `target`, into the folder `platform` builds in."""
        # The embedded Watch app and its widget build for the watch platform, beside the iOS targets' folder.
        platform = platform or ("watchsimulator" if target in WATCH_TARGETS else "iphonesimulator")
        folder = (self.root / "dd" / "Build" / "Intermediates.noindex" / "HermesMobile.build"
                  / f"Debug-{platform}" / f"{target}.build" / "Objects-normal" / arch)
        folder.mkdir(parents=True, exist_ok=True)
        entries = [{"key": key, "location": {"startingLine": line}} for key, line in keys]
        path = folder / f"{(source or self.source).stem}.stringsdata"
        # One file per source holds every table that source uses, like the compiler's output.
        data = json.loads(path.read_text()) if path.exists() else {"source": str(source or self.source), "tables": {}}
        data["tables"].setdefault(table, []).extend(entries)
        path.write_text(json.dumps(data))

    def every_target(self, keys):
        for target in TARGETS:
            self.stringsdata(target, keys)

    def run_check(self, catalog_keys):
        catalog = self.root / "Localizable.xcstrings"
        catalog.write_text(json.dumps({"strings": {key: {} for key in catalog_keys}}))
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--derived-data", str(self.root / "dd"), "--catalog", str(catalog)],
            capture_output=True, text=True, env={"PATH": "/usr/bin:/bin"},
        )

    def two_catalogs(self, phone, watch):
        """Target => catalog, with the phone's three targets on one file and the Watch's two on another."""
        paths = {"phone": self.root / "phone.xcstrings", "watch": self.root / "watch.xcstrings"}
        for name, keys in (("phone", phone), ("watch", watch)):
            paths[name].write_text(json.dumps({"strings": {key: {} for key in keys}}))
        return {target: (paths["watch"] if target in WATCH_TARGETS else paths["phone"]) for target in TARGETS}

    def test_passes_when_catalog_covers_every_key_including_extra_stale_ones(self):
        self.every_target([("Send", 3)])
        self.stringsdata("HermesMobile", [("Send", 3)], arch="x86_64")
        result = self.run_check(["Send", "Old stale key"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("covers all 1 extracted keys", result.stdout)

    def test_missing_key_fails_and_names_source_line_and_targets(self):
        self.every_target([("Send", 3), ("Retry %@", 9)])
        result = self.run_check(["Send"])
        self.assertEqual(result.returncode, 1)
        self.assertIn('"Retry %@"', result.stdout)
        self.assertIn("View.swift:9", result.stdout)
        self.assertIn(f"[{', '.join(sorted(TARGETS))}]", result.stdout)

    def test_ignores_other_tables_and_sources_deleted_since_the_build(self):
        self.every_target([("Send", 3)])
        self.stringsdata("HermesMobile", [("Shortcut phrase", 1)], table="AppShortcuts")
        self.stringsdata("HermesMobile", [("Gone", 2)], source=self.root / "Deleted.swift")
        result = self.run_check(["Send"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # The mixed-table file still contributes its Localizable key.
        self.assertEqual(self.run_check([]).returncode, 1)

    def test_missing_target_output_is_an_error_not_a_pass(self):
        self.stringsdata("HermesMobile", [("Send", 3)])
        result = self.run_check(["Send"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no .stringsdata files for HermesLiveActivityWidget", result.stderr)

    def test_the_watch_is_read_from_its_watch_simulator_build_folder(self):
        for target in PHONE_TARGETS:
            self.stringsdata(target, [("Send", 3)])
        call_view = self.root / "CallView.swift"
        call_view.write_text("// source\n")
        self.stringsdata(WATCH, [("Mute", 5)], source=call_view)
        widget_view = self.root / "StatusWidget.swift"
        widget_view.write_text("// source\n")
        self.stringsdata("JarvisWatchWidgets", [("Requests", 7)], source=widget_view)
        result = self.run_check(["Send", "Mute", "Requests"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("covers all 3 extracted keys", result.stdout)

        # The same Watch output sitting in the iOS targets' folder is not taken for a Watch build.
        builds = self.root / "dd" / "Build" / "Intermediates.noindex" / "HermesMobile.build"
        shutil.rmtree(builds / "Debug-watchsimulator")
        self.stringsdata(WATCH, [("Mute", 5)], source=call_view, platform="iphonesimulator")
        self.stringsdata("JarvisWatchWidgets", [("Requests", 7)], source=widget_view, platform="iphonesimulator")
        result = self.run_check(["Send", "Mute", "Requests"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no .stringsdata files for JarvisWatchApp", result.stderr)

        # The Watch app back in place, the widget extension is read from the watch folder too.
        self.stringsdata(WATCH, [("Mute", 5)], source=call_view)
        result = self.run_check(["Send", "Mute", "Requests"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no .stringsdata files for JarvisWatchWidgets", result.stderr)

    def test_build_folder_follows_the_configuration_to_the_watch_platform(self):
        folder = check_string_catalog.build_folder
        self.assertEqual(folder("Debug-iphonesimulator", True), "Debug-watchsimulator")
        self.assertEqual(folder("Release-iphoneos", True), "Release-watchos")
        self.assertEqual(folder("Debug-iphonesimulator", False), "Debug-iphonesimulator")

    def test_a_key_need_only_be_in_the_catalogs_of_the_targets_that_compile_it(self):
        # "Mute" is the Watch's alone: the phone's catalog lacking it is no failure.
        keys = {"Send": {("View.swift", 3): {"HermesMobile", WATCH}},
                "Mute": {("CallView.swift", 5): {WATCH}}}
        catalogs = self.two_catalogs(phone=["Send"], watch=["Send", "Mute"])
        self.assertEqual(check_string_catalog.missing_keys(keys, catalogs), {})

    def test_a_key_missing_from_one_targets_catalog_is_reported_against_that_catalog(self):
        keys = {"Send": {("View.swift", 3): {"HermesMobile", WATCH}}}
        catalogs = self.two_catalogs(phone=["Send"], watch=["Mute"])
        self.assertEqual(check_string_catalog.missing_keys(keys, catalogs), {("Send", WATCH): self.root / "watch.xcstrings"})

    def test_each_checked_target_names_a_catalog_that_exists(self):
        for target, (catalog, _) in check_string_catalog.TARGETS.items():
            self.assertTrue((check_string_catalog.REPO / catalog).is_file(), f"{target}: {catalog}")
        self.assertNotEqual(check_string_catalog.TARGETS[WATCH][0], check_string_catalog.TARGETS["HermesMobile"][0])
        # The Watch widget bundles the Watch app's catalog, and builds for the watch platform like it.
        self.assertEqual(check_string_catalog.TARGETS["JarvisWatchWidgets"], check_string_catalog.TARGETS[WATCH])


if __name__ == "__main__":
    unittest.main()
