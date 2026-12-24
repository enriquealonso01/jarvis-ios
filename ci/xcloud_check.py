#!/usr/bin/env python3
"""Run a pull request's build and unit tests on Xcode Cloud, inside a minutes allowance.

PR CI (.github/workflows/pr-ci.yml, job "Xcode Cloud") runs this on a Linux runner for every
pull request from a branch of this repository. It starts one build of the Xcode Cloud workflow
"Pull Request Check" (scheme HermesMobile: build for testing, the whole unit suite on an iPhone
simulator, then ci_scripts/ci_post_xcodebuild.sh for the String Catalog check) on the pull
request's branch through the App Store Connect API, waits for it, prints what failed, and
writes one word to the job's output `verdict`:

    passed    Xcode Cloud built and tested this commit: the gate needs nothing else.
    failed    Xcode Cloud built or tested it and it is broken (compiler errors, or more than
              a few failed tests): the gate fails.
    fallback  Xcode Cloud could not be used (no allowance left, no key, its own trouble), or
              only a few tests failed there, which may be one flaky test: the GitHub macOS job
              runs the suite, as it did before, and its result stands.

The allowance. The Apple Developer membership includes 25 Xcode Cloud hours per billing cycle,
shared with the TestFlight release workflow, and Xcode Cloud has no daily limit of its own. So
this script keeps one, with the same arithmetic as the release command on the JARVIS host
(`ios-release`): one hour of the plan is held back, the rest is spread evenly over the days of
the cycle, minutes unused on earlier days stay available, no single day may use more than
DAY_MAX_MIN, and a build starts only when the allowance covers a typical one. Minutes are a
build's start-to-finish time as the API reports it. Change a constant here and change it there.

It needs three secrets the release workflow already uses (ASC_KEY_ID, ASC_ISSUER_ID,
ASC_KEY_P8). Without them, as on a fork, the verdict is `fallback`.

    python3 ci/xcloud_check.py --branch <head branch> --sha <head commit>
    python3 ci/xcloud_check.py --budget

Exit code: 1 only for `failed`.
"""

import argparse
import base64
import datetime as dt
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

E = os.environ.get
API = "https://api.appstoreconnect.apple.com/v1"
WORKFLOW_NAME = E("XC_CHECK_WORKFLOW", "Pull Request Check")
REPOSITORY = E("GITHUB_REPOSITORY", "enriquealonso01/jarvis-ios")

PLAN_MIN = float(E("XC_PLAN_HOURS", "25")) * 60
RESERVE_MIN = float(E("XC_RESERVE_MIN", "60"))      # never touched: room for a mistake
DAY_MAX_MIN = float(E("XC_DAY_MAX_MIN", "120"))      # the most any one day may use
EST_MIN = float(E("XC_CHECK_EST_MIN", "20"))         # a typical check, until there is history
CYCLE_DAY = int(E("XC_CYCLE_DAY", "21"))             # the plan resets on the 21st, 15:38 UTC
CYCLE_UTC = E("XC_CYCLE_UTC", "15:38")
TZ_NAME = E("XC_TZ", "America/New_York")               # a "day" is the owner's day
DAY_UTC_OFFSET_HOURS = float(E("XC_DAY_UTC_OFFSET", "-5"))   # used only where the zone data is missing
WAIT_MIN = float(E("XC_WAIT_MIN", "60"))
UTC = dt.timezone.utc
try:
    from zoneinfo import ZoneInfo
    ZONE = ZoneInfo(TZ_NAME)
except Exception:  # no zone data on this machine
    ZONE = None


# ------------------------------------------------------------------ pure helpers (unit tested)
def parse_time(value):
    """An API timestamp ("2026-12-24T21:54:41.949Z") as an aware datetime, or None."""
    if not value:
        return None
    value = value.replace("Z", "+00:00")
    value = re.sub(r"\.(\d{1,6})\d*", lambda m: "." + m.group(1).ljust(6, "0"), value)
    return dt.datetime.fromisoformat(value)


def local_day(moment):
    """The owner's calendar day a moment falls on."""
    if ZONE is not None:
        return moment.astimezone(ZONE).date()
    return (moment.astimezone(UTC) + dt.timedelta(hours=DAY_UTC_OFFSET_HOURS)).date()


def cycle_bounds(now, day=None, hhmm=None):
    """Start and end (UTC) of the billing cycle that contains `now`."""
    day = CYCLE_DAY if day is None else day
    hour, minute = [int(x) for x in (hhmm or CYCLE_UTC).split(":")]

    def anchor(year, month):
        return dt.datetime(year, month, day, hour, minute, tzinfo=UTC)

    def shift(year, month, by):
        index = year * 12 + (month - 1) + by
        return index // 12, index % 12 + 1

    this = anchor(now.year, now.month)
    if now >= this:
        return this, anchor(*shift(now.year, now.month, 1))
    return anchor(*shift(now.year, now.month, -1)), this


def run_minutes(attributes, now):
    """Minutes a build used: from its start to its finish, or to now while it runs."""
    started = parse_time(attributes.get("startedDate"))
    if not started:
        return 0.0
    finished = parse_time(attributes.get("finishedDate")) or now
    return max(0.0, (finished - started).total_seconds()) / 60


def used_minutes(runs, now):
    """(minutes used this cycle, minutes used today) over the product's builds."""
    start, _ = cycle_bounds(now)
    today = local_day(now)
    used_cycle = used_today = 0.0
    for run in runs:
        attributes = run.get("attributes", {})
        created = parse_time(attributes.get("createdDate"))
        if not created or created < start:
            continue
        minutes = run_minutes(attributes, now)
        used_cycle += minutes
        if local_day(created) == today:
            used_today += minutes
    return used_cycle, used_today


def allowance(now, used_cycle, used_today, estimate=None):
    """What may be used right now. All figures in minutes."""
    estimate = EST_MIN if estimate is None else estimate
    start, end = cycle_bounds(now)
    days_total = max(1, (local_day(end) - local_day(start)).days)
    usable = max(0.0, PLAN_MIN - RESERVE_MIN)
    rate = usable / days_total
    day_index = min(days_total, (local_day(now) - local_day(start)).days + 1)
    earned = min(usable, rate * day_index)
    left_cycle = earned - used_cycle
    left_today = DAY_MAX_MIN - used_today
    available = max(0.0, min(left_cycle, left_today, usable - used_cycle))
    if usable - used_cycle < estimate:
        reason = "this billing cycle's hours are nearly used up"
    elif left_today < estimate:
        reason = f"today already used {used_today:.0f} of the {DAY_MAX_MIN:.0f} minutes a day may use"
    elif left_cycle < estimate:
        reason = "the days so far in this cycle have used their share"
    else:
        reason = ""
    return {"available": available, "estimate": estimate, "used_cycle": used_cycle,
            "used_today": used_today, "usable": usable, "rate": rate, "day_index": day_index,
            "days_total": days_total, "ok": reason == "", "reason": reason}


def typical_minutes(history, default=None):
    """The median of the newest five finished builds' minutes (newest first), or the default."""
    values = sorted([m for m in history if m and m > 1][:5])
    if not values:
        return EST_MIN if default is None else default
    return max(values[len(values) // 2], 5.0)


def describe_failures(issues, test_results, limit=25):
    """The lines worth printing for a failed action: compiler errors, then failed tests.

    They are shaped like xcodebuild's own ("file:line: error: ..." and "Test case 'X.y()'
    failed"), because that is what the tools that read a failed PR CI job look for
    (`ios-ci-wait` on the JARVIS host).
    """
    lines = []
    for issue in issues:
        attributes = issue.get("attributes", {})
        if attributes.get("issueType") not in ("ERROR", "TEST_FAILURE"):
            continue
        source = attributes.get("fileSource") or {}
        where = f"{source.get('path')}:{source.get('lineNumber')}: " if source.get("path") else ""
        message = " ".join((attributes.get("message") or "").split())
        line = f"{where}error: {message}"[:500]
        if message and line not in lines:
            lines.append(line)
    for result in test_results:
        attributes = result.get("attributes", {})
        if attributes.get("status") not in ("FAILURE", "MIXED"):
            continue
        message = " ".join((attributes.get("message") or "").split())
        line = f"Test case '{attributes.get('className')}.{attributes.get('name')}' failed: {message}"[:500]
        if line not in lines:
            lines.append(line)
    return lines[:limit]


FLAKY_LIMIT = 3


def judge_failure(errors, failed_tests):
    """("failed" or "fallback", why) for a build Xcode Cloud reports as failed.

    A compiler error, or more than a few failed tests, is this commit's fault: `failed`. A
    handful of failed tests and nothing else may be one flaky test (this suite has some), and a
    second Xcode Cloud run would spend the allowance to find out, so the GitHub macOS job runs
    the suite once more and its result stands: `fallback`.
    """
    if errors:
        return "failed", f"{errors} build error{'s' if errors != 1 else ''}"
    if 0 < failed_tests <= FLAKY_LIMIT:
        return "fallback", (f"{failed_tests} test{'s' if failed_tests != 1 else ''} failed on Xcode Cloud; "
                            "the GitHub macOS job runs the suite again to tell a flaky test from a broken one")
    if failed_tests:
        return "failed", f"{failed_tests} tests failed"
    return "failed", "the build failed"


# ------------------------------------------------------------------------------ App Store Connect
_token = {"value": None, "made": 0.0}


def have_key():
    return bool(E("ASC_KEY_ID") and E("ASC_ISSUER_ID") and E("ASC_KEY_P8"))


def token():
    if _token["value"] and time.time() - _token["made"] < 600:
        return _token["value"]
    import jwt  # PyJWT
    raw = E("ASC_KEY_P8", "")
    key = raw if "BEGIN" in raw else base64.b64decode(raw).decode()
    now = int(time.time())
    _token["value"] = jwt.encode({"iss": E("ASC_ISSUER_ID"), "iat": now, "exp": now + 1100,
                                  "aud": "appstoreconnect-v1"}, key, algorithm="ES256",
                                 headers={"kid": E("ASC_KEY_ID")})
    _token["made"] = time.time()
    return _token["value"]


def api(method, path, body=None):
    """(status, parsed JSON or error text). GETs are retried on a busy or failing server."""
    url = path if path.startswith("http") else API + path
    data = json.dumps(body).encode() if body is not None else None
    last = (0, "no answer")
    for attempt in range(4):
        request = urllib.request.Request(url, data=data, method=method, headers={
            "Authorization": "Bearer " + token(), "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=40) as response:
                raw = response.read().decode()
                return response.status, (json.loads(raw) if raw.strip() else {})
        except urllib.error.HTTPError as error:
            last = (error.code, error.read().decode()[:600])
            if error.code not in (429, 500, 502, 503, 504) or method != "GET":
                return last
        except Exception as error:  # network trouble
            last = (0, str(error))
            if method != "GET":
                return last
        time.sleep(3 * (attempt + 1))
    return last


class Unusable(Exception):
    """Xcode Cloud cannot check this commit right now; the sentence says why."""


def get(path):
    status, payload = api("GET", path)
    if status != 200:
        raise Unusable(f"App Store Connect answered {status} to {path}: {str(payload)[:200]}")
    return payload


def find_product():
    """(product id, repository id) of the Xcode Cloud product built from this repository."""
    owner, _, name = REPOSITORY.partition("/")
    for product in get("/ciProducts?limit=200").get("data", []):
        for repo in get(f"/ciProducts/{product['id']}/primaryRepositories").get("data", []):
            attributes = repo.get("attributes", {})
            if attributes.get("ownerName") == owner and attributes.get("repositoryName") == name:
                return product["id"], repo["id"]
    raise Unusable(f"no Xcode Cloud product is set up for {REPOSITORY}")


def find_workflow(product):
    for workflow in get(f"/ciProducts/{product}/workflows?limit=200").get("data", []):
        attributes = workflow.get("attributes", {})
        if attributes.get("name") == WORKFLOW_NAME and attributes.get("isEnabled"):
            return workflow["id"]
    raise Unusable(f"the Xcode Cloud workflow \"{WORKFLOW_NAME}\" does not exist or is switched off")


def product_runs(product):
    path = f"/ciProducts/{product}/buildRuns?limit=200"
    status, payload = api("GET", path + "&sort=-number")
    if status != 200:
        payload = get(path)
    return payload.get("data", [])


def git_reference(repository, branch, patience=150):
    """Xcode Cloud's id for the branch. It lists a new branch a little after the push."""
    deadline = time.time() + patience
    while True:
        path = f"/scmRepositories/{repository}/gitReferences?limit=200"
        while path:
            payload = get(path)
            for item in payload.get("data", []):
                attributes = item.get("attributes", {})
                if (attributes.get("kind") == "BRANCH" and attributes.get("name") == branch
                        and not attributes.get("isDeleted")):
                    return item["id"]
            path = payload.get("links", {}).get("next")
        if time.time() > deadline:
            raise Unusable(f"Xcode Cloud does not list the branch {branch}")
        time.sleep(15)


def failures_of(run_id):
    """(lines to print, number of build errors, number of failed tests) of a failed build."""
    lines, errors, tests = [], 0, 0
    status, payload = api("GET", f"/ciBuildRuns/{run_id}/actions")
    for action in (payload.get("data", []) if status == 200 else []):
        if action["attributes"].get("completionStatus") in ("SUCCEEDED", None):
            continue
        lines.append(f"Failed: {action['attributes'].get('name')}")
        _, issues = api("GET", f"/ciBuildActions/{action['id']}/issues?limit=200")
        failed, path = [], f"/ciBuildActions/{action['id']}/testResults?limit=200"
        while path:
            status, page = api("GET", path)
            if status != 200:
                break
            failed += [r for r in page.get("data", []) if r.get("attributes", {}).get("status") in ("FAILURE", "MIXED")]
            path = (page.get("links") or {}).get("next")
        found = issues.get("data", []) if isinstance(issues, dict) else []
        errors += sum(1 for i in found if i.get("attributes", {}).get("issueType") == "ERROR")
        tests += len(failed)
        lines += describe_failures(found, failed, limit=60)
    return lines, errors, tests


# ------------------------------------------------------------------------------ the check
def say(line=""):
    print(line, flush=True)


def summary(line):
    path = E("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a") as handle:
            handle.write(line + "\n")


def finish(verdict, reason=""):
    path = E("GITHUB_OUTPUT")
    if path:
        with open(path, "a") as handle:
            handle.write(f"verdict={verdict}\n")
    line = f"Xcode Cloud verdict: {verdict}" + (f" ({reason})" if reason else "")
    say(line)
    summary("- " + line)
    return 1 if verdict == "failed" else 0


def budget_lines(state, count):
    return [
        f"Xcode Cloud allowance: day {state['day_index']} of {state['days_total']} of the cycle, "
        f"{state['used_cycle']:.0f} of {state['usable']:.0f} usable minutes used ({count} builds)",
        f"  today {state['used_today']:.0f} of {DAY_MAX_MIN:.0f}; available now {state['available']:.0f} min; "
        f"a typical check is {state['estimate']:.0f} min; {state['rate']:.0f} min are added per day",
    ]


def check(branch, sha, budget_only=False):
    if not have_key():
        return finish("fallback", "the App Store Connect key is not available to this run")
    now = dt.datetime.now(UTC)
    try:
        product, repository = find_product()
        workflow = find_workflow(product)
        runs = product_runs(product)
        _, mine = api("GET", f"/ciWorkflows/{workflow}/buildRuns?limit=10")
        history = [run_minutes(r["attributes"], now) for r in (mine.get("data", []) if isinstance(mine, dict) else [])
                   if r["attributes"].get("executionProgress") == "COMPLETE"
                   and r["attributes"].get("completionStatus") in ("SUCCEEDED", "FAILED")]
        used_cycle, used_today = used_minutes(runs, now)
        in_cycle = [r for r in runs if (parse_time(r["attributes"].get("createdDate")) or now) >= cycle_bounds(now)[0]]
        state = allowance(now, used_cycle, used_today, estimate=typical_minutes(history))
        for line in budget_lines(state, len(in_cycle)):
            say(line)
        if budget_only:
            return 0
        if not state["ok"]:
            return finish("fallback", "no allowance for another build: " + state["reason"])

        reference = git_reference(repository, branch)
        status, payload = api("POST", "/ciBuildRuns", {"data": {
            "type": "ciBuildRuns", "attributes": {},
            "relationships": {
                "workflow": {"data": {"type": "ciWorkflows", "id": workflow}},
                "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": reference}}}}})
        if status not in (200, 201):
            return finish("fallback", f"Xcode Cloud refused to start the build ({status}): {str(payload)[:200]}")
        run = payload["data"]
        number = run["attributes"].get("number")
        say(f"Started Xcode Cloud build {number} of \"{WORKFLOW_NAME}\" on {branch} (id {run['id']})")
        summary(f"- Xcode Cloud build {number} on `{branch}`")

        started = time.time()
        deadline = started + WAIT_MIN * 60
        checked_commit = False
        while run["attributes"].get("executionProgress") != "COMPLETE":
            if time.time() > deadline:
                return finish("fallback", f"Xcode Cloud build {number} was still running after {WAIT_MIN:.0f} minutes")
            time.sleep(20)
            status, payload = api("GET", f"/ciBuildRuns/{run['id']}")
            if status == 200:
                run = payload["data"]
            built = ((run["attributes"].get("sourceCommit") or {}).get("commitSha")) or ""
            if sha and built and not checked_commit:
                checked_commit = True
                if built != sha:
                    return finish("fallback", f"Xcode Cloud built {built[:7]}, not this pull request's {sha[:7]}")
        attributes = run["attributes"]
        minutes = (time.time() - started) / 60
        outcome = attributes.get("completionStatus")
        built = ((attributes.get("sourceCommit") or {}).get("commitSha")) or ""
        if sha and built and built != sha:
            return finish("fallback", f"Xcode Cloud built {built[:7]}, not this pull request's {sha[:7]}")
        say(f"Xcode Cloud build {number}: {outcome} after {minutes:.0f} min")
        if outcome == "SUCCEEDED":
            return finish("passed", f"build {number}, {minutes:.0f} min")
        if outcome != "FAILED":
            return finish("fallback", f"Xcode Cloud build {number} ended as {outcome}")
        lines, errors, failed_tests = failures_of(run["id"])
        for line in lines:
            say(line)
            summary("  - " + line)
        if not lines:
            say("No error lines came back from the API: see the build's own check on this pull request.")
        verdict, why = judge_failure(errors, failed_tests)
        return finish(verdict, f"build {number}: {why}")
    except Unusable as error:
        return finish("fallback", str(error))
    except Exception as error:  # a bug here must never block a pull request
        return finish("fallback", f"the check script failed: {type(error).__name__}: {error}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--branch", default="")
    parser.add_argument("--sha", default="")
    parser.add_argument("--budget", action="store_true", help="print the allowance and start nothing")
    args = parser.parse_args(argv)
    if not args.budget and not args.branch:
        parser.error("--branch is required")
    return check(args.branch, args.sha, budget_only=args.budget)


if __name__ == "__main__":
    sys.exit(main())
