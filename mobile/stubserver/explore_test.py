"""What the lists and the detail screens get. That it arrives over HTTP is up to stub_server_test."""

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import unittest

from errors import BadRequest, NotFound
from explore import Explore

CONTRACTS = Path(os.environ["CONTRACTS_BUILD_FILE"]).parent
HOST01 = "sr:00000000-0000-4000-8000-000000000101"
FIRST_ALERT = "00000000-0000-4000-8000-300000000001"
SNOOZED_ALERT = "00000000-0000-4000-8000-300000000002"
OPEN_ALERTS = "in:alerts status:(pending,escalated) time:last_7d sort:triggered_at:desc,id:desc"


def example(name: str):
    return json.loads((CONTRACTS / f"{name}.json").read_text("utf-8"))


def kind(value) -> str:
    """The JSON type. The apps read 1 and 1.0 as the same."""
    number = isinstance(value, (int, float)) and not isinstance(value, bool)
    return "number" if number else type(value).__name__


class ExploreTest(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 1, 5, 12, tzinfo=timezone.utc)
        self.server = Explore(lambda: self.now)
        self.server.has_starrocks = True

    def rows(self, query, limit=100):
        """All pages, asked for as the apps do."""
        found, cursor = [], None
        while True:
            answer = self.server.query({"query": query, "limit": limit, "cursor": cursor})
            found += answer["results"]
            cursor = answer["pagination"]["next_cursor"]
            if cursor is None:
                return found

    def alert(self, id=FIRST_ALERT):
        [alert] = self.rows(f'in:alerts id:"{id}"', limit=1)
        return alert

    def assert_like_example(self, row, examples):
        for name, value in row.items():
            kinds = {kind(row[name]) for row in examples if name in row}
            self.assertTrue(kinds, f"{name} is not in the example")
            self.assertIn(kind(value), kinds | {"NoneType"}, name)

    def test_every_query_of_the_apps_has_an_answer(self):
        for case in example("queries"):
            with self.subTest(id=case["id"]):
                rows = self.rows(case["text"])
                # The chips of a list always find something. Searches and links are about other data.
                if case["list"] and not case["search"] and not case["scope"]:
                    self.assertTrue(rows)
        for case in example("state_queries") + example("page_queries"):
            with self.subTest(id=case["id"]):
                self.rows(case["text"])

    def test_without_starrocks_there_are_no_flows(self):
        self.server.has_starrocks = False
        with self.assertRaisesRegex(BadRequest, "^starrocks_required$"):
            self.rows("in:flows time:last_1h")

    def test_the_answers_are_like_those_of_the_contract(self):
        for entity, name in (
            ("devices", "devices"),
            ("alerts", "alerts"),
            ("logs", "logs"),
            ("events", "events"),
            ("flows", "flows"),
            ("otel_trace_summaries", "traces"),
            ("otel_traces", "spans"),
            ("otel_metrics", "metrics"),
            ("interfaces", "interfaces"),
            ("camera_sources", "cameras"),
            ("timeseries_metrics if_index:1 metric_name:ifHCInOctets bucket:5m", "series"),
        ):
            with self.subTest(entity=entity):
                expected = example(f"query_{name}")
                answer = self.server.query({"query": f"in:{entity}", "limit": 100, "cursor": None})
                self.assertEqual(expected.keys(), answer.keys())
                self.assertTrue(answer["results"])
                for row in answer["results"]:
                    self.assert_like_example(row, expected["results"])

        changed = self.server.change_alert(FIRST_ALERT, "acknowledge", {})
        expected = example("alert_acknowledged")
        self.assertEqual(expected.keys(), changed.keys())
        self.assertEqual(expected["alert"].keys(), changed["alert"].keys())

    def test_pages_have_every_row_once(self):
        first = self.server.query({"query": "in:devices sort:hostname:asc", "limit": 100})
        self.assertEqual((20, "20"), (len(first["results"]), first["pagination"]["next_cursor"]))
        self.assertEqual(
            [f"host{n:02}.example.com" for n in range(1, 46)],
            [row["hostname"] for row in self.rows("in:devices sort:hostname:asc")],
        )
        # The apps show one page of a query with a limit, so it has to have all rows.
        answer = self.server.query({"query": "in:devices limit:30", "limit": 30, "cursor": None})
        self.assertEqual(30, len(answer["results"]))

    def test_devices_that_do_not_answer_come_first(self):
        found = self.rows("in:devices sort:is_available:asc,availability:asc,hostname:asc")
        states = [row["availability_state"] for row in found]
        self.assertEqual(["unavailable"] * 5 + ["unknown"] * 5 + ["available"] * 35, states)
        self.assertEqual(["host02.example.com", "host12.example.com"], [row["hostname"] for row in found[:2]])

    def test_devices_are_in_order_by_name_and_those_without_one_by_address(self):
        table = self.server._tables["devices"].rows
        for row, hostname, ip in ((table[4], None, "192.0.2.200"), (table[7], None, "192.0.2.9"), (table[8], None, None)):
            row |= {"hostname": hostname, "ip": ip}
        found = self.rows("in:devices sort:hostname:asc,ip:asc,uid:asc")
        self.assertEqual(45, len({row["uid"] for row in found}))
        named = [row["hostname"] for row in found[:-3]]
        self.assertEqual(sorted(named), named)
        self.assertEqual(["192.0.2.9", "192.0.2.200", None], [row["ip"] for row in found[-3:]])
        # The other way round they come first.
        self.assertIsNone(self.rows("in:devices sort:hostname:desc")[0]["hostname"])

    def test_filters(self):
        def hosts(*numbers):
            return [f"host{n:02}.example.com" for n in numbers]

        for query, column, expected in (
            ('in:devices hostname:"%HOST4%"', "hostname", hosts(*range(40, 46))),
            ('in:devices ip:"192.0.2.10"', "hostname", hosts(10)),
            ('in:devices ip:"192.0.2.0/30"', "hostname", hosts(1, 2, 3)),
            ('in:devices mac:"00-00-5e-00-53-0a"', "hostname", hosts(10)),
            ("in:devices availability:unavailable", "hostname", hosts(2, 12, 22, 32, 42)),
            ("in:devices first_seen:last_7d", "hostname", hosts(*range(41, 46))),
            (f'in:logs device_id:"{HOST01}"', "source_ip", ["192.0.2.1"] * 3),
            ('in:logs body:"%request 12 %"', "severity_text", ["INFO"]),
            (
                "in:logs severity:(error) severity_number:(13) severity_match:any time:last_1h",
                "severity_number",
                [17, 13, 17, 13],
            ),
            (f'in:events device_uid:("{HOST01}","host02.example.com","192.0.2.3")', "severity_id", [4, 3, 1]),
            ("in:events time:last_1h", "severity_id", [4, 3, 1, 4]),
            ('in:flows ip:"198.51.100.8" time:last_5m', "src_endpoint_port", [50002, 50005]),
            ('in:flows cidr:"198.51.100.0/24" protocol_group:tcp time:last_3m', "src_endpoint_port", [50001, 50002]),
            ("in:flows direction:inbound sort:bytes_total:desc time:last_5m", "src_endpoint_port", [50005, 50002]),
            ("in:otel_trace_summaries error_count:>0 time:last_1h", "trace_id", [f"a{n:031}" for n in (1, 5)]),
            ('in:alerts title:"%(full)%"', "title", []),
        ):
            with self.subTest(query=query):
                self.assertEqual(expected, [row[column] for row in self.rows(query)])

    def test_a_negated_filter_has_all_other_rows(self):
        def numbers(filters):
            return [int(row["id"][-3:]) for row in self.rows(f"in:camera_sources {filters} sort:display_name:asc")]

        available = numbers("availability:(available,online,active,healthy)")
        self.assertEqual({2, 3, 12, 14, 16, 22}, set(range(1, 25)) - set(available))
        # The third camera has no status, so it has none of the four.
        self.assertEqual(
            [2, 3, 12, 14, 16, 22],
            numbers("!availability:available !availability:online !availability:active !availability:healthy"),
        )
        # An address is at one end of a flow or the other.
        flows = self.rows("in:flows")
        others = self.rows('in:flows !ip:"198.51.100.8"')
        ends = [{row["src_endpoint_ip"], row["dst_endpoint_ip"]} for row in flows]
        self.assertEqual(sum("198.51.100.8" not in pair for pair in ends), len(others))
        self.assertLess(len(others), len(flows))

    def test_a_log_leads_to_its_trace_and_an_alert_to_its_device(self):
        log = self.rows("in:logs sort:timestamp:desc")[0]
        [trace] = self.rows(f'in:otel_trace_summaries trace_id:"{log["trace_id"]}" time:last_7d', limit=1)
        self.assertEqual(1, trace["error_count"])
        spans = self.rows(f'in:otel_traces trace_id:"{log["trace_id"]}" time:last_7d sort:start_time_unix_nano:asc')
        self.assertEqual([None, trace["root_span_id"], trace["root_span_id"]], [row["parent_span_id"] for row in spans])
        self.assertEqual(trace["span_count"], len(spans))
        [device] = self.rows(f'in:devices uid:"{self.alert()["device_uid"]}"')
        self.assertIn(device["hostname"], self.alert()["title"])

    def test_an_action_moves_an_alert_to_another_list(self):
        def ids(status):
            return [row["id"] for row in self.rows(f"in:alerts status:{status}")]

        self.assertEqual([FIRST_ALERT, SNOOZED_ALERT], [row["id"] for row in self.rows(OPEN_ALERTS)[:2]])
        for action, applied, status in (
            ("acknowledge", True, "acknowledged"),
            ("acknowledge", False, "acknowledged"),
            ("snooze", False, "acknowledged"),
            ("resolve", True, "resolved"),
            ("resolve", False, "resolved"),
        ):
            with self.subTest(action=action, status=status):
                answer = self.server.change_alert(FIRST_ALERT, action, {"duration": "1h"})
                self.assertEqual((applied, self.alert()), (answer["applied"], answer["alert"]))
                self.assertIn(FIRST_ALERT, ids(status))
                self.assertNotIn(FIRST_ALERT, ids("(pending,escalated)"))
        self.assertEqual("operator@example.com", self.alert()["acknowledged_by"])

    def test_a_snoozed_alert_stays_open_until_its_time_is_over(self):
        def change(action, **body):
            answer = self.server.change_alert(FIRST_ALERT, action, body)
            return answer["applied"], answer["alert"]["snooze_until"]

        self.assertEqual((False, None), change("unsnooze"))
        self.assertEqual((True, "2026-01-05T12:15:00Z"), change("snooze", duration="15m"))
        self.assertEqual("escalated", self.alert()["status"])
        self.assertEqual((True, None), change("unsnooze"))
        change("snooze", duration="15m")
        self.now += timedelta(minutes=16)
        self.assertFalse(change("unsnooze")[0])

    def test_a_chart_has_a_point_for_each_bucket(self):
        usage = (
            'in:timeseries_metrics device_id:"{}" metric_name:"cpu.usage_percent" time:last_24h bucket:15m agg:avg '
            "sort:timestamp:desc"
        )
        times = [row["timestamp"] for row in self.rows(usage.format(HOST01), limit=400)]
        self.assertEqual(("2026-01-04T12:00:00Z", "2026-01-05T12:00:00Z", 97), (times[0], times[-1], len(times)))
        # With fewer, the newest are kept, and they still begin with the oldest.
        first = self.server.query({"query": usage.format(HOST01), "limit": 2})
        self.assertEqual(
            (["2026-01-05T11:45:00Z", "2026-01-05T12:00:00Z"], "2"),
            ([row["timestamp"] for row in first["results"]], first["pagination"]["next_cursor"]),
        )
        # Without an agent.
        self.assertEqual([], self.rows(usage.format(HOST01.replace("101", "102")), limit=400))

    def test_counts(self):
        answer = self.server.query({"query": 'in:logs stats:"count() as total by severity"'})
        self.assertEqual(["severity", "total"], answer["schema"]["columns"])
        self.assertEqual(
            [("INFO", 30), ("ERROR", 15), ("WARN", 15)], [tuple(row.values()) for row in answer["results"]]
        )
        self.assertEqual([45], self.rows('in:devices stats:"count() as total"'))

    def test_a_query_with_a_mistake_is_refused_with_the_reason(self):
        for query, reason in (
            ("", "missing required field: query"),
            ("severity:error", "invalid request: queries must include an in:<entity> token"),
            ("in:nothing", "invalid request: unsupported entity 'nothing'"),
            ("in:logs colour:red", "invalid request: unsupported filter field for logs: 'colour'"),
            ("in:logs red", "invalid request: expected key:value, got 'red'"),
            ("in:logs sort:colour:asc", "invalid request: unsupported sort field for logs: 'colour'"),
            ("in:logs time:yesterday", "invalid request: unsupported time range 'yesterday'"),
            ("in:logs limit:0", "invalid request: limit must be a positive integer"),
            (
                "in:camera_sources !availability:(available,online)",
                "invalid request: unsupported operator for camera_sources text filter: NotIn",
            ),
            ('in:logs body:"open', "invalid request: unbalanced quotes or brackets"),
        ):
            with self.subTest(query=query):
                with self.assertRaises(BadRequest) as refusal:
                    self.rows(query)
                self.assertEqual(reason, str(refusal.exception))

    def test_an_unknown_alert_action_or_time_is_refused(self):
        for id, action, body, error in (
            ("00000000-0000-4000-8000-000000000999", "resolve", {}, NotFound),
            (FIRST_ALERT, "delete", {}, NotFound),
            (FIRST_ALERT, "snooze", {"duration": "2h"}, BadRequest),
        ):
            with self.subTest(id=id, action=action), self.assertRaises(error):
                self.server.change_alert(id, action, body)


if __name__ == "__main__":
    unittest.main()
