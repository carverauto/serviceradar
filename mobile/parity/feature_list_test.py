"""The rules of the feature list refuse what they should, on invented lists."""

import copy
import unittest

import feature_list

APPROVAL = "https://github.com/carverauto/serviceradar/issues/1#issuecomment-2"
DONE = {"state": "done", "ui_tests": ["ios/app/Tests/SearchUITests.swift"]}
PLANNED = {"state": "planned", "issue": 1}
EXCEPTION = {
    "state": "exception",
    "reason": "missing_hardware",
    "instead": "The app says that this phone cannot scan rooms.",
    "approval": APPROVAL,
    "review_by": "2027-01-31",
}
PENDING = {**EXCEPTION, "state": "exception_pending", "approval": None}
FEATURE = {
    "id": "dashboards.search",
    "title": "Search",
    "requirement": "mobile-app: Search",
    "scenarios": ["search.json"],
    "ios": DONE,
    "android": PLANNED,
}
SOURCES = {
    "ios/app/Tests/SearchUITests.swift",
    "ios/app/Sources/SearchView.swift",
    "ios/core/Tests/SearchTests.swift",
}


def document(**changes) -> dict:
    return {"features": [copy.deepcopy({**FEATURE, **changes})]}


class ShapeTest(unittest.TestCase):
    def problems(self, listed: dict, scenarios=frozenset({"search.json"})) -> list[str]:
        return feature_list.shape_problems(listed, set(scenarios), SOURCES)

    def test_every_state_can_be_written(self):
        for state in (PLANNED, {**PLANNED, "issue": None}, EXCEPTION, PENDING):
            with self.subTest(state=state):
                self.assertEqual([], self.problems(document(android=state)))

    def test_an_incomplete_entry_is_named(self):
        for changes, expected in (
            ({"title": " "}, "has no title"),
            ({"id": "Search"}, "the ID is not"),
            ({"requirement": "Search"}, "the requirement is not"),
            ({"note": ""}, "has the keys"),
            ({"scenarios": ["search.json", "gone.json"]}, "there is no scenario gone.json"),
            ({"android": {"state": "finished"}}, "android: unknown state finished"),
            ({"android": {"state": "planned"}}, "android: planned has the keys"),
            ({"android": {**PLANNED, "issue": "1"}}, "the issue is not a number"),
            ({"ios": {**DONE, "ui_tests": []}}, "done needs a UI or screenshot test"),
            ({"ios": {**DONE, "ui_tests": ["ios/app/Tests/Gone.swift"]}}, "Gone.swift is not a test"),
            ({"ios": {**DONE, "ui_tests": ["ios/app/Sources/SearchView.swift"]}}, "SearchView.swift is not a test"),
            ({"ios": {**DONE, "ui_tests": ["ios/core/Tests/SearchTests.swift"]}}, "SearchTests.swift is not a test"),
            ({"android": DONE}, "SearchUITests.swift is not a test"),
            ({"android": {**EXCEPTION, "approval": None}}, "the approval is not a link"),
            ({"android": {**EXCEPTION, "approval": APPROVAL.replace("carverauto", "example")}}, "the approval is not"),
            ({"android": {**PENDING, "approval": APPROVAL}}, "an approved exception has the state exception"),
            ({"android": {**EXCEPTION, "reason": "later"}}, "unknown reason later"),
            ({"android": {**EXCEPTION, "instead": ""}}, "does not say what the user sees"),
            ({"android": {**EXCEPTION, "review_by": "soon"}}, "review_by is not a date"),
        ):
            with self.subTest(expected=expected):
                problems = self.problems(document(**changes))
                self.assertEqual(1, len(problems), problems)
                self.assertIn(expected, problems[0])
                self.assertIn(changes.get("id", FEATURE["id"]), problems[0])

    def test_an_id_listed_twice_is_named(self):
        self.assertEqual(
            ["dashboards.search: listed twice"], self.problems({"features": document()["features"] * 2})
        )

    def test_a_scenario_no_feature_names_would_never_run(self):
        self.assertEqual(
            ["no feature names the scenario lost.json"], self.problems(document(), {"search.json", "lost.json"})
        )


class CodeTest(unittest.TestCase):
    def test_the_code_has_to_match_the_state(self):
        name = FEATURE["id"]
        for state, in_code, unreleased, expected in (
            (DONE, [name], [], None),
            (DONE, [], [], "done in features.json, but not in the ios app"),
            (DONE, [name], [name], "but unreleased"),
            (PLANNED, [], [], None),
            (PLANNED, [name], [name], None),
            (PLANNED, [name], [], "planned in features.json, but released"),
            (PENDING, [name], [], "exception_pending in features.json, but released"),
            (DONE, [name, "devices.list"], ["devices.list"], "devices.list: in the ios app, but not in"),
        ):
            with self.subTest(state=state["state"], in_code=in_code, unreleased=unreleased):
                problems = feature_list.code_problems(document(ios=state), "ios", in_code, unreleased)
                self.assertEqual(expected is not None, bool(problems), problems)
                if expected:
                    self.assertIn(expected, problems[0])


if __name__ == "__main__":
    unittest.main()
