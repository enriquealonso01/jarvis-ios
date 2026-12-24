#!/bin/sh
# Xcode Cloud runs this after every xcodebuild step of every workflow (it must sit in
# ci_scripts/, beside the Xcode project, and be executable).
#
# After a workflow's build for testing it runs the String Catalog check that PR CI runs on
# GitHub (ci/check_string_catalog.py), so the Xcode Cloud "Pull Request Check" is the same gate.
# A missing key fails the build, as it does there. After any other step (the unit tests, the
# TestFlight archive) it does nothing.
set -eu

[ "${CI_XCODEBUILD_ACTION:-}" = "build-for-testing" ] || exit 0
# A failed build wrote nothing to check, and has already failed the workflow.
[ "${CI_XCODEBUILD_EXIT_CODE:-0}" = "0" ] || exit 0

repo="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"
python=$(xcrun --find python3 2>/dev/null || command -v python3 || true)
if [ -z "$python" ]; then
  echo "error: no python3 on this Xcode Cloud image: the String Catalog check cannot run" >&2
  exit 1
fi
echo "String Catalog check ($python) on ${CI_DERIVED_DATA_PATH}"
"$python" "$repo/ci/check_string_catalog.py" --derived-data "${CI_DERIVED_DATA_PATH}"
