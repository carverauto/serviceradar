#!/usr/bin/env python3
"""Permissions for recordings, media, audit events and RUM."""

import unittest
import yaml

from nats_acl import (
    BACKFILL_JOBS,
    CORE,
    LIVE_JOBS,
    TEXT_EMBED_REQUEST,
    OTHER_INBOX,
    RENDERINGS,
    VANTAGE,
    WEB_NG,
    chart_subject,
    index_users_by_subject,
    may,
    may_publish,
    render_static_users,
    render_static_users_configmap,
)


class RecordingEventPublisherTest(unittest.TestCase):
    """Core relays recording catalog events and a downstream receipt consumer
    records each one, so no other identity, open ones included, may publish
    anywhere under camera.recording."""

    def test_only_core_may_publish_recording_catalog_events(self):
        renderings = dict(RENDERINGS, **{"recording events enabled": {"cameraRecordingEvents.enabled": True}})
        for rendering, values in renderings.items():
            enabled = values.get("cameraRecordingEvents.enabled", False)
            users = render_static_users(values)
            for subject, expected in (
                ("camera.recording.blocks.v1", ["CN=serviceradar-core"] if enabled else []),
                ("camera.recording.synthetic.v2", []),
            ):
                with self.subTest(rendering=rendering, subject=subject):
                    publishers = sorted(
                        user["user"].split(",")[0] for user in users if may_publish(user, subject)
                    )
                    self.assertEqual(publishers, expected)

    def test_only_core_the_reader_and_operators_reach_the_recording_stream_api(self):
        """JetStream request subjects of the pinned nats-server
        (server/jetstream_api.go) that act on CAMERA_RECORDING_EVENTS. The
        operator tools pod keeps them for stream maintenance."""
        operators = ["CN=serviceradar-core", "CN=serviceradar-tools"]
        reader = ["CN=serviceradar-integrity-forwarder"]
        users = render_static_users({"cameraRecordingEvents.enabled": True})
        for subject in (
            "$JS.API.STREAM.UPDATE.CAMERA_RECORDING_EVENTS",
            "$JS.API.STREAM.DELETE.CAMERA_RECORDING_EVENTS",
            "$JS.API.STREAM.PURGE.CAMERA_RECORDING_EVENTS",
            "$JS.API.STREAM.INFO.CAMERA_RECORDING_EVENTS",
            "$JS.API.STREAM.MSG.GET.CAMERA_RECORDING_EVENTS",
            "$JS.API.STREAM.MSG.DELETE.CAMERA_RECORDING_EVENTS",
            "$JS.API.DIRECT.GET.CAMERA_RECORDING_EVENTS",
            "$JS.API.DIRECT.GET.CAMERA_RECORDING_EVENTS.camera.recording.blocks.v1",
            "$JS.API.CONSUMER.CREATE.CAMERA_RECORDING_EVENTS.reader.camera.recording.>",
            "$JS.API.CONSUMER.DURABLE.CREATE.CAMERA_RECORDING_EVENTS.probe",
            "$JS.API.CONSUMER.DELETE.CAMERA_RECORDING_EVENTS.reader",
            "$JS.API.CONSUMER.MSG.NEXT.CAMERA_RECORDING_EVENTS.reader",
            "$JS.ACK.CAMERA_RECORDING_EVENTS.reader.1.7.7.1700000000000000000.0",
        ):
            extra = reader if subject in (
                "$JS.API.STREAM.INFO.CAMERA_RECORDING_EVENTS",
                "$JS.API.STREAM.MSG.GET.CAMERA_RECORDING_EVENTS",
                "$JS.API.CONSUMER.CREATE.CAMERA_RECORDING_EVENTS.reader.camera.recording.>",
                "$JS.API.CONSUMER.MSG.NEXT.CAMERA_RECORDING_EVENTS.reader",
                "$JS.ACK.CAMERA_RECORDING_EVENTS.reader.1.7.7.1700000000000000000.0",
            ) else []
            with self.subTest(subject=subject):
                publishers = sorted(
                    user["user"].split(",")[0] for user in users if may_publish(user, subject)
                )
                self.assertEqual(publishers, sorted(operators + extra))


class AuditChangeEventPermissionsTest(unittest.TestCase):
    """Core relays audit change events, scope snapshots, and capture status;
    no other identity, open ones included, may publish under audit.> or read
    AUDIT_CHANGE_EVENTS unless auditEvents.enabled grants the scoped reader."""

    def test_only_core_may_publish_audit_change_events(self):
        renderings = dict(RENDERINGS, **{"audit events enabled": {"auditEvents.enabled": True}})
        for rendering, values in renderings.items():
            enabled = values.get("auditEvents.enabled", False)
            users = render_static_users(values)
            for subject, expected in (
                ("audit.scope.v1", ["CN=serviceradar-core"] if enabled else []),
                ("audit.capture.v1.status", ["CN=serviceradar-core"] if enabled else []),
                ("audit.changes.v1.recording.holds", ["CN=serviceradar-core"] if enabled else []),
                ("audit.synthetic.v2", []),
            ):
                with self.subTest(rendering=rendering, subject=subject):
                    publishers = sorted(
                        user["user"].split(",")[0] for user in users if may_publish(user, subject)
                    )
                    self.assertEqual(publishers, expected)

    def test_only_core_the_reader_and_operators_reach_the_audit_stream_api(self):
        operators = ["CN=serviceradar-core", "CN=serviceradar-tools"]
        reader = ["CN=serviceradar-integrity-forwarder"]
        users = render_static_users({"auditEvents.enabled": True})
        for subject, extra in (
            ("$JS.API.STREAM.UPDATE.AUDIT_CHANGE_EVENTS", []),
            ("$JS.API.STREAM.DELETE.AUDIT_CHANGE_EVENTS", []),
            ("$JS.API.STREAM.PURGE.AUDIT_CHANGE_EVENTS", []),
            ("$JS.API.STREAM.INFO.AUDIT_CHANGE_EVENTS", reader),
            ("$JS.API.STREAM.MSG.GET.AUDIT_CHANGE_EVENTS", reader),
            ("$JS.API.CONSUMER.CREATE.AUDIT_CHANGE_EVENTS.reader.audit.changes.v1.>", reader),
            ("$JS.API.CONSUMER.MSG.NEXT.AUDIT_CHANGE_EVENTS.reader", reader),
            ("$JS.ACK.AUDIT_CHANGE_EVENTS.reader.1.7.7.1700000000000000000.0", reader),
        ):
            with self.subTest(subject=subject):
                publishers = sorted(
                    user["user"].split(",")[0] for user in users if may_publish(user, subject)
                )
                self.assertEqual(publishers, sorted(operators + extra))


class RecordingEvidencePermissionsTest(unittest.TestCase):
    """Receipt lookups and bundle exports are separate opt-in request/reply
    routes from web-ng to the integrity forwarder. No other identity, open ones
    included, may send, answer or observe an enabled route."""

    WEB_NG = "CN=serviceradar-web-ng"
    FORWARDER = "CN=serviceradar-integrity-forwarder"
    RECEIPT = ("integrity.rpc.evidence.capabilities.v1", "integrity.replies.coverage.v1.Zk3x9")
    BUNDLE = ("integrity.rpc.evidence.bundle.v1", "_INBOX.integrity-export.Zk3x9")

    RECORDING_ON = {"cameraRecordingEvents.enabled": True}
    RECEIPT_ON = dict(RECORDING_ON, **{"webNg.recordingEvidence.enabled": True})
    EXPORT_ON = dict(RECEIPT_ON, **{"webNg.recordingEvidence.exportEnabled": True})

    def holders(self, users, direction, subject):
        return sorted(user["user"].split(",")[0] for user in users if may(user, direction, subject))

    def test_an_enabled_route_is_reached_only_by_its_two_ends(self):
        for values, (request, reply), repliers in (
            (self.RECEIPT_ON, self.RECEIPT, [self.FORWARDER]),
            (self.EXPORT_ON, self.RECEIPT, [self.FORWARDER]),
            # web-ng already publishes to every inbox.
            (self.EXPORT_ON, self.BUNDLE, [self.FORWARDER, self.WEB_NG]),
        ):
            users = render_static_users(values)
            with self.subTest(values=values, request=request):
                self.assertEqual(self.holders(users, "publish", request), [self.WEB_NG])
                self.assertEqual(self.holders(users, "subscribe", request), [self.FORWARDER])
                self.assertEqual(self.holders(users, "publish", reply), repliers)
                self.assertEqual(self.holders(users, "subscribe", reply), [self.WEB_NG])

    def test_a_disabled_route_is_granted_to_neither_end(self):
        for values, (request, reply) in (
            ({}, self.RECEIPT),
            ({}, self.BUNDLE),
            (self.RECORDING_ON, self.RECEIPT),
            (self.RECORDING_ON, self.BUNDLE),
            (self.RECEIPT_ON, self.BUNDLE),
        ):
            users = render_static_users(values)
            with self.subTest(values=values, request=request):
                self.assertNotIn(self.WEB_NG, self.holders(users, "publish", request))
                self.assertNotIn(self.FORWARDER, self.holders(users, "subscribe", request))
                self.assertNotIn(self.FORWARDER, self.holders(users, "publish", reply))


class RumBeaconAndPolicyPermissionsTest(unittest.TestCase):
    def test_rum_collectors_and_core_hold_expected_rum_permissions(self):
        users = {user["user"].split(",")[0]: user for user in render_static_users()}
        for collector in ("CN=serviceradar-log-collector", "CN=serviceradar-otel"):
            with self.subTest(collector=collector):
                self.assertTrue(may_publish(users[collector], "rum.beacons.prop-01"))
                self.assertTrue(may_publish(users[collector], "metrics.rum.prop-01"))
                self.assertTrue(may_publish(users[collector], "config.rum.policy.snapshot"))
                self.assertTrue(may(users[collector], "subscribe", "config.rum.policy.updates"))

        core = users["CN=serviceradar-core"]
        self.assertTrue(may_publish(core, "config.rum.policy.updates"))
        self.assertTrue(may(core, "subscribe", "config.rum.policy.snapshot"))
        self.assertTrue(may(core, "subscribe", "rum.beacons.prop-01"))

    def test_unrelated_identities_cannot_publish_rum_beacons(self):
        users = {user["user"].split(",")[0]: user for user in render_static_users()}
        for identity in (
            "CN=serviceradar-agent",
            "CN=serviceradar-flowgger",
            "CN=serviceradar-trapd",
        ):
            with self.subTest(identity=identity):
                self.assertFalse(may_publish(users[identity], "rum.beacons.prop-01"))
                self.assertFalse(may_publish(users[identity], "metrics.rum.prop-01"))


MEDIA_WORKER = chart_subject("serviceradar-media-worker")
JOBS_STREAM = "CAMERA_MEDIA_JOBS"
LIVE_CONSUMER = "camera_visual_index_worker_v1_live"
BACKFILL_CONSUMER = "camera_visual_index_worker_v1_backfill"
# Text-embedding requests (the Vantage provider) on the embedder's id and version.
# The worker's own inboxes (SERVICERADAR_MEDIA_WORKER_NATS_INBOX_PREFIX), and an
# inbox of the kind EventWriter pulls telemetry into.
WORKER_INBOX = "_INBOX.media-worker.Zk3x9.1"


class MediaWorkerPermissionsTest(unittest.TestCase):
    """The Vantage addon's media worker identity, enabled by vantage.enabled."""

    @classmethod
    def setUpClass(cls):
        cls.enabled_cm = render_static_users_configmap({"vantage.enabled": True})
        cls.disabled_cm = render_static_users_configmap()
        cls.enabled = index_users_by_subject(yaml.safe_load(cls.enabled_cm["static-users.yaml"]))
        cls.disabled = index_users_by_subject(yaml.safe_load(cls.disabled_cm["static-users.yaml"]))

    def test_static_user_subjects_match_full_certificate_subjects(self):
        enabled_identities = yaml.safe_load(self.enabled_cm["chart-identities.yaml"])
        disabled_identities = yaml.safe_load(self.disabled_cm["chart-identities.yaml"])
        for subject in (MEDIA_WORKER, VANTAGE, CORE, WEB_NG):
            self.assertIn(subject, self.enabled)
            self.assertIn(subject, self.disabled)
            self.assertIn(subject, enabled_identities)
        self.assertNotIn(MEDIA_WORKER, disabled_identities)
        self.assertNotIn(VANTAGE, disabled_identities)

    def test_the_worker_can_run_its_job_loop_and_answer_searches_only_while_enabled(self):
        # What the addon media worker sends through async-nats: stream
        # get-or-create, durable consumer get-or-create (named, with its filter),
        # pulls, acks, result and metrics publishes, and replies to requesters.
        # Disabled, the same identity (say, a certificate left from an earlier
        # enablement) is refused every one of them.
        publish = (
            f"$JS.API.STREAM.INFO.{JOBS_STREAM}",
            f"$JS.API.STREAM.CREATE.{JOBS_STREAM}",
            "$JS.API.STREAM.INFO.CAMERA_MEDIA_RESULTS",
            "$JS.API.STREAM.CREATE.CAMERA_MEDIA_RESULTS",
            f"$JS.API.CONSUMER.INFO.{JOBS_STREAM}.{LIVE_CONSUMER}",
            f"$JS.API.CONSUMER.CREATE.{JOBS_STREAM}.{LIVE_CONSUMER}.{LIVE_JOBS}",
            f"$JS.API.CONSUMER.MSG.NEXT.{JOBS_STREAM}.{LIVE_CONSUMER}",
            f"$JS.ACK.{JOBS_STREAM}.{LIVE_CONSUMER}.1.17.9.1700000000000000000.0",
            f"$JS.API.CONSUMER.INFO.{JOBS_STREAM}.{BACKFILL_CONSUMER}",
            f"$JS.API.CONSUMER.CREATE.{JOBS_STREAM}.{BACKFILL_CONSUMER}.{BACKFILL_JOBS}",
            f"$JS.API.CONSUMER.MSG.NEXT.{JOBS_STREAM}.{BACKFILL_CONSUMER}",
            f"$JS.ACK.{JOBS_STREAM}.{BACKFILL_CONSUMER}.1.3.3.1700000000000000000.0",
            "media.results.visual_index.v1",
            "telemetry.media_worker.metrics.v1",
            # The embedding reply goes to the requester's reply subject.
            OTHER_INBOX,
        )
        subscribe = (TEXT_EMBED_REQUEST, WORKER_INBOX)
        for rendering, users, expected in (
            ("enabled", self.enabled, True),
            ("disabled", self.disabled, False),
        ):
            worker = users[MEDIA_WORKER]
            for subject in publish:
                with self.subTest(rendering=rendering, publish=subject):
                    self.assertEqual(may_publish(worker, subject), expected)
            for subject in subscribe:
                with self.subTest(rendering=rendering, subscribe=subject):
                    self.assertEqual(may(worker, "subscribe", subject), expected)

    def test_the_worker_reaches_no_other_stream_and_dispatches_nothing(self):
        worker = self.enabled[MEDIA_WORKER]
        for subject in (
            LIVE_JOBS,
            f"$JS.API.STREAM.DELETE.{JOBS_STREAM}",
            "$JS.API.STREAM.PURGE.CAMERA_MEDIA_RESULTS",
            "$JS.API.CONSUMER.CREATE.CAMERA_MEDIA_RESULTS.synthetic_projector.media.results.visual_index.v1",
            f"$JS.API.CONSUMER.DELETE.{JOBS_STREAM}.{LIVE_CONSUMER}",
            "$JS.API.CONSUMER.MSG.NEXT.events.synthetic_consumer",
            "$JS.ACK.events.synthetic_consumer.1.1.1.1.0",
            "$KV.serviceradar-datasvc.synthetic-key",
            "events.synthetic",
            "logs.internal.synthetic",
        ):
            with self.subTest(publish=subject):
                self.assertFalse(may_publish(worker, subject))
        # Deliveries for other services' inboxes (EventWriter pulls telemetry
        # into _INBOX.<id>) must not reach the worker.
        for subject in (LIVE_JOBS, "media.results.visual_index.v1", "events.synthetic", OTHER_INBOX):
            with self.subTest(subscribe=subject):
                self.assertFalse(may(worker, "subscribe", subject))

    def test_core_and_web_ng_hold_no_camera_media_grants(self):
        for rendering, users in (("enabled", self.enabled), ("disabled", self.disabled)):
            for name, identity in (("core", users[CORE]), ("web-ng", users[WEB_NG])):
                for subject in (LIVE_JOBS, BACKFILL_JOBS, TEXT_EMBED_REQUEST):
                    with self.subTest(rendering=rendering, identity=name, publish=subject):
                        self.assertFalse(may_publish(identity, subject))


if __name__ == "__main__":
    unittest.main()
