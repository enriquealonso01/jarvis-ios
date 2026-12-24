#!/bin/sh
# Xcode Cloud runs this before every xcodebuild step of every workflow (it must sit in
# ci_scripts/, beside the Xcode project, and be executable).
#
# Xcode Cloud builds the tests on one machine and runs them on another, and the second machine
# has no copy of the repository. Some unit tests read files from the source tree at run time
# (the recorded host replies in HermesMobileTests/Fixtures, the String Catalogs,
# HERMES_AGENT_TESTED_SHA). They find them through #filePath, which still names the build
# machine's checkout. So before the tests run, this puts the commit's sources back at that
# path, from GitHub. Without it the first Xcode Cloud run (2026-12-24) failed those 23 tests
# and passed the other 3,450.
#
# It does nothing before any other step, and nothing when the sources are already there.
set -eu

[ "${CI_XCODEBUILD_ACTION:-}" = "test-without-building" ] || exit 0

root="${CI_PRIMARY_REPOSITORY_PATH:-/Volumes/workspace/repository}"
if [ -f "$root/HermesMobile.xcodeproj/project.pbxproj" ]; then
  echo "The sources are at $root: nothing to restore."
  exit 0
fi

# The repository is public, so no token is needed. A private one would need one here.
repository="enriquealonso01/jarvis-ios"
commit="${CI_COMMIT:?CI_COMMIT is not set}"
archive="https://codeload.github.com/$repository/tar.gz/$commit"

echo "Restoring the sources of $commit to $root for the tests that read them"
mkdir -p "$root"
attempt=1
# ci_scripts is left alone: it is the one folder this machine already has, and this script is in it.
until curl -fsSL --retry 2 "$archive" | tar -xz -C "$root" --strip-components 1 --exclude 'ci_scripts'; do
  if [ "$attempt" -ge 3 ]; then
    echo "error: could not fetch $archive: the tests that read the source tree would fail" >&2
    exit 1
  fi
  attempt=$((attempt + 1))
  sleep 5
done

if [ ! -d "$root/HermesMobileTests/Fixtures" ]; then
  echo "error: the sources were fetched but $root/HermesMobileTests/Fixtures is missing" >&2
  exit 1
fi
echo "Restored: $(find "$root" -type f | wc -l | tr -d ' ') files under $root"
