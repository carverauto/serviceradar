"""The stories of the stub server, asked for with the queries of Devices, Cameras and their pages."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import unittest

from explore import Explore

CONTRACTS = Path(os.environ["CONTRACTS_BUILD_FILE"]).parent
QUERIES = {case["id"]: case["text"] for case in json.loads((CONTRACTS / "page_queries.json").read_text("utf-8"))}
# The device and the site of the texts.
DEVICE = "sr:00000000-0000-4000-8000-0000000000d1"
SITE = "SITE01"


class PageTest(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 6, 12, 12, tzinfo=timezone.utc)
        self.server = Explore(lambda: self.now, "devices")

    def rows(self, id, device=None, site=None, more=""):
        """`more` stands at the end of the query. Without a limit in its text the server gives only a page."""
        text = QUERIES[id] + more
        if device:
            [found] = self.server.query({"query": f'in:devices name:"{device}"', "limit": 1})["results"]
            text = text.replace(DEVICE, found["uid"])
        return self.server.query({"query": text.replace(SITE, site or SITE), "limit": 500})["results"]

    def newest(self, id, device):
        """The last value of each line."""
        return {row["series"]: row["value"] for row in self.rows(id, device)}

    def test_the_sites_are_counted_by_what_is_wrong(self):
        found = [(row["tags.site"], row["availability"], row["devices"]) for row in self.rows("devices_by_site")]
        self.assertEqual(
            [("Oslo", "unknown", 2), ("Krakow", "unknown", 1), ("Porto", "unavailable", 12), ("Vienna", "available", 34)],
            found[:4],
        )
        self.assertEqual(215, sum(count for _, _, count in found))
        self.server.tell("very_many")
        found = self.rows("devices_by_site")
        self.assertEqual(12_480, sum(row["devices"] for row in found))
        self.assertEqual(
            [("Lisbon", 312), ("Dublin", 2), ("Hamburg", 1)], [(r["tags.site"], r["devices"]) for r in found[:3]]
        )

    def test_a_group_of_a_site_has_only_its_devices(self):
        for id, site, count in (
            ("devices_online_of_site", "Palermo", 18),
            ("devices_offline_newest_of_site", "Porto", 12),
        ):
            with self.subTest(id=id):
                found = self.rows(id, site=site)
                self.assertEqual((count, {site}), (len(found), {row["tags"]["site"] for row in found}))

    def test_a_switch_has_ports_with_faults_and_with_load(self):
        ports = {str(port["if_index"]): port for port in self.rows("device_ports", "core-sw-02")}
        physical = [port for port in ports.values() if port["interface_kind"] == "physical"]
        self.assertEqual((50, 48), (len(ports), len(physical)))
        down = [
            (port["if_name"], port["if_alias"])
            for port in physical
            if port["if_admin_status"] == 1 and port["if_oper_status"] == 2 and port["if_alias"]
        ]
        self.assertEqual([("ge-0/0/7", "Link to wan-1"), ("ge-0/0/12", "ap-03")], down)
        received, sent = (self.newest(id, "core-sw-02") for id in ("ports_load_in", "ports_load_out"))
        self.assertEqual(ports.keys(), received.keys())
        self.assertAlmostEqual(0.62, received["1"] * 8 / ports["1"]["speed_bps"], delta=0.08)
        self.assertGreater(received["1"], sent["1"])
        self.assertEqual(0, received["7"])
        errors = self.newest("ports_errors", "core-sw-02")
        self.assertEqual(["18", "3"], sorted(index for index, rate in errors.items() if rate))

    def test_the_ports_that_are_up_and_the_others_are_all_ports(self):
        up, others, every = (self.rows(id, "core-sw-02", more=" limit:200") for id in ("ports_up", "ports_not_up", "ports_all"))
        self.assertEqual((36, 14), (len(up), len(others)))
        self.assertEqual({1}, {port["if_oper_status"] for port in up})
        self.assertEqual(every, sorted(up + others, key=lambda port: port["if_index"]))

    def test_a_device_that_stopped_has_its_last_words_and_nothing_after_them(self):
        [device] = self.server.query({"query": 'in:devices name:"core-sw-01"', "limit": 1})["results"]
        stopped = device["availability_changed_at"]
        self.assertEqual("2026-06-12T11:43:00Z", stopped)
        self.assertEqual("2026-06-12T11:42:00Z", self.rows("device_last_replies", "core-sw-01")[-1]["timestamp"])
        self.assertEqual("Power supply 2 has no input", self.rows("device_last_logs", "core-sw-01")[0]["body"])
        self.assertEqual({"2026-06-12T11:42:00Z"}, {row["timestamp"] for row in self.rows("device_ports", "core-sw-01")})
        self.assertLess(max(row["timestamp"] for row in self.rows("ports_load_in", "core-sw-01")), stopped)

    def test_the_history_of_a_device_has_no_hole(self):
        for name in ("acc-sw-09", "badge-srv-04", "core-sw-01"):
            with self.subTest(name=name):
                [device] = self.server.query({"query": f'in:devices name:"{name}"', "limit": 1})["results"]
                found = self.rows("device_history", name)
                newer = (device["availability_state"], device["availability_changed_at"])
                for row in found:
                    self.assertEqual(newer, (row["to_state"], row["changed_at"]))
                    newer = (row["from_state"], row["from_since"])
                self.assertLess(newer[1], "2026-06-05T12:00:00Z")

    def test_a_device_may_lack_every_kind_of_data(self):
        [device] = self.server.query({"query": "in:devices availability:unknown tags.site:Krakow", "limit": 1})["results"]
        self.assertEqual(("meter-01", None), (device["name"], device["availability_changed_at"]))
        about_a_device = [id for id, text in QUERIES.items() if DEVICE in text]
        for id in about_a_device:
            with self.subTest(id=id):
                self.assertEqual([], self.rows(id, "meter-01"))
        # Others lack one kind.
        self.assertEqual([], self.rows("device_ports", "acc-sw-09"))
        self.assertEqual([], self.rows("device_agent_measures_last_24h", "core-sw-02"))
        self.assertEqual(3, len(self.newest("device_agent_measures_last_24h", "db-02")))

    def test_the_groups_of_the_cameras_are_all_cameras(self):
        for story, count in (("outage", 24), ("very_many", 2340)):
            with self.subTest(story=story):
                self.server.tell(story)
                states = {row["availability_status"]: row["cameras"] for row in self.rows("cameras_by_state")}
                self.assertEqual(count, sum(states.values()))
                online = states["available"] + states["online"]
                self.assertEqual(count - online, len(self.rows("cameras_not_online_first")))


if __name__ == "__main__":
    unittest.main()
