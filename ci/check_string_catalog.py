#!/usr/bin/env python3
"""Fail when a UI string the compiler extracted is missing from the catalog its target bundles.

The app, Live Activity widget, Notification Service Extension, Watch app and Watch widget
extension build with SWIFT_EMIT_LOC_STRINGS=YES, so every Swift compile already writes a
`.stringsdata` file listing the localizable keys that source file uses. This reads those files
from an existing build (no extra build) and checks each `Localizable` key against the
String Catalog of every target that compiled it. The three iOS targets share one catalog
and the Watch app and its widget extension share another. Only presence is checked: stale catalog keys and
`shouldTranslate: false` entries never fail it, and empty translations are
LocalizationCatalogTests' job.

PR CI runs it after the build; locally:

    python3 ci/check_string_catalog.py --derived-data <DerivedData path>
"""

import argparse
import json
import os
from pathlib import Path
import sys

REPO = Path(__file__).resolve().parent.parent
TABLE = "Localizable"
PHONE_CATALOG = "HermesMobile/Resources/Localizable.xcstrings"
# Target => [the catalog it bundles, whether it builds for the watch platform]. The share
# extension bundles no catalog and uses English literals (docs/agents/i18n.md), so its keys are
# not checked. The Watch app carries its own catalog and its widget extension bundles the same
# file, and because both are embedded in the iOS app they build for the watch platform even in
# a simulator build: their intermediates sit in Debug-watchsimulator, beside the iOS targets'
# Debug-iphonesimulator.
TARGETS = {
    "HermesMobile": [PHONE_CATALOG, False],
    "HermesLiveActivityWidget": [PHONE_CATALOG, False],
    "HermesNotificationService": [PHONE_CATALOG, False],
    "JarvisWatchApp": ["JarvisWatchApp/Resources/Localizable.xcstrings", True],
    "JarvisWatchWidgets": ["JarvisWatchApp/Resources/Localizable.xcstrings", True],
}


def build_folder(configuration, watch):
    """The `<Configuration>-<platform>` folder a target's intermediates are written to."""
    if not watch:
        return configuration
    name, _, ios_platform = configuration.rpartition("-")
    return f"{name}-{'watchos' if ios_platform == 'iphoneos' else 'watchsimulator'}"


def catalog_paths(override=None):
    """Target => the catalog to check it against: its own, or `override` for every target."""
    return {target: override or REPO / catalog for target, (catalog, _) in TARGETS.items()}


def extracted_keys(derived_data, configuration):
    """Map each extracted Localizable key to {(source path, line): {targets}}."""
    intermediates = Path(derived_data) / "Build" / "Intermediates.noindex" / "HermesMobile.build"
    keys = {}
    for target, (_, watch) in TARGETS.items():
        build = intermediates / build_folder(configuration, watch)
        # One file per source per architecture; the set collapses the duplicates.
        files = sorted(build.glob(f"{target}.build/Objects-normal/*/*.stringsdata"))
        if not files:
            sys.exit(
                f"error: no .stringsdata files for {target} under {build}.\n"
                "Build the HermesMobile scheme into this DerivedData first, or pass the matching "
                "--configuration (for example Release-iphonesimulator)."
            )
        for path in files:
            data = json.loads(path.read_text())
            source = Path(data.get("source", ""))
            # A source deleted since that build leaves its stale .stringsdata behind locally.
            if source.is_absolute() and not source.exists():
                continue
            for entry in data.get("tables", {}).get(TABLE, []):
                key = entry.get("key")
                if key:
                    line = entry.get("location", {}).get("startingLine", 0)
                    keys.setdefault(key, {}).setdefault((display_path(source), line), set()).add(target)
    return keys


def missing_keys(keys, catalogs):
    """{(key, target): catalog} for every key a target compiled but its catalog lacks."""
    known = {}
    missing = {}
    for key, places in keys.items():
        for target in sorted({target for targets in places.values() for target in targets}):
            path = catalogs[target]
            if path not in known:
                known[path] = json.loads(Path(path).read_text())["strings"]
            if key not in known[path]:
                missing[(key, target)] = path
    return missing


def display_path(path):
    try:
        return Path(path).relative_to(REPO).as_posix()
    except ValueError:
        return Path(path).as_posix()


def main():
    parser = argparse.ArgumentParser(
        description="Fail when an extracted UI string is missing from the String Catalog its target bundles.",
        epilog="example: python3 ci/check_string_catalog.py --derived-data DerivedData",
    )
    parser.add_argument("--derived-data", required=True, help="DerivedData path of a finished HermesMobile build")
    parser.add_argument("--configuration", default="Debug-iphonesimulator",
                        help="build products folder of the iOS targets; the Watch app's is derived from it (default: %(default)s)")
    parser.add_argument("--catalog", type=Path,
                        help="check every target against this catalog instead of the one it bundles")
    args = parser.parse_args()

    keys = extracted_keys(args.derived_data, args.configuration)
    missing = missing_keys(keys, catalog_paths(args.catalog))
    if not missing:
        print(f"Localizable.xcstrings covers all {len(keys)} extracted keys from {', '.join(TARGETS)}.")
        return 0

    annotate = os.environ.get("GITHUB_ACTIONS") == "true"
    lacking = sorted({key for key, _ in missing})
    print(f"{len(lacking)} UI string(s) are missing from the catalog a target bundles:\n")
    for key in lacking:
        quoted = json.dumps(key, ensure_ascii=False)
        print(f"  {quoted}")
        for (source, line), targets in sorted(keys[key].items()):
            absent = sorted(target for target in targets if (key, target) in missing)
            if not absent:
                continue
            catalogs = sorted({display_path(missing[(key, target)]) for target in absent})
            print(f"    {source}:{line}  [{', '.join(absent)}]")
            print(f"      missing from {', '.join(catalogs)}")
            if annotate:
                # Workflow commands treat % as an escape; keys like "%@ of %@" need %25.
                message = f"Missing from {', '.join(catalogs)}: {quoted}".replace("%", "%25")
                print(f"::error file={source},line={line}::{message}")
    print(
        "\nEach key would ship English-only. Fix one of two ways:\n"
        "  - UI copy: add the key to the catalog the target bundles with a translation for every\n"
        "    shipped language (\"state\" : \"needs_review\"); follow docs/agents/i18n.md > Editing the catalog.\n"
        "  - Debug-only copy (#if DEBUG): stop extraction with Text(verbatim:) or a plain String.\n"
        "Placeholder- or symbol-only keys belong in the catalog with \"shouldTranslate\" : false."
    )
    return 1


if __name__ == "__main__":
    sys.exit(main())
