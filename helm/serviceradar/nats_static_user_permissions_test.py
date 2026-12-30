#!/usr/bin/env python3
"""NATS grants for the components in the chart."""

import unittest
import yaml

from nats_acl import (
    BACKFILL_JOBS,
    CORE,
    LIVE_JOBS,
    TEXT_EMBED_REQUEST,
    DISABLED_BY_DEFAULT,
    LOG_COLLECTOR,
    NORMALIZED_SUBJECT,
    OPEN,
    OTHER_INBOX,
    RENDERINGS,
    UNLISTED_SUBJECT,
    VANTAGE,
    WEB_NG,
    chart_subject,
    index_users_by_subject,
    may,
    may_publish,
    render_static_users,
    render_static_users_configmap,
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
            "falcosidekick", "trivy-sidecar", "k8s-inventory",
            "telemetry-writer", "anomaly-scorer",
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
        for op in ("INFO", "CREATE", "UPDATE"):
            self.assertTrue(may_publish(bmp, f"$JS.API.STREAM.{op}.ARANCINI_CAUSAL"))
            self.assertFalse(may_publish(bmp, f"$JS.API.STREAM.{op}.events"))
        self.assertTrue(may_publish(bmp, "arancini.updates.router.example"))
        self.assertFalse(may_publish(bmp, "arancini.other.router"))
        self.assertFalse(may_publish(bmp, "$JS.API.STREAM.DELETE.ARANCINI_CAUSAL"))
        self.assertFalse(may_publish(bmp, "logs.normalized.syslog"))
        self.assertFalse(may_publish(bmp, "traps.snmp.v1.default.b001"))


class GnmiCollectorPermissionsTest(unittest.TestCase):
    def test_collector_permissions_follow_enabled_flag_and_pool_scope(self):
        identity = chart_subject("serviceradar-gnmi-collector")
        disabled_data = render_static_users_configmap({"gnmiCollector.enabled": False})
        self.assertNotIn(identity, yaml.safe_load(disabled_data["chart-identities.yaml"]))

        default_data = render_static_users_configmap({"gnmiCollector.enabled": True})
        default_gnmi = index_users_by_subject(yaml.safe_load(default_data["static-users.yaml"]))[identity]
        self.assertTrue(may_publish(default_gnmi, "$KV.gnmi_block_leases.pool.pool-core-01.block.000"))
        self.assertTrue(may(default_gnmi, "subscribe", "serviceradar.control.gnmi.probe.pool-core-01"))
        self.assertTrue(may(default_gnmi, "subscribe", "_INBOX.gnmi-collector.pool-core-01.req1"))

        enabled_data = render_static_users_configmap({
            "gnmiCollector.enabled": True,
            "gnmiCollector.poolId": "pool-a",
        })
        self.assertEqual(yaml.safe_load(enabled_data["chart-identities.yaml"]).count(identity), 1)
        users = index_users_by_subject(yaml.safe_load(enabled_data["static-users.yaml"]))
        gnmi = users[identity]

        for subject in (
            "metrics.v1.b022.gnmi.p.c.d",
            "events.ocsf.gnmi.v1",
            "serviceradar.control.gnmi.credentials.redeem",
            "serviceradar.control.gnmi.probe_replies.pool-a.tok1",
            "$KV.gnmi_block_leases.pool.pool-a.block.000",
            "$KV.gnmi_block_leases.pool.pool-a.presence.deadbeef",
            "$JS.API.STREAM.INFO.KV_gnmi_block_leases",
            "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-a.block.000",
            "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-a.presence.deadbeef",
            "$JS.API.STREAM.INFO.KV_serviceradar-gnmi-desired",
            "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.$KV.serviceradar-gnmi-desired.pool.pool-a.target.r1",
            "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired",
            "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired.ephemeral",
            "$JS.API.CONSUMER.DELETE.KV_serviceradar-gnmi-desired.ephemeral",
            "$JS.FC.KV_serviceradar-gnmi-desired.ephemeral",
        ):
            with self.subTest(publish=subject):
                self.assertTrue(may_publish(gnmi, subject))

        for denied in (
            "_INBOX.reply",
            "_INBOX.gnmi-collector.pool-a.tok1",
            "serviceradar.control.gnmi.probe_replies.pool-b.tok1",
            "$KV.gnmi_block_leases.pool.pool-b.block.000",
            "$KV.gnmi_block_leases.pool.pool-b.presence.deadbeef",
            "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-b.block.000",
            "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-b.presence.deadbeef",
            "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.$KV.serviceradar-gnmi-desired.pool.pool-b.target.r1",
            "$JS.API.STREAM.MSG.GET.KV_gnmi_block_leases",
            "$JS.API.STREAM.MSG.GET.KV_serviceradar-gnmi-desired",
            "$KV.serviceradar-gnmi-desired.pool.pool-a.target.r1",
            "logs.normalized.syslog",
            "$JS.API.STREAM.CREATE.metrics",
            "$JS.API.STREAM.UPDATE.KV_gnmi_block_leases",
            "$JS.API.STREAM.DELETE.KV_serviceradar-gnmi-desired",
            "$JS.API.STREAM.PURGE.KV_gnmi_block_leases",
            "$SYS.REQ.SERVER.PING",
        ):
            with self.subTest(denied_publish=denied):
                self.assertFalse(may_publish(gnmi, denied))

        self.assertTrue(may(gnmi, "subscribe", "serviceradar.control.gnmi.probe.pool-a"))
        self.assertTrue(may(gnmi, "subscribe", "_INBOX.gnmi-collector.pool-a.req1"))
        for denied_sub in (
            "serviceradar.control.gnmi.probe.pool-b",
            "_INBOX.reply",
            "_INBOX.gnmi-collector.pool-b.req1",
            "$SYS.REQ.SERVER.PING",
        ):
            with self.subTest(denied_subscribe=denied_sub):
                self.assertFalse(may(gnmi, "subscribe", denied_sub))

        core = users[CORE]
        web_ng = users[WEB_NG]
        self.assertTrue(may(core, "subscribe", "serviceradar.control.gnmi.credentials.redeem"))
        self.assertTrue(may_publish(core, "_INBOX.gnmi-collector.pool-a.req1"))
        for platform_user in (core, web_ng):
            self.assertTrue(may_publish(platform_user, "$KV.serviceradar-gnmi-desired.pool.pool-a.target.r1"))
            self.assertTrue(may_publish(platform_user, "serviceradar.control.gnmi.probe.pool-a"))
            self.assertTrue(may(platform_user, "subscribe", "serviceradar.control.gnmi.probe_replies.pool-a.tok1"))
        self.assertFalse(may(web_ng, "subscribe", "serviceradar.control.gnmi.credentials.redeem"))

        for other in (
            chart_subject("serviceradar-agent-gateway"),
            chart_subject("serviceradar-agent"),
            chart_subject("serviceradar-datasvc"),
            chart_subject("serviceradar-log-collector"),
            chart_subject("serviceradar-telemetry-writer"),
            WEB_NG,
        ):
            with self.subTest(other=other):
                self.assertFalse(may(users[other], "subscribe", "serviceradar.control.gnmi.credentials.redeem"))
                self.assertFalse(may(users[other], "subscribe", "_INBOX.gnmi-collector.pool-a.req1"))
        self.assertFalse(may(core, "subscribe", "_INBOX.gnmi-collector.pool-a.req1"))


class AnomalyScorerPermissionsTest(unittest.TestCase):
    def test_scorer_permissions_follow_enabled_flag_and_least_privilege(self):
        identity = chart_subject("serviceradar-anomaly-scorer")
        disabled_data = render_static_users_configmap({"anomalyScorer.enabled": False})
        self.assertNotIn(identity, yaml.safe_load(disabled_data["chart-identities.yaml"]))

        enabled_data = render_static_users_configmap({"anomalyScorer.enabled": True})
        self.assertEqual(yaml.safe_load(enabled_data["chart-identities.yaml"]).count(identity), 1)
        scorer = index_users_by_subject(yaml.safe_load(enabled_data["static-users.yaml"]))[identity]

        for subject in (
            "signals.analytics.predictions.v1.b000.edge.abc123",
            "signals.analytics.predictions.v1.b127.edge.xyz789",
            "$KV.anomaly_scorer_leases.block.000",
            "$KV.anomaly_scorer_leases.presence.deadbeef",
            "$JS.API.STREAM.INFO.KV_anomaly_scorer_leases",
            "$JS.API.STREAM.MSG.GET.KV_anomaly_scorer_leases",
            "$JS.API.DIRECT.GET.KV_anomaly_scorer_leases.$KV.anomaly_scorer_leases.block.000",
            "$JS.API.STREAM.INFO.KV_SERVICERADAR_WRITER_SNAPSHOTS",
            "$JS.API.STREAM.MSG.GET.KV_SERVICERADAR_WRITER_SNAPSHOTS",
            "$JS.API.DIRECT.GET.KV_SERVICERADAR_WRITER_SNAPSHOTS.$KV.SERVICERADAR_WRITER_SNAPSHOTS.anomaly_config",
            "$JS.API.CONSUMER.CREATE.KV_SERVICERADAR_WRITER_SNAPSHOTS",
            "$JS.API.CONSUMER.CREATE.KV_SERVICERADAR_WRITER_SNAPSHOTS.ephemeral",
            "$JS.API.CONSUMER.DELETE.KV_SERVICERADAR_WRITER_SNAPSHOTS.ephemeral",
            "$JS.FC.KV_SERVICERADAR_WRITER_SNAPSHOTS.ephemeral",
            "$JS.API.STREAM.INFO.OBJ_SERVICERADAR_WRITER_PAYLOADS",
            "$JS.API.STREAM.MSG.GET.OBJ_SERVICERADAR_WRITER_PAYLOADS",
            "$JS.API.DIRECT.GET.OBJ_SERVICERADAR_WRITER_PAYLOADS.$O.SERVICERADAR_WRITER_PAYLOADS.M.key",
            "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS",
            "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS.ephemeral",
            "$JS.API.CONSUMER.DELETE.OBJ_SERVICERADAR_WRITER_PAYLOADS.ephemeral",
            "$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.ephemeral",
            "$JS.API.STREAM.INFO.metrics",
            "$JS.API.CONSUMER.INFO.metrics.serviceradar-anomaly-scorer-gnmi-b000",
            "$JS.API.CONSUMER.MSG.NEXT.metrics.serviceradar-anomaly-scorer-gnmi-b000",
            "$JS.ACK.metrics.serviceradar-anomaly-scorer-gnmi-b000.1.5.5.0.0",
            "$JS.ACK.hub.ACCHASH.metrics.serviceradar-anomaly-scorer-gnmi-b000.1.5.5.0.0.tok",
        ):
            with self.subTest(publish=subject):
                self.assertTrue(may_publish(scorer, subject))

        for denied in (
            "$KV.SERVICERADAR_WRITER_SNAPSHOTS.anomaly_config",
            "$O.SERVICERADAR_WRITER_PAYLOADS.C.example",
            "$O.SERVICERADAR_WRITER_PAYLOADS.M.example",
            "$KV.gnmi_block_leases.pool.pool-a.block.000",
            "$KV.telemetry_block_leases.block.000",
            "signals.analytics.inventory.device",
            "events.internal.audit",
            "logs.normalized.syslog",
            "$JS.API.STREAM.INFO.events",
            "$JS.API.CONSUMER.MSG.NEXT.events.example",
            "$JS.API.CONSUMER.DURABLE.CREATE.metrics.serviceradar-anomaly-scorer-gnmi-b000",
            "$JS.API.CONSUMER.DELETE.metrics.serviceradar-anomaly-scorer-gnmi-b000",
            "$JS.API.STREAM.CREATE.metrics",
            "$JS.API.STREAM.UPDATE.KV_anomaly_scorer_leases",
            "$JS.API.STREAM.DELETE.KV_anomaly_scorer_leases",
            "$JS.API.STREAM.PURGE.metrics",
            "$SYS.REQ.SERVER.PING",
        ):
            with self.subTest(denied_publish=denied):
                self.assertFalse(may_publish(scorer, denied))

        self.assertTrue(may(scorer, "subscribe", "_INBOX.reply"))
        for denied_sub in ("metrics.v1.b000.gnmi.p.c.d", "events.internal.audit", "$SYS.REQ.SERVER.PING"):
            with self.subTest(denied_subscribe=denied_sub):
                self.assertFalse(may(scorer, "subscribe", denied_sub))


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

    def test_log_collector_cannot_publish_untyped_syslog_or_other_normalized_sources(self):
        users = render_static_users()
        collector = next(user for user in users if user["user"].startswith(LOG_COLLECTOR + ","))
        for subject in ("logs.syslog", "logs.normalized.other", "logs.snmp", "traps.snmp.v1.default.b001"):
            self.assertFalse(may_publish(collector, subject), subject)

    def test_the_identities_that_lost_it_keep_their_other_log_subjects(self):
        # The deny is narrow: these identities still publish the logs they did.
        users = {user["user"].split(",")[0]: user for user in render_static_users()}
        for name, subject in (
            ("CN=serviceradar-core", "logs.internal.audit"),
            ("CN=serviceradar-agent", "logs.internal.agent"),
            ("CN=serviceradar-tools", "logs.internal.tools"),

        ):
            with self.subTest(user=name, subject=subject):
                self.assertTrue(may_publish(users[name], subject))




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
            VANTAGE,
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
            "traps.snmp.v1.site01.b001",
            "metrics.trapd.trapd-0",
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
            "logs.snmp",
            "$JS.API.STREAM.INFO.events",
            "$JS.API.STREAM.CREATE.events",
            "$JS.API.STREAM.UPDATE.events",
            "$JS.API.STREAM.CREATE.SNMP_TRAPS",
            "traps.snmp.v1.other.b001",
            "traps.snmp.v1.default.b001",
            "$JS.API.STREAM.DELETE.events",
            "$JS.API.CONSUMER.CREATE.events.evil",
            "logs.normalized.syslog",
            "$JS.API.INFO",
        ):
            with self.subTest(denied=denied):
                self.assertFalse(may_publish(trapd, denied))

    def test_grant_matches_the_encoded_partition_including_reserved_bytes(self):
        users = index_users_by_subject(render_static_users({"partitionId": "site.a_2"}))
        trapd = users[chart_subject("serviceradar-trapd")]
        self.assertTrue(may_publish(trapd, "traps.snmp.v1.site_2ea_5f2.b007"))
        self.assertFalse(may_publish(trapd, "traps.snmp.v1.site.a_2.b007"))

    def test_wildcard_identities_are_denied_traps_snmp_v1(self):
        users = render_static_users({"partitionId": "site01"})
        for user in users:
            name = user["user"].split(",")[0]
            if name in ("CN=serviceradar-tools", "O=ServiceRadar"):
                with self.subTest(user=name):
                    self.assertFalse(may_publish(user, "traps.snmp.v1.site01.b001"))
                    self.assertFalse(may_publish(user, "traps.snmp.v1.default.b001"))


if __name__ == "__main__":
    unittest.main()
