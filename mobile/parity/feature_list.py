"""The rules for mobile/features.json, the list of what both apps offer.

An entry has the keys of FEATURE_KEYS, and for each app one of the states in STATE_KEYS.
"""

import datetime
import re

FEATURE_KEYS = {"id", "title", "requirement", "scenarios", "ios", "android"}
PLATFORMS = ("ios", "android")
_EXCEPTION_KEYS = {"state", "reason", "instead", "approval", "review_by"}
STATE_KEYS = {
    # The scenarios pass, and these UI or screenshot tests show the feature in the app.
    "done": {"state", "ui_tests"},
    # `issue` may be null, but a release is refused until it is a number.
    "planned": {"state", "issue"},
    # Differs on purpose. `instead` is what the user sees.
    "exception": _EXCEPTION_KEYS,
    # An exception the product owner has not approved yet. No release goes out with one.
    "exception_pending": _EXCEPTION_KEYS,
}
REASONS = {"missing_hardware", "missing_os_feature", "store_policy", "owner_decision"}

_ID = re.compile(r"[a-z_]+(\.[a-z_]+)?")
_REQUIREMENT = re.compile(r"[a-z-]+: \S.*")
# A comment on an issue or a pull request of this repository. The group is the comment's ID.
APPROVAL = re.compile(r"https://github\.com/carverauto/serviceradar/(?:issues|pull)/\d+#issuecomment-(\d+)")


def shape_problems(document: dict, scenario_files: set[str], sources: set[str]) -> list[str]:
    """What is wrong in the list. `scenario_files` are names, `sources` paths below mobile/."""
    if set(document) != {"features"} or not document["features"]:
        return ["features.json holds one list, named features"]
    problems = []
    ids = [feature.get("id") for feature in document["features"]]
    problems += [f"{name}: listed twice" for name in sorted({str(n) for n in ids if ids.count(n) > 1})]
    used = set()
    for feature in document["features"]:
        name = feature.get("id")
        used |= set(feature.get("scenarios", []))
        if set(feature) != FEATURE_KEYS:
            problems.append(f"{name}: has the keys {sorted(feature)}, not {sorted(FEATURE_KEYS)}")
            continue
        if not _matches(_ID, name):
            problems.append(f"{name}: the ID is not like dashboards.search")
        if not _is_text(feature["title"]):
            problems.append(f"{name}: has no title")
        if not _matches(_REQUIREMENT, feature["requirement"]):
            problems.append(f"{name}: the requirement is not like 'mobile-app: Offline state is visible'")
        problems += [
            f"{name}: there is no scenario {scenario}"
            for scenario in feature["scenarios"]
            if scenario not in scenario_files
        ]
        for platform in PLATFORMS:
            problems += [f"{name}, {platform}: {p}" for p in _state_problems(feature[platform], platform, sources)]
    problems += [f"no feature names the scenario {scenario}" for scenario in sorted(scenario_files - used)]
    return problems


def _state_problems(entry: dict, platform: str, sources: set[str]) -> list[str]:
    state = entry.get("state")
    keys = STATE_KEYS.get(state)
    if keys is None:
        return [f"unknown state {state}"]
    if set(entry) != keys:
        return [f"{state} has the keys {sorted(entry)}, not {sorted(keys)}"]
    if state == "done":
        if not entry["ui_tests"]:
            return ["done needs a UI or screenshot test"]
        return [
            f"{test} is not a test of the app"
            for test in entry["ui_tests"]
            if test not in sources or not re.match(rf"{platform}/app/(.+/)?[Tt]ests/", test)
        ]
    if state == "planned":
        issue = entry["issue"]
        return [] if issue is None or type(issue) is int and issue > 0 else ["the issue is not a number"]

    problems = []
    if entry["reason"] not in REASONS:
        problems.append(f"unknown reason {entry['reason']}")
    if not _is_text(entry["instead"]):
        problems.append("does not say what the user sees instead")
    if not _is_date(entry["review_by"]):
        problems.append("review_by is not a date like 2027-01-31")
    if state == "exception_pending" and entry["approval"] is not None:
        problems.append("an approved exception has the state exception")
    if state == "exception" and not _matches(APPROVAL, entry["approval"]):
        problems.append("the approval is not a link to a comment in this repository")
    return problems


def code_problems(document: dict, platform: str, in_code: list[str], unreleased: list[str]) -> list[str]:
    """Where the features an app was compiled with do not match the list."""
    states = {feature["id"]: feature[platform]["state"] for feature in document["features"]}
    problems = [f"{name}: in the {platform} app, but not in features.json" for name in in_code if name not in states]
    for name, state in states.items():
        if state == "done" and name not in in_code:
            problems.append(f"{name}: done in features.json, but not in the {platform} app")
        elif state == "done" and name in unreleased:
            problems.append(f"{name}: done in features.json, but unreleased in the {platform} app")
        elif state != "done" and name in in_code and name not in unreleased:
            problems.append(f"{name}: {state} in features.json, but released in the {platform} app")
    return problems


def _matches(pattern: re.Pattern, value) -> bool:
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def _is_text(value) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _is_date(value) -> bool:
    try:
        return datetime.date.fromisoformat(value).isoformat() == value
    except (TypeError, ValueError):
        return False
