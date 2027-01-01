#!/usr/bin/env python3
"""What each built-in NATS identity may publish and subscribe.

The oracle is NATS subject matching applied to each user's allow and deny
lists, with the broker's rule that an empty allow list means every subject.

The Rust telemetry writer stores a batch from logs.normalized.> without running Zen rules, so
the broker has to refuse that subject to every identity but the log collector.
An identity whose feature is off must be refused everything.
"""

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
    "gnmi collector enabled": {"gnmiCollector.enabled": True},
    "anomaly scorer disabled": {"anomalyScorer.enabled": False},
    "vantage enabled": {"vantage.enabled": True},
}


def render_static_users_configmap(values=None):
    """The static-users ConfigMap's data, which core and the broker read.

    Defaults to legacy_static so these suites keep exercising the static ACL
    entries for every collector identity; pass collectors.enrollment.mode
    explicitly to render enrolled mode.
    """
    effective = dict(values or {})
    effective.setdefault("collectors.enrollment.mode", "legacy_static")
    config_map = render_document(
        "templates/nats.yaml", effective, namespace="nats-test",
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
    chart_subject("serviceradar-gnmi-collector"),
    chart_subject("serviceradar-k8s-inventory"),
    chart_subject("serviceradar-media-worker"),
    chart_subject("serviceradar-vantage"),
)


CORE = chart_subject("serviceradar-core")
LIVE_JOBS = "media.jobs.visual_index.v1"
BACKFILL_JOBS = "media.jobs.visual_index.backfill.v1"
TEXT_EMBED_REQUEST = "media.rpc.visual_text_embed.v1.siglip-b16-384.2026.1"
OTHER_INBOX = "_INBOX.Qa71c.4"
VANTAGE = chart_subject("serviceradar-vantage")
WEB_NG = chart_subject("serviceradar-web-ng")
