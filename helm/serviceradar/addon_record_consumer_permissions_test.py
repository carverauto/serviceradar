#!/usr/bin/env python3
"""What an addonRecords.consumers entry may do on the add-on record streams.

The contract is openspec add-addon-media-digest-and-record-relay D5 and
add-addon-record-returns D4: an entry's identity reads only its own add-ons'
records, through consumers only it can name, and publishes returns only for
those add-ons, only when the entry sets `returns: true`. The oracle is the
same NATS subject matching nats_static_user_permissions_test uses.
"""

import unittest

from nats_acl import (
    chart_subject,
    covers,
    index_users_by_subject,
    may,
    may_publish,
    render_static_users,
)
from nats_static_user_permissions_test import ADDON_STREAM_ACCESS

CONSUMERS = [
    {"identity": "example-consumer", "addons": ["ref-addon"], "returns": True},
    {"identity": "other-consumer", "addons": ["other-addon"]},
]
EXAMPLE = chart_subject("example-consumer")
OTHER = chart_subject("other-consumer")


def reads(consumer: str, addon: str) -> tuple[str, ...]:
    """What a client sends to read one add-on's records through a named pull consumer."""
    return (
        f"$JS.API.CONSUMER.CREATE.ADDON_RECORDS.{consumer}.addons.records.{addon}.v1",
        f"$JS.API.CONSUMER.INFO.ADDON_RECORDS.{consumer}",
        f"$JS.API.CONSUMER.MSG.NEXT.ADDON_RECORDS.{consumer}",
        f"$JS.ACK.ADDON_RECORDS.{consumer}.1.7.7.1700000000000000000.0",
        f"$JS.ACK.hub.ACCHASH.ADDON_RECORDS.{consumer}.1.7.7.1700000000000000000.0.Rn4x2",
    )


class ConsumerEntryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.users = index_users_by_subject(
            render_static_users({"addonRecords.consumers": CONSUMERS})
        )

    def test_recording_reader_is_scoped_and_can_also_enroll_for_metadata(self):
        name = "serviceradar-integrity-forwarder"
        identity = chart_subject(name)
        self.assertNotIn(identity, self.users)
        for enrolled in (False, True):
            values = {"cameraRecordingEvents.enabled": True}
            if enrolled:
                values["addonRecords.consumers"] = [
                    dict(CONSUMERS[0], identity=name, streamMetadata=True)
                ]
            users = index_users_by_subject(render_static_users(values))
            reader = users[identity]
            gateway = users[chart_subject("serviceradar-agent-gateway")]
            self.assertTrue(may(gateway, "subscribe", "events.example"))
            for denied in ("$SYS.example", "flow.attributed.example", "flow.host-slice.example"):
                self.assertFalse(may(gateway, "subscribe", denied))
            inbox = "_INBOX.serviceradar-integrity-forwarder.reply"
            collector = users[chart_subject("serviceradar-log-collector")]
            self.assertTrue(may(collector, "subscribe", "_INBOX.example.reply"))
            # A JetStream pull can deliver a recording subject to an inbox subscription.
            self.assertTrue(any(
                covers(pattern, "camera.recording.blocks.v1")
                for pattern in collector["subscribe"]["deny"]
            ))
            core = chart_subject("serviceradar-core")
            replay = "camera.rpc.recording.replay.v1"
            for subject, user in users.items():
                self.assertEqual(subject == identity, may(user, "subscribe", inbox), subject)
                self.assertFalse(may(user, "subscribe", "camera.recording.blocks.v1"), subject)
                # Only core answers replay requests, and only the reader sends them.
                self.assertEqual(subject == core, may(user, "subscribe", replay), subject)
                self.assertEqual(subject == identity, may(user, "publish", replay), subject)
            for verb in ("INFO", "MSG.GET"):
                self.assertTrue(may_publish(reader, f"$JS.API.STREAM.{verb}.CAMERA_RECORDING_EVENTS"))
                self.assertEqual(enrolled, may_publish(reader, f"$JS.API.STREAM.{verb}.VANTAGE_STREAM_METADATA"))
            self.assertTrue(may_publish(users[chart_subject("serviceradar-core")], "camera.recording.blocks.v1"))
            for subject in ("camera.recording.blocks.v1", "$JS.API.STREAM.DELETE.CAMERA_RECORDING_EVENTS",
                            "$JS.API.STREAM.MSG.GET.AUDIT_EVENTS"):
                self.assertFalse(may_publish(reader, subject))

    def test_metadata_lookup_requires_explicit_opt_in(self):
        users = index_users_by_subject(render_static_users({
            "addonRecords.consumers": [dict(CONSUMERS[0], streamMetadata=True), CONSUMERS[1]]
        }))
        for verb in ("INFO", "MSG.GET"):
            subject = f"$JS.API.STREAM.{verb}.VANTAGE_STREAM_METADATA"
            self.assertTrue(may_publish(users[EXAMPLE], subject))
            self.assertFalse(may_publish(self.users[EXAMPLE], subject))
            self.assertFalse(may_publish(users[OTHER], subject))
        self.assertFalse(may_publish(users[EXAMPLE], "vantage.events.stream_metadata.v1"))
        self.assertFalse(may_publish(users[EXAMPLE], "$JS.API.STREAM.DELETE.VANTAGE_STREAM_METADATA"))

    def test_an_entry_reads_its_add_on_and_returns_to_it(self):
        example = self.users[EXAMPLE]
        for subject in reads("example-consumer_ref-addon", "ref-addon") + (
            "$JS.API.CONSUMER.DELETE.ADDON_RECORDS.example-consumer_ref-addon",
            "addons.returns.ref-addon.v1",
        ):
            with self.subTest(publish=subject):
                self.assertTrue(may_publish(example, subject))
        self.assertTrue(may(example, "subscribe", "_INBOX.example-consumer.Zk3x9.1"))

    def test_an_entry_reaches_nothing_else_on_the_streams(self):
        example = self.users[EXAMPLE]
        for subject in (
            # Its own consumer name with another add-on's filter, and the reverse.
            "$JS.API.CONSUMER.CREATE.ADDON_RECORDS.example-consumer_ref-addon"
            ".addons.records.other-addon.v1",
            "$JS.API.CONSUMER.CREATE.ADDON_RECORDS.example-consumer_other-addon"
            ".addons.records.other-addon.v1",
            # The other entry's consumer, and reads no filter can bind.
            *reads("other-consumer_other-addon", "other-addon"),
            *ADDON_STREAM_ACCESS[:-1],
            # Account and stream metadata it does not need to bind its consumer.
            "$JS.API.INFO",
            "$JS.API.STREAM.INFO.ADDON_RECORDS",
            "addons.returns.other-addon.v1",
            "addons.returns.ref-addon.v2",
            "addons.records.ref-addon.v1",
        ):
            with self.subTest(publish=subject):
                self.assertFalse(may_publish(example, subject))
        for subject in ("_INBOX.Qa71c.4", "_INBOX.other-consumer.1", "addons.records.ref-addon.v1"):
            with self.subTest(subscribe=subject):
                self.assertFalse(may(example, "subscribe", subject))

    def test_returns_need_the_entry_to_ask_for_them(self):
        other = self.users[OTHER]
        self.assertTrue(may_publish(other, reads("other-consumer_other-addon", "other-addon")[0]))
        self.assertFalse(may_publish(other, "addons.returns.other-addon.v1"))
        declined = index_users_by_subject(
            render_static_users(
                {"addonRecords.consumers": [
                    {"identity": "example-consumer", "addons": ["ref-addon"], "returns": False}
                ]}
            )
        )[EXAMPLE]
        self.assertFalse(may_publish(declined, "addons.returns.ref-addon.v1"))

    def test_only_the_returning_entry_and_the_open_identities_may_return(self):
        publishers = sorted(
            subject.split(",")[0]
            for subject, user in self.users.items()
            if may_publish(user, "addons.returns.ref-addon.v1")
        )
        self.assertEqual(
            publishers, ["CN=example-consumer", "CN=serviceradar-tools", "O=ServiceRadar"]
        )

    def test_only_core_and_the_open_identities_see_return_deliveries(self):
        inbox = "_INBOX.addon_returns.Zk3x9"
        subscribers = sorted(
            subject.split(",")[0]
            for subject, user in self.users.items()
            if may(user, "subscribe", inbox)
        )
        self.assertEqual(
            subscribers, ["CN=serviceradar-core", "CN=serviceradar-tools", "O=ServiceRadar"]
        )
        # JetStream pull deliveries can carry the stored subject on the wire.
        # An inbox subscriber therefore needs a deny for that subject too.
        wire_subject = "addons.returns.ref-addon.v1"
        for subject, user in self.users.items():
            if subject.split(",")[0] in subscribers:
                continue
            permissions = user.get("subscribe") or {}
            if any(covers(pattern, inbox) for pattern in permissions.get("allow") or []):
                with self.subTest(identity=subject):
                    self.assertTrue(
                        any(
                            covers(pattern, wire_subject)
                            for pattern in permissions.get("deny") or []
                        )
                    )
        collector = self.users[chart_subject("serviceradar-log-collector")]
        self.assertTrue(may(collector, "subscribe", "_INBOX.Qa71c.4"))


class ConsumerEntryValidationTest(unittest.TestCase):
    def test_consumers_must_be_a_list(self):
        for consumers in (
            {"worker": {"identity": "example-consumer", "addons": ["ref-addon"]}},
            {},
            False,
            0,
            "",
        ):
            with self.subTest(consumers=consumers):
                with self.assertRaisesRegex(AssertionError, "must be a list"):
                    render_static_users({"addonRecords.consumers": consumers})

    def test_null_or_empty_consumers_render_the_default_users(self):
        default = index_users_by_subject(render_static_users())
        for consumers in (None, []):
            with self.subTest(consumers=consumers):
                users = render_static_users({"addonRecords.consumers": consumers})
                self.assertEqual(index_users_by_subject(users), default)

    def assert_refused(self, consumers, message):
        with self.assertRaisesRegex(AssertionError, message):
            render_static_users({"addonRecords.consumers": consumers})

    def test_entries_that_could_reach_another_identity_are_refused(self):
        for consumers, message in (
            # An underscore would make <identity>_<addon_id> ambiguous.
            ([{"identity": "example_consumer", "addons": ["ref-addon"]}], "identity"),
            ([{"identity": "Example", "addons": ["ref-addon"]}], "identity"),
            ([{"addons": ["ref-addon"]}], "identity"),
            ([{"identity": "serviceradar-core", "addons": ["ref-addon"]}], "already a NATS identity"),
            # The broker's own certificate, which the chart issues with clientAuth.
            ([{"identity": "serviceradar-nats", "addons": ["ref-addon"]}], "already a NATS identity"),
            (CONSUMERS + [{"identity": "example-consumer", "addons": ["b"]}], "already a NATS identity"),
            ([{"identity": "example-consumer", "addons": []}], "at least one add-on"),
            ([{"identity": "example-consumer", "addons": ["ref.addon"]}], "not an add-on ID"),
            ([{"identity": "example-consumer", "addons": [">"]}], "not an add-on ID"),
            # A quoted "false" is not a boolean, and must not grant returns.
            ([{"identity": "example-consumer", "addons": ["ref-addon"], "returns": "false"}],
             "returns must be true or false"),
            ([{"identity": True, "addons": ["ref-addon"]}], "identity"),
            ([{"identity": "example-consumer", "addons": {"a": "ref-addon"}}], "at least one add-on"),
            ([{"identity": "example-consumer", "addons": "ref-addon"}], "at least one add-on"),
            ([{"identity": "example-consumer", "addons": [1]}], "not an add-on ID"),
            ([{"identity": "a" * 65, "addons": ["ref-addon"]}], "identity"),
            ([{"identity": "example-consumer", "addons": ["a" * 129]}], "not an add-on ID"),
            # Inboxes core's EventWriter, the media worker and evidence exports receive on.
            ([{"identity": "serviceradar", "addons": ["ref-addon"]}], "inbox"),
            ([{"identity": "media-worker", "addons": ["ref-addon"]}], "inbox"),
            ([{"identity": "integrity-export", "addons": ["ref-addon"]}], "inbox"),
        ):
            with self.subTest(consumers=consumers):
                self.assert_refused(consumers, message)


    def test_the_longest_accepted_entry_renders(self):
        users = index_users_by_subject(
            render_static_users(
                {"addonRecords.consumers": [{"identity": "a" * 64, "addons": ["b" * 128]}]}
            )
        )
        self.assertIn(chart_subject("a" * 64), users)


class GuardReachabilityTest(unittest.TestCase):
    def test_a_literal_grant_on_a_return_subject_is_guarded(self):
        users = index_users_by_subject(
            render_static_users(
                {
                    "k8sInventory.enabled": True,
                    "k8sInventory.nats.subject": "addons.returns.ref-addon.v1",
                }
            )
        )
        inventory = users[chart_subject("serviceradar-k8s-inventory")]
        self.assertFalse(may_publish(inventory, "addons.returns.ref-addon.v1"))
        # Its other grants still stand.
        self.assertTrue(may_publish(inventory, "inventory.k8s.nodes"))

    def test_an_identity_that_cannot_reach_the_streams_is_left_unchanged(self):
        inventory = index_users_by_subject(render_static_users({"k8sInventory.enabled": True}))[
            chart_subject("serviceradar-k8s-inventory")
        ]
        self.assertNotIn("addons.returns.>", inventory["publish"].get("deny") or [])
        self.assertTrue(may_publish(inventory, "$JS.API.STREAM.CREATE.k8s_inventory"))

if __name__ == "__main__":
    unittest.main()
