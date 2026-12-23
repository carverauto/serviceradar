"""The stories of the stub server, asked for with the queries of Home, Alerts and the page of an alert."""

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import unittest

from errors import BadRequest, Rejected
from explore import Explore

CONTRACTS = Path(os.environ["CONTRACTS_BUILD_FILE"]).parent
QUERIES = {case["id"]: case["text"] for case in json.loads((CONTRACTS / "state_queries.json").read_text("utf-8"))}
REPLY_TIME = 'metric_name:("icmp_response_time_ns","sweep.host.icmp_response_time_ns")'


class StoryTest(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 1, 5, 12, tzinfo=timezone.utc)
        self.server = Explore(lambda: self.now)

    def answer(self, text):
        return self.server.query({"query": text, "limit": 100})

    def rows(self, text):
        return self.answer(text)["results"]

    def counts(self, text):
        """The groups with their numbers, as the server orders them."""
        return [tuple(row.values()) for row in self.rows(text)]

    def unowned(self):
        """The alerts that the badge counts."""
        return [
            row["title"]
            for row in self.rows(QUERIES["home_alerts"])
            if row["status"] != "acknowledged" and not row["snooze_until"]
        ]

    def test_each_story_has_the_state_that_its_name_says(self):
        for name, availability, sites, unowned in (
            ("outage", [200, 12, 2], [("Porto", 12)], 2),
            ("calm", [214], [], 0),
            ("fault", [213, 1], [("Hamburg", 1)], 1),
            ("warnings", [214], [], 1),
            ("three_sites", [250, 71], [("Porto", 41), ("Vienna", 18), ("Lyon", 12)], 3),
            ("no_sites", [200, 12, 2], [("Unknown", 12)], 2),
            ("one_site", [64], [], 0),
            ("empty", [], [], 0),
        ):
            with self.subTest(story=name):
                self.server.tell(name)
                self.assertEqual(availability, [count for _, count in self.counts(QUERIES["home_devices"])])
                self.assertEqual(sites, self.counts(QUERIES["home_offline_by_site"]))
                self.assertEqual(unowned, len(self.unowned()))
                self.assertEqual(name != "empty", bool(self.rows("in:camera_sources sort:display_name:asc")))

    def test_a_very_large_installation_is_counted_and_its_lists_have_pages(self):
        self.server.tell("very_many")
        self.assertEqual(12480, sum(count for _, count in self.counts(QUERIES["home_devices"])))
        self.assertEqual(("Lisbon", 312), self.counts(QUERIES["home_offline_by_site"])[0])
        self.assertEqual("100", self.answer(QUERIES["home_alerts"])["pagination"]["next_cursor"])
        found = self.rows('in:devices stats:"count() as devices by tags.site" limit:3')
        self.assertEqual([1940], [row["devices"] for row in found if row["tags.site"] == "Lisbon"])
        self.assertEqual(3, len(found))
        by_severity = {"critical": 0, "warning": 0, "info": 0}
        for severity, _, count in self.counts(QUERIES["alerts_by_severity"]):
            by_severity[severity] += count
        # 24 of the warnings are snoozed, which a query cannot tell.
        self.assertEqual({"critical": 12, "warning": 265, "info": 65}, by_severity)

    def test_an_outage_happened_minutes_ago_whenever_it_is_told(self):
        for hours in (0, 30):
            with self.subTest(hours=hours):
                self.now += timedelta(hours=hours)
                self.server.tell("outage")
                first = self.rows(QUERIES["home_alerts"])[0]
                raised = datetime.fromisoformat(first["triggered_at"])
                self.assertEqual(("core-sw-01 is offline", 17 * 60), (first["title"], (self.now - raised).seconds))
                [device] = self.rows(f'in:devices uid:("{first["device_uid"]}")')
                self.assertEqual(first["triggered_at"], device["availability_changed_at"])
                self.assertLess(device["last_seen_time"], device["availability_changed_at"])

    def test_what_the_user_does_stays_until_the_story_begins_again(self):
        self.server.tell("outage")
        alert = self.rows(QUERIES["home_alerts"])[0]
        self.server.change_alert(alert["id"], "acknowledge", {})
        self.assertEqual(["wan-2 at Oslo is at 91%"], self.unowned())
        # The devices do not come back by it.
        self.assertEqual([("Porto", 12)], self.counts(QUERIES["home_offline_by_site"]))
        self.server.tell("outage")
        self.assertIn(alert["title"], self.unowned())

    def test_the_chart_of_an_alert_shows_why_it_was_raised(self):
        self.server.tell("outage")
        by_title = {row["title"]: row for row in self.rows(QUERIES["home_alerts"])}

        def points(alert, metric):
            text = f'in:timeseries_metrics device_id:"{alert["device_uid"]}" {metric} time:last_5h bucket:1m'
            found = self.server.query({"query": f"{text} sort:timestamp:asc", "limit": 500})["results"]
            return [(row["timestamp"], row["value"]) for row in found]

        offline = by_title["core-sw-01 is offline"]
        last, slowest = points(offline, REPLY_TIME)[-1]
        self.assertLess(last, offline["triggered_at"])
        self.assertGreater(slowest, 5_000_000)
        full = by_title["db-02 disk is 88% full"]
        usage = points(full, 'metric_name:"disk.used_percent"')
        values = [value for time, value in usage if time >= full["triggered_at"]]
        self.assertGreater(min(values), full["threshold_value"])
        busy = by_title["wan-2 at Oslo is at 91%"]
        self.assertAlmostEqual(busy["metric_value"], points(busy, f'metric_name:"{busy["metric_name"]}"')[-1][1], delta=1)

    def test_the_lines_around_an_outage_are_those_of_its_first_devices(self):
        self.server.tell("outage")
        first = self.rows('in:devices name:("core-sw-01","ups-02")')
        uids = ",".join(f'"{row["uid"]}"' for row in first)
        lines = self.rows(f"in:logs device_id:({uids}) time:last_1h sort:timestamp:desc")
        self.assertEqual("Output switched off: battery empty", lines[0]["body"])
        self.assertEqual({"core-sw-01.example.com", "ups-02.example.com"}, {line["source"] for line in lines})

    def test_a_user_with_only_cameras_is_refused_everything_else(self):
        self.server.tell("only_cameras")
        self.assertTrue(self.rows("in:camera_sources sort:display_name:asc"))
        for id in ("home_devices", "home_alerts", "alert_reply_time"):
            with self.subTest(id=id), self.assertRaises(Rejected) as refusal:
                self.rows(QUERIES[id])
            self.assertEqual(403, refusal.exception.status)

    def test_a_count_that_the_real_server_refuses_is_refused(self):
        for text, reason in (
            ('in:alerts stats:"count() as alerts"', "alerts stats requires a group"),
            ('in:alerts stats:"count() as alerts by tags.site"', "unsupported field 'tags.site' for alerts grouping"),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(BadRequest, reason):
                self.rows(text)


if __name__ == "__main__":
    unittest.main()
