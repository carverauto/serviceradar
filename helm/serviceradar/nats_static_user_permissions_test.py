#!/usr/bin/env python3
"""What each built-in NATS identity may publish and subscribe.

The oracle is NATS subject matching applied to each user's allow and deny
lists, with the broker's rule that an empty allow list means every subject.

EventWriter stores a batch from logs.normalized.> without running Zen rules, so
the broker has to refuse that subject to every identity but the log collector.
An identity whose feature is off must be refused everything.
"""

import unittest

import yaml

from chart_render import render_document


NORMALIZED_SUBJECT = "logs.normalized.syslog"
LOG_COLLECTOR = "CN=serviceradar-log-collector"

# The default rendering leaves the flow and inventory identities with an empty
# allow list; enabling them gives each a scoped list instead.
RENDERINGS = {
    "default": {},
    "flow collector and k8s inventory enabled": {
        "flowCollector.enabled": True,
        "k8sInventory.enabled": True,
    },
    "vantage enabled": {"vantage.enabled": True},
}


def render_static_users_configmap(values=None):
    """The static-users ConfigMap's data, which core and the broker read."""
    config_map = render_document(
        "templates/nats.yaml", values or {}, namespace="nats-test",
        kind="ConfigMap", name="serviceradar-nats-static-users",
    )
    return config_map["data"]


def render_static_users(values=None):
    return yaml.safe_load(render_static_users_configmap(values)["static-users.yaml"])


def covers(pattern: str, subject: str) -> bool:
    """NATS subject matching: `*` is one token and `>` is one or more trailing tokens."""
    pattern_tokens = pattern.split(".")
    subject_tokens = subject.split(".")
    for index, token in enumerate(pattern_tokens):
        if token == ">":
            return index == len(pattern_tokens) - 1 and len(subject_tokens) > index
        if index >= len(subject_tokens):
            return False
        if token != "*" and token != subject_tokens[index]:
            return False
    return len(pattern_tokens) == len(subject_tokens)


def may(user: dict, direction: str, subject: str) -> bool:
    """Static NATS semantics: a missing or empty allow list permits every subject, then deny applies."""
    block = user.get(direction) or {}
    allow = block.get("allow") or []
    allowed = not allow or any(covers(pattern, subject) for pattern in allow)
    denied = any(covers(pattern, subject) for pattern in block.get("deny") or [])
    return allowed and not denied


def may_publish(user: dict, subject: str) -> bool:
    return may(user, "publish", subject)


# No identity is granted this subject by name, so only an identity allowed
# every subject can reach it.
UNLISTED_SUBJECT = "unlisted.synthetic.subject"

# The identities the chart means to leave open: the operator tools pod, the
# legacy organization-wide certificate, and the gateway's subscriptions.
OPEN = {
    ("CN=serviceradar-tools", "publish"),
    ("CN=serviceradar-tools", "subscribe"),
    ("O=ServiceRadar", "publish"),
    ("O=ServiceRadar", "subscribe"),
    ("CN=serviceradar-agent-gateway", "subscribe"),
}

def chart_subject(cn: str) -> str:
    return f"CN={cn},OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"


def index_users_by_subject(users: list[dict]) -> dict[str, dict]:
    indexed: dict[str, dict] = {}
    for user in users:
        subject = user["user"]
        if subject in indexed:
            raise AssertionError(f"duplicate static NATS user subject: {subject}")
        indexed[subject] = user
    return indexed


# Identities that exist only for a feature the default rendering leaves off.
DISABLED_BY_DEFAULT = (
    chart_subject("serviceradar-flow-collector"),
    chart_subject("serviceradar-netflow-collector"),
    chart_subject("serviceradar-k8s-inventory"),
    chart_subject("serviceradar-media-worker"),
    chart_subject("serviceradar-vantage"),
)


class TelemetryWriterPermissionsTest(unittest.TestCase):
    def test_writer_can_publish_outputs_but_cannot_manage_streams_or_durables(self):
        identity = chart_subject("serviceradar-telemetry-writer")
        for enabled in (True, False):
            data = render_static_users_configmap({"telemetryWriter.enabled": enabled})
            identities = yaml.safe_load(data["chart-identities.yaml"])
            self.assertEqual(identities.count(identity), int(enabled))
            users = index_users_by_subject(yaml.safe_load(data["static-users.yaml"]))
            core = users[chart_subject("serviceradar-core")]
            for subject in (
                "$KV.SERVICERADAR_WRITER_SNAPSHOTS.settings",
                "$KV.SERVICERADAR_WRITER_LEASES.b001",
                "$KV.serviceradar_cutover.scale-alert-evaluation-pipeline",
                "$O.SERVICERADAR_WRITER_PAYLOADS.C.example",
                "$O.SERVICERADAR_WRITER_PAYLOADS.M.example",
                "$JS.API.STREAM.INFO.KV_SERVICERADAR_WRITER_SNAPSHOTS",
                "$JS.API.STREAM.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS",
                "$JS.API.CONSUMER.MSG.NEXT.STATE_V1.example",
                "$JS.API.STREAM.CREATE.TELEMETRY_WRITER_HEALTH",
                "$JS.API.CONSUMER.DURABLE.CREATE.TELEMETRY_WRITER_HEALTH.writer-health",
                "$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.example",
            ):
                self.assertTrue(may_publish(core, subject), subject)
            for subject in ("notify.v1.example", "serviceradar.telemetry_writer.heartbeat_delivery", "serviceradar.telemetry_writer.seasonal"):
                self.assertTrue(may(core, "subscribe", subject), subject)
            writer = users[identity]
            for subject in ("_INBOX.example", "telemetry.writer.exposure.load"):
                self.assertEqual(may(writer, "subscribe", subject), enabled, subject)
            for subject in (
                "$JS.API.STREAM.MSG.GET.KV_SERVICERADAR_WRITER_SNAPSHOTS",
                "$JS.API.CONSUMER.CREATE.KV_SERVICERADAR_WRITER_SNAPSHOTS.example",
                "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS.example",
                "$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.example",
                "$JS.FC.KV_SERVICERADAR_WRITER_SNAPSHOTS.example",
                "$JS.API.CONSUMER.MSG.NEXT.events.example", "$KV.telemetry_block_leases.b001",
                "metrics.event_writer.warehouse", "serviceradar.telemetry_writer.health.example", "serviceradar.telemetry_writer.seasonal",
                "metrics.ingestion_lanes", "telemetry.edge-record-dlq.v1.example",
                "addons.records.example.v1", "serviceradar.horizon.outages.example",
                "serviceradar.horizon.bgp.example", "state.v1.example.b001",
                "alerts.candidates.v1.b001.v0001", "notify.v1.example", "telemetry.dlq.v1.example",
            ):
                self.assertEqual(may_publish(writer, subject), enabled, subject)
            for subject in (
                "otel.traces.raw", "logs.otel", "otel.metrics.raw", "otel.metrics.derived",
                "logs.normalized.example", "serviceradar.horizon.other.example",
                "addons.records.example.v2", "$KV.other.example",
                "$JS.API.CONSUMER.CREATE.events", "$JS.API.CONSUMER.UPDATE.events.example",
                "$JS.API.CONSUMER.DURABLE.CREATE.events.example",
                "$JS.API.CONSUMER.DELETE.events.example",
                *(f"$JS.API.STREAM.{verb}.events" for verb in ("CREATE", "UPDATE", "DELETE", "PURGE")),
            ):
                self.assertFalse(may_publish(writer, subject), subject)


class ChartIdentityInventoryTest(unittest.TestCase):
    def test_inventory_names_each_issued_nats_client_subject_once(self):
        subjects = yaml.safe_load(render_static_users_configmap()["chart-identities.yaml"])
        self.assertIsInstance(subjects, list)
        clients = (
            "tools", "web-ng", "core", "agent-gateway", "datasvc", "agent",
            "log-collector", "trapd", "flow-collector", "bmp-collector",
            "falcosidekick", "trivy-sidecar", "k8s-inventory", "telemetry-writer",
        )
        self.assertCountEqual(subjects, [
            f"CN=serviceradar-{client},OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
            for client in clients
        ])


class OpenIdentityTest(unittest.TestCase):
    def test_only_the_intended_identities_reach_a_subject_nobody_listed(self):
        for rendering, values in RENDERINGS.items():
            with self.subTest(rendering=rendering):
                reached = {
                    (user["user"].split(",")[0], direction)
                    for user in render_static_users(values)
                    for direction in ("publish", "subscribe")
                    if may(user, direction, UNLISTED_SUBJECT)
                }
                self.assertEqual(reached, OPEN)

    def test_an_identity_whose_feature_is_off_is_refused_everything(self):
        users = index_users_by_subject(render_static_users())
        for subject_dn in DISABLED_BY_DEFAULT:
            for direction in ("publish", "subscribe"):
                for subject in (
                    UNLISTED_SUBJECT, "flows.raw.netflow", "inventory.k8s.nodes",
                    "_INBOX.reply", "$JS.API.INFO", "$SYS.REQ.SERVER.PING",
                ):
                    with self.subTest(user=subject_dn, direction=direction, subject=subject):
                        self.assertFalse(may(users[subject_dn], direction, subject))


class BmpSessionPermissionsTest(unittest.TestCase):
    def test_collector_can_publish_peer_and_router_session_events(self):
        users = index_users_by_subject(render_static_users())
        bmp = users[chart_subject("serviceradar-bmp-collector")]
        for subject in ("arancini.peers.v4_192_0_2_1.64496", "arancini.routers.v4_192_0_2_1"):
            with self.subTest(subject=subject):
                self.assertTrue(may_publish(bmp, subject))
                self.assertFalse(may(bmp, "subscribe", subject))
        self.assertFalse(may_publish(bmp, "arancini.other.router"))


class NormalizedLogSubjectTest(unittest.TestCase):
    def test_custom_otlp_log_grant_is_exact(self):
        subject = "logs.collector.only.example"
        users = render_static_users({"logCollector.otlp.logsSubject": subject})
        collector = next(u for u in users if u["user"].startswith(LOG_COLLECTOR + ","))
        self.assertTrue(may_publish(collector, subject))
        self.assertFalse(may_publish(collector, "logs.collector.only.other"))

    def test_only_the_log_collector_may_publish_normalized_logs(self):
        for rendering, values in RENDERINGS.items():
            with self.subTest(rendering=rendering):
                users = render_static_users(values)
                self.assertGreater(len(users), 10)
                publishers = sorted(
                    user["user"] for user in users if may_publish(user, NORMALIZED_SUBJECT)
                )
                self.assertEqual(len(publishers), 1, publishers)
                self.assertTrue(publishers[0].startswith(LOG_COLLECTOR + ","), publishers)

    def test_the_identities_that_lost_it_keep_their_other_log_subjects(self):
        # The deny is narrow: these identities still publish the logs they did.
        users = {user["user"].split(",")[0]: user for user in render_static_users()}
        for name, subject in (
            ("CN=serviceradar-core", "logs.internal.audit"),
            ("CN=serviceradar-agent", "logs.syslog"),
            ("CN=serviceradar-tools", "logs.syslog"),
            (LOG_COLLECTOR, "logs.syslog"),
        ):
            with self.subTest(user=name, subject=subject):
                self.assertTrue(may_publish(users[name], subject))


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
CORE = chart_subject("serviceradar-core")
WEB_NG = chart_subject("serviceradar-web-ng")
JOBS_STREAM = "CAMERA_MEDIA_JOBS"
LIVE_CONSUMER = "camera_visual_index_worker_v1_live"
BACKFILL_CONSUMER = "camera_visual_index_worker_v1_backfill"
LIVE_JOBS = "media.jobs.visual_index.v1"
BACKFILL_JOBS = "media.jobs.visual_index.backfill.v1"
# Text-embedding requests (the Vantage provider) on the embedder's id and version.
TEXT_EMBED_REQUEST = "media.rpc.visual_text_embed.v1.siglip-b16-384.2026.1"
# The worker's own inboxes (SERVICERADAR_MEDIA_WORKER_NATS_INBOX_PREFIX), and an
# inbox of the kind EventWriter pulls telemetry into.
WORKER_INBOX = "_INBOX.media-worker.Zk3x9.1"
OTHER_INBOX = "_INBOX.Qa71c.4"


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


VANTAGE = chart_subject("serviceradar-vantage")


class VantagePermissionsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.disabled = index_users_by_subject(render_static_users())
        cls.vantage_enabled = index_users_by_subject(render_static_users({"vantage.enabled": True}))

    def test_web_ng_may_call_vantage_rpc_and_receive_inbox_replies(self):
        web = self.disabled[WEB_NG]
        for subject in (
            "vantage.rpc.capabilities.v1",
            "vantage.rpc.semantic_search.v1",
            "vantage.rpc.frame_overlay.v1",
        ):
            with self.subTest(subject=subject):
                self.assertTrue(may_publish(web, subject))
        self.assertTrue(may(web, "subscribe", OTHER_INBOX))

    def test_vantage_user_is_enabled_by_the_vantage_flag(self):
        publish = (
            OTHER_INBOX,
            TEXT_EMBED_REQUEST,
            LIVE_JOBS,
            BACKFILL_JOBS,
            "events.vantage.pos.sale",
            "events.vantage.pos.refund",
            "$JS.API.STREAM.INFO.CAMERA_MEDIA_RESULTS",
            "$JS.ACK.CAMERA_MEDIA_RESULTS.vantage_projector.1.1.1.1700000000000000000.0",
        )
        subscribe = (
            "vantage.rpc.capabilities.v1",
            "vantage.rpc.semantic_search.v1",
            "vantage.rpc.frame_overlay.v1",
            "media.results.visual_index.v1",
            "$JS.API.INFO",
            "$JS.ACK.CAMERA_MEDIA_RESULTS.vantage_projector.1.1.1.1700000000000000000.0",
            OTHER_INBOX,
        )
        for rendering, users, expected in (
            ("disabled", self.disabled, False),
            ("vantage.enabled", self.vantage_enabled, True),
        ):
            vantage = users[VANTAGE]
            for subject in publish:
                with self.subTest(rendering=rendering, publish=subject):
                    self.assertEqual(may_publish(vantage, subject), expected)
            for subject in subscribe:
                with self.subTest(rendering=rendering, subscribe=subject):
                    self.assertEqual(may(vantage, "subscribe", subject), expected)

        # Even when enabled, vantage cannot reach $SYS.> or logs.normalized.>
        vantage_on = self.vantage_enabled[VANTAGE]
        self.assertFalse(may_publish(vantage_on, "$SYS.REQ.SERVER.PING"))
        self.assertFalse(may_publish(vantage_on, NORMALIZED_SUBJECT))
        # Point-of-sale events are its own; every other event has another producer.
        self.assertFalse(may_publish(vantage_on, "events.synthetic"))
        self.assertFalse(may_publish(vantage_on, "events.internal.synthetic"))
        self.assertFalse(may(vantage_on, "subscribe", "$SYS.REQ.SERVER.PING"))


# What reading the add-on record streams, or sending a return, takes: every way
# the JetStream API reads a stream's messages, and a return publish. The
# synthetic consumer name stands for any name an identity might choose.
def addon_stream_reads(stream: str, subject: str) -> tuple[str, ...]:
    return (
        f"$JS.API.CONSUMER.CREATE.{stream}.reader.{subject}",
        f"$JS.API.CONSUMER.CREATE.{stream}",
        f"$JS.API.CONSUMER.CREATE.{stream}.reader",
        f"$JS.API.CONSUMER.DURABLE.CREATE.{stream}.reader",
        f"$JS.API.CONSUMER.MSG.NEXT.{stream}.reader",
        f"$JS.API.CONSUMER.DELETE.{stream}.reader",
        f"$JS.API.CONSUMER.INFO.{stream}.reader",
        f"$JS.API.CONSUMER.PEER.REMOVE.{stream}.reader",
        f"$JS.API.CONSUMER.PEER.EVACUATE.{stream}.reader",
        f"$JS.API.DIRECT.GET.{stream}",
        f"$JS.API.DIRECT.GET.{stream}.{subject}",
        f"$JS.API.STREAM.MSG.GET.{stream}",
        f"$JS.API.STREAM.PURGE.{stream}",
        f"$JS.API.STREAM.DELETE.{stream}",
        f"$JS.ACK.{stream}.reader.1.7.7.1700000000000000000.0",
        # The domain- and account-qualified acknowledgement format.
        f"$JS.ACK.hub.ACCHASH.{stream}.reader.1.7.7.1700000000000000000.0.Rn4x2",
    )


ADDON_STREAM_ACCESS = (
    addon_stream_reads("ADDON_RECORDS", "addons.records.ref-addon.v1")
    + addon_stream_reads("ADDON_RETURNS", "addons.returns.ref-addon.v1")
    + ("addons.returns.ref-addon.v1",)
)


class AddonRecordStreamsTest(unittest.TestCase):
    """Check the default add-on stream guard for built-in static users.

    Core, the operator tools pod and the legacy organization-wide certificate
    retain their existing grants. See docs/docs/data-pipeline.md for the access rules.
    """

    def test_no_identity_but_core_reads_the_streams_or_sends_a_return(self):
        for rendering, values in RENDERINGS.items():
            users = render_static_users(values)
            for user in users:
                name = user["user"].split(",")[0]
                if name == "CN=serviceradar-core" or (name, "publish") in OPEN:
                    continue
                for subject in ADDON_STREAM_ACCESS:
                    with self.subTest(rendering=rendering, user=name, publish=subject):
                        self.assertFalse(may_publish(user, subject))

    def test_core_keeps_the_streams_and_the_others_keep_their_own(self):
        users = index_users_by_subject(render_static_users())
        core = users[CORE]
        for subject in (
            "$JS.API.STREAM.CREATE.ADDON_RECORDS",
            "$JS.API.CONSUMER.CREATE.ADDON_RETURNS.router.addons.returns.ref-addon.v1",
            "$JS.ACK.ADDON_RETURNS.router.1.7.7.1700000000000000000.0",
        ):
            with self.subTest(publish=subject):
                self.assertTrue(may_publish(core, subject))
        # The guard names the two streams only.
        self.assertTrue(may_publish(users[WEB_NG], "$JS.API.STREAM.INFO.NOTIFICATIONS"))


class HorizonTopologyPermissionsTest(unittest.TestCase):
    def test_core_may_publish_and_subscribe_horizon_topology_subjects(self):
        users = index_users_by_subject(render_static_users())
        core = users[CORE]
        subjects = (
            "serviceradar.horizon.topology.snapshot",
            "serviceradar.horizon.outages.saas",
            "serviceradar.horizon.bgp.route_flap",
        )
        for subject in subjects:
            with self.subTest(direction="publish", subject=subject):
                self.assertTrue(may_publish(core, subject))
            with self.subTest(direction="subscribe", subject=subject):
                self.assertTrue(may(core, "subscribe", subject))

        for identity in (
            chart_subject("serviceradar-agent"),
            chart_subject("serviceradar-agent-gateway"),
            WEB_NG,
        ):
            for subject in subjects:
                with self.subTest(identity=identity, subject=subject):
                    self.assertFalse(may_publish(users[identity], subject))


class TrapdPermissionsTest(unittest.TestCase):
    def test_trapd_is_scoped_to_its_partition_metrics_and_mib_operator_buckets(self):
        users = index_users_by_subject(render_static_users({"partitionId": "site01"}))
        trapd = users[chart_subject("serviceradar-trapd")]
        for subject in (
            "logs.snmp",
            "traps.snmp.v1.site01.b001",
            "metrics.trapd.trapd-0",
            "$JS.API.STREAM.INFO.events",
            "$JS.API.STREAM.CREATE.events",
            "$JS.API.STREAM.INFO.KV_serviceradar-snmp-mibs",
            "$JS.API.DIRECT.GET.KV_serviceradar-snmp-mibs.operator",
            "$JS.API.STREAM.INFO.OBJ_serviceradar-snmp-mibs-operator",
            "$JS.API.STREAM.MSG.GET.OBJ_serviceradar-snmp-mibs-operator",
            "$JS.FC.OBJ_serviceradar-snmp-mibs-operator.abc",
        ):
            with self.subTest(publish=subject):
                self.assertTrue(may_publish(trapd, subject))

        self.assertTrue(may(trapd, "subscribe", "_INBOX.reply"))
        self.assertFalse(may(trapd, "subscribe", "$JS.API.INFO"))

        for denied in (
            "traps.snmp.v1.other.b001",
            "traps.snmp.v1.default.b001",
            "$JS.API.STREAM.DELETE.events",
            "$JS.API.CONSUMER.CREATE.events.evil",
            "logs.normalized.syslog",
            "$JS.API.INFO",
        ):
            with self.subTest(denied=denied):
                self.assertFalse(may_publish(trapd, denied))

    def test_wildcard_identities_are_denied_traps_snmp_v1(self):
        users = render_static_users({"partitionId": "site01"})
        for user in users:
            name = user["user"].split(",")[0]
            if name in ("CN=serviceradar-tools", "O=ServiceRadar"):
                with self.subTest(user=name):
                    self.assertFalse(may_publish(user, "traps.snmp.v1.site01.b001"))
                    self.assertFalse(may_publish(user, "traps.snmp.v1.default.b001"))
                    self.assertTrue(may_publish(user, "logs.snmp"))


if __name__ == "__main__":
    unittest.main()
