# Xcode Cloud

Since 2026-12-24 the app's TestFlight releases and its pull request check run on Xcode Cloud.
GitHub Actions stays for everything else and as the fallback.

## What runs where

| Job | Where | Started by |
|---|---|---|
| TestFlight release (iPhone app, extensions and the Watch app in one build) | Xcode Cloud workflow **Release to TestFlight** | `ios-release` on the JARVIS host |
| Pull request check (build, whole unit suite, String Catalog check) | Xcode Cloud workflow **Pull Request Check** | job "Xcode Cloud" in `.github/workflows/pr-ci.yml` (`ci/xcloud_check.py`) |
| The same check when Xcode Cloud cannot take it | GitHub macOS runner, job "Build and Test" | PR CI, by itself |
| Quick compile and test runs on a branch (`ios-preflight`), runs after a merge to `v3` | GitHub macOS runner | manual dispatch, push |
| Maestro journeys | GitHub macOS runner | PR CI |
| The old fastlane release (`ios-release.yml`) | GitHub macOS runner | `ios-release --via github`, on the owner's say only |

Neither Xcode Cloud workflow has an automatic start condition. Both are started through the
App Store Connect API (`POST /v1/ciBuildRuns`), so every build passes the allowance first.

## The allowance

The Apple Developer membership includes 25 Xcode Cloud hours per billing cycle (it resets on
the 21st, not on the 1st), and Xcode Cloud has no daily limit of its own. The two starters keep
one, with the same arithmetic:

- one hour of the plan is held back;
- the rest is spread evenly over the days of the cycle (about 46 minutes a day);
- minutes not used on earlier days stay available, but no single day may use more than 120;
- a build starts only when the allowance covers a typical build.

When the allowance does not cover a pull request check, the check's verdict is `fallback` and
the GitHub macOS job runs the suite, as before. When it does not cover a release, `ios-release`
answers `NOT STARTED` and the owner decides.

The constants live in two places and must stay equal: `ci/xcloud_check.py` here, and
`ios_xcloud.py` on the JARVIS host (`ios-release --budget` prints the current state).

## The pull request check

`ci/xcloud_check.py` gives one verdict, which the "CI Gate" job reads:

- `passed`: Xcode Cloud built and tested the pull request's head commit. The gate passes.
- `failed`: it built or tested it and the commit is broken: compiler errors, or more than three
  failed tests. The failures are printed in the job log and its summary, and Xcode Cloud's own
  check on the pull request has the full log.
- `fallback`: Xcode Cloud could not be used, or one to three tests failed there. A few failed
  tests may be one flaky test, and a second Xcode Cloud run would spend the allowance to find
  out, so the GitHub macOS job runs the suite and its result stands.

It tests the head commit of the pull request's branch, on an iPhone 17 simulator with the
scheme's own test settings. `ci_scripts/ci_post_xcodebuild.sh` runs the String Catalog check
after the build for testing, so a missing key fails there as it does on GitHub.

Xcode Cloud builds the tests on one machine and runs them on another that has no copy of the
repository. Some unit tests read files from the source tree at run time (the recorded host
replies in `HermesMobileTests/Fixtures`, the String Catalogs, `HERMES_AGENT_TESTED_SHA`), so
`ci_scripts/ci_pre_xcodebuild.sh` puts the commit's sources back on the test machine, from
GitHub, before the tests run. It relies on the repository being public.

A pull request from a fork gets no secrets, skips the Xcode Cloud job, and runs on GitHub.

## Things to know

- Xcode Cloud builds the project as it is. The marketing version must be right in
  `HermesMobile.xcodeproj` (the fastlane lane used to override it on the command line).
- Xcode Cloud numbers builds itself, one counter for both workflows, so TestFlight build
  numbers have gaps. After a release made on GitHub, raise **Next Build Number** in App Store
  Connect (the app, Xcode Cloud, Settings, Build Number) above that build before the next
  Xcode Cloud release.
- Xcode Cloud signs with its own certificates and profiles. The App IDs must really have what
  the entitlements ask for (the App Group, Time Sensitive Notifications, HealthKit).
- `TestFlight/WhatToTest.en-US.txt` is attached to each TestFlight build as its
  "What to Test" note.
- A build cannot be cancelled through the API. A pull request that gets a new push while its
  check runs spends the old check's minutes.
- The first setup of a project needs Xcode on a Mac. After that, workflows are created and
  edited in App Store Connect or through the API.
