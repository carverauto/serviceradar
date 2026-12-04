#!/usr/bin/env python3
"""Contract tests for the Erlang distribution TLS pre-upgrade hook."""

from pathlib import Path
import json
import os
import stat
import subprocess
import tempfile
import unittest

from chart_render import render_document, render_release

RELEASE = "serviceradar"
NAMESPACE = "sr-dist-tls-test"

CORE = "serviceradar-core"
WEB = "serviceradar-web-ng"
GATEWAY = "serviceradar-agent-gateway"

CORE_DEPENDENT_PRE_UPGRADE_JOBS = ("serviceradar-flow-collector-bootstrap",)

KUBECTL_STUB = r'''#!/usr/bin/env python3
import json
import os
import sys

state_path = os.environ["HOOK_TEST_STATE"]
with open(state_path, encoding="utf-8") as handle:
    state = json.load(handle)

args = []
output = ""
selector = ""
ignore_not_found = False
current_replicas = None
target_replicas = None
i = 1
while i < len(sys.argv):
    arg = sys.argv[i]
    if arg in ("-n", "--namespace", "--request-timeout", "--kubeconfig"):
        i += 2
    elif arg.startswith(("--namespace=", "--request-timeout=", "--kubeconfig=")):
        i += 1
    elif arg == "-o":
        output = sys.argv[i + 1]
        i += 2
    elif arg.startswith("-o="):
        output = arg.split("=", 1)[1]
        i += 1
    elif arg == "-l":
        selector = sys.argv[i + 1]
        i += 2
    elif arg == "--ignore-not-found":
        ignore_not_found = True
        i += 1
    elif arg.startswith("--current-replicas="):
        current_replicas = int(arg.split("=", 1)[1])
        i += 1
    elif arg.startswith("--replicas="):
        target_replicas = int(arg.split("=", 1)[1])
        i += 1
    else:
        args.append(arg)
        i += 1

def apply_due_events():
    clock = state.get("clock", 0)
    polls = state.get("polls", 0) + 1
    state["polls"] = polls
    for event in state.get("events", []):
        if event.get("done"):
            continue
        if "at_poll" in event and polls < event["at_poll"]:
            continue
        if "at_time" in event and clock < event["at_time"]:
            continue
        kind = event["type"]
        if kind == "sync_deployment":
            dep = state["deployments"][event["name"]]
            dep["observed_generation"] = dep["generation"]
            dep["status_replicas"] = dep["replicas"]
        elif kind == "remove_pod":
            state["pods"] = [p for p in state["pods"] if p["name"] != event["name"]]
        elif kind == "set_replicas":
            dep = state["deployments"][event["name"]]
            dep["replicas"] = event["replicas"]
            dep["generation"] += 1
        event["done"] = True

def save():
    with open(state_path, "w", encoding="utf-8") as handle:
        json.dump(state, handle)

cmd = args[0]
if cmd == "get" and args[1] == "deployment":
    name = args[2]
    if state.get("waiting"):
        apply_due_events()
        save()
    dep = state["deployments"].get(name)
    if dep is None:
        sys.exit(0 if ignore_not_found else 1)
    if ignore_not_found:
        fields = [
            str(dep["replicas"]),
            dep["release"],
            dep["namespace"],
            str(dep["generation"]),
            str(dep["observed_generation"]),
            "" if dep["status_replicas"] == 0 else str(dep["status_replicas"]),
            "" if dep.get("grace") is None else str(dep["grace"]),
            *dep["transport"],
            "end",
        ]
        sys.stdout.write("|".join(fields))
    elif output == "jsonpath={.spec.replicas}":
        sys.stdout.write(str(dep["replicas"]))
    else:
        fields = [
            str(dep["replicas"]),
            str(dep["generation"]),
            str(dep["observed_generation"]),
            "" if dep["status_replicas"] == 0 else str(dep["status_replicas"]),
            "end",
        ]
        sys.stdout.write("|".join(fields))
    sys.exit(0)

if cmd == "get" and args[1] == "pods":
    if state.get("waiting"):
        apply_due_events()
        save()
    pods = state.get("pods", [])
    if selector.startswith("app="):
        app = selector.split("=", 1)[1]
        pods = [p for p in pods if p["app"] == app]
    if output == "name":
        for p in pods:
            sys.stdout.write(f"pod/{p['name']}\n")
    else:
        for p in pods:
            fields = [p["name"], str(p.get("grace", 30)), *p["transport"], "end"]
            sys.stdout.write("|".join(fields) + "\n")
    sys.exit(0)

if cmd == "scale":
    name = args[1].split("/", 1)[1]
    dep = state["deployments"][name]
    fault = state.get("scale_faults", {}).pop(name, None) if target_replicas == 0 else None
    if fault == "concurrent_stop_before_scale":
        dep["replicas"] = 0
        dep["generation"] += 1
        dep["observed_generation"] = dep["generation"]
        dep["status_replicas"] = 0
        save()
    if current_replicas is not None and dep["replicas"] != current_replicas:
        sys.stderr.write(f"error: Expected replicas to be {current_replicas}, was {dep['replicas']}\n")
        sys.exit(1)
    if fault == "timeout_after_apply":
        dep["replicas"] = target_replicas
        dep["generation"] += 1
        save()
        sys.stderr.write("context deadline exceeded\n")
        sys.exit(1)
    dep["replicas"] = target_replicas
    dep["generation"] += 1
    if target_replicas == 0:
        state["waiting"] = True
        if not state.get("delay_sync"):
            dep["observed_generation"] = dep["generation"]
            dep["status_replicas"] = 0
        if state.get("remove_pods_on_zero", True):
            state["pods"] = [p for p in state["pods"] if p["app"] != name]
    else:
        dep["observed_generation"] = dep["generation"]
        dep["status_replicas"] = target_replicas
    save()
    sys.exit(0)

sys.exit(2)
'''

DATE_STUB = r'''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["HOOK_TEST_STATE"], encoding="utf-8") as handle:
    sys.stdout.write(f"{json.load(handle).get('clock', 0)}\n")
'''

SLEEP_STUB = r'''#!/usr/bin/env python3
import json, os, sys
step = int(sys.argv[1]) if len(sys.argv) > 1 else 1
path = os.environ["HOOK_TEST_STATE"]
with open(path, encoding="utf-8") as handle:
    state = json.load(handle)
state["clock"] = state.get("clock", 0) + step
with open(path, "w", encoding="utf-8") as handle:
    json.dump(state, handle)
'''

PLAINTEXT = ["", "", "", "", "", "", "", ""]
CHART_TLS = ["true", "", "/etc/serviceradar/distribution/ssl_dist.conf", "", "", "", "", ""]
MANAGED_LITERAL = [
    "", "", "", "",
    "https://policy.example.invalid/.well-known/serviceradar/certificate-policy", "",
    "/etc/serviceradar/policy/key.pub", "",
]
MANAGED_VALUE_FROM = [
    "", "", "", "",
    "", "map[configMapKeyRef:map[key:url name:policy-env optional:true]]",
    "", "map[configMapKeyRef:map[key:key-file name:policy-env optional:true]]",
]


def _dep(transport, *, replicas=1, grace=None):
    return {
        "replicas": replicas,
        "release": RELEASE,
        "namespace": NAMESPACE,
        "generation": 2,
        "observed_generation": 2,
        "status_replicas": replicas,
        "grace": grace,
        "transport": list(transport),
    }


def _pod(name, app, transport, *, grace=30):
    return {"name": name, "app": app, "grace": grace, "transport": list(transport)}


class DistributionTlsUpgradeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.default_job = render_document(
            "templates/distribution-tls-upgrade.yaml",
            {},
            namespace=NAMESPACE,
            kind="Job",
            name="serviceradar-distribution-tls-upgrade",
            upgrade=True,
        )

    def _run_hook(self, state, *, overrides=None):
        job = (
            self.default_job
            if overrides is None
            else render_document(
                "templates/distribution-tls-upgrade.yaml",
                overrides,
                namespace=NAMESPACE,
                kind="Job",
                name="serviceradar-distribution-tls-upgrade",
                upgrade=True,
            )
        )
        container = job["spec"]["template"]["spec"]["containers"][0]
        script = container["args"][0]
        env_vars = {item["name"]: str(item["value"]) for item in container["env"]}

        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            tmp_path = Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            for tool, content in (("kubectl", KUBECTL_STUB), ("date", DATE_STUB), ("sleep", SLEEP_STUB)):
                path = bin_dir / tool
                path.write_text(content, encoding="utf-8")
                path.chmod(path.stat().st_mode | stat.S_IEXEC)

            state_path = tmp_path / "state.json"
            state_copy = dict(state)
            state_copy.setdefault("clock", 1000)
            state_path.write_text(json.dumps(state_copy), encoding="utf-8")

            env = {
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOOK_TEST_STATE": str(state_path),
                **env_vars,
            }
            proc = subprocess.run(["/bin/sh", "-ec", script], env=env, capture_output=True, text=True, timeout=30)
            return proc, json.loads(state_path.read_text(encoding="utf-8"))

    def test_cutover_job_orders_after_core_dependent_pre_upgrade_jobs(self):
        docs = render_release(
            {
                "flowCollector.enabled": True,
                "analytics.starrocks.enabled": True,
                "analytics.starrocks.catalog.fePasswordSecretName": "synthetic-sr-fe-password",
            },
            release=RELEASE,
            namespace=NAMESPACE,
            upgrade=True,
        )

        pre_upgrade_jobs = {}
        for doc in docs:
            if doc.get("kind") != "Job":
                continue
            annotations = (doc.get("metadata") or {}).get("annotations") or {}
            phases = {part.strip() for part in annotations.get("helm.sh/hook", "").split(",") if part.strip()}
            if "pre-upgrade" in phases:
                pre_upgrade_jobs[doc["metadata"]["name"]] = int(annotations.get("helm.sh/hook-weight", "0"))

        self.assertIn("serviceradar-distribution-tls-upgrade", pre_upgrade_jobs)
        cutover_weight = pre_upgrade_jobs["serviceradar-distribution-tls-upgrade"]
        for name in CORE_DEPENDENT_PRE_UPGRADE_JOBS:
            self.assertIn(name, pre_upgrade_jobs, f"expected Core-dependent pre-upgrade Job {name} to render")
            self.assertGreater(
                cutover_weight,
                pre_upgrade_jobs[name],
                f"cutover Job weight ({cutover_weight}) must exceed {name} weight ({pre_upgrade_jobs[name]})",
            )

    def test_lost_scale_response_restores_zeroed_deployment(self):
        state = {
            "deployments": {
                CORE: _dep(PLAINTEXT, replicas=2),
                WEB: _dep(PLAINTEXT, replicas=2),
                GATEWAY: _dep(PLAINTEXT, replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, PLAINTEXT),
                _pod("web-0", WEB, PLAINTEXT),
                _pod("gw-0", GATEWAY, PLAINTEXT),
            ],
            "scale_faults": {WEB: "timeout_after_apply"},
        }
        proc, final_state = self._run_hook(state)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(final_state["deployments"][CORE]["replicas"], 2)
        self.assertEqual(final_state["deployments"][WEB]["replicas"], 2)
        self.assertEqual(final_state["deployments"][GATEWAY]["replicas"], 1)

    def test_concurrent_stop_rejection_does_not_restart_stopped_deployment(self):
        state = {
            "deployments": {
                CORE: _dep(PLAINTEXT, replicas=2),
                WEB: _dep(PLAINTEXT, replicas=2),
                GATEWAY: _dep(PLAINTEXT, replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, PLAINTEXT),
                _pod("web-0", WEB, PLAINTEXT),
                _pod("gw-0", GATEWAY, PLAINTEXT),
            ],
            "scale_faults": {WEB: "concurrent_stop_before_scale"},
        }
        proc, final_state = self._run_hook(state)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(final_state["deployments"][CORE]["replicas"], 2)
        self.assertEqual(final_state["deployments"][WEB]["replicas"], 0)
        self.assertEqual(final_state["deployments"][GATEWAY]["replicas"], 1)

    def test_concurrent_scale_up_is_not_overwritten_on_recovery(self):
        state = {
            "deployments": {
                CORE: _dep(PLAINTEXT, replicas=2),
                WEB: _dep(PLAINTEXT, replicas=1),
                GATEWAY: _dep(PLAINTEXT, replicas=1),
            },
            "pods": [_pod("core-0", CORE, PLAINTEXT)],
            "remove_pods_on_zero": False,
            "events": [{"at_poll": 2, "type": "set_replicas", "name": CORE, "replicas": 4}],
        }
        proc, final_state = self._run_hook(state)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(final_state["deployments"][CORE]["replicas"], 4)
        self.assertEqual(final_state["deployments"][WEB]["replicas"], 1)
        self.assertEqual(final_state["deployments"][GATEWAY]["replicas"], 1)

    def test_plaintext_template_with_empty_pods_stops_and_waits_for_controller_sync(self):
        state = {
            "deployments": {
                CORE: _dep(CHART_TLS, replicas=1),
                WEB: _dep(PLAINTEXT, replicas=1),
                GATEWAY: _dep(CHART_TLS, replicas=1),
            },
            "pods": [],
            "delay_sync": True,
            "events": [
                {"at_poll": 4, "type": "sync_deployment", "name": CORE},
                {"at_poll": 4, "type": "sync_deployment", "name": WEB},
                {"at_poll": 4, "type": "sync_deployment", "name": GATEWAY},
            ],
        }
        proc, final_state = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertGreaterEqual(final_state["polls"], 4)
        for name in (CORE, WEB, GATEWAY):
            dep = final_state["deployments"][name]
            self.assertEqual(dep["replicas"], 0)
            self.assertEqual(dep["observed_generation"], dep["generation"])

    def test_unresolved_value_from_managed_policy_triggers_coordination(self):
        state = {
            "deployments": {
                CORE: _dep(CHART_TLS, replicas=1),
                WEB: _dep(MANAGED_VALUE_FROM, replicas=1),
                GATEWAY: _dep(CHART_TLS, replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, CHART_TLS),
                _pod("web-0", WEB, MANAGED_VALUE_FROM),
                _pod("gw-0", GATEWAY, CHART_TLS),
            ],
        }
        proc, final_state = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for name in (CORE, WEB, GATEWAY):
            self.assertEqual(final_state["deployments"][name]["replicas"], 0)

    def test_literal_managed_policy_skips_restart(self):
        state = {
            "deployments": {
                CORE: _dep(MANAGED_LITERAL, replicas=1),
                WEB: _dep(MANAGED_LITERAL, replicas=1),
                GATEWAY: _dep(MANAGED_LITERAL, replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, MANAGED_LITERAL),
                _pod("web-0", WEB, MANAGED_LITERAL),
                _pod("gw-0", GATEWAY, MANAGED_LITERAL),
            ],
        }
        proc, final_state = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for name in (CORE, WEB, GATEWAY):
            self.assertEqual(final_state["deployments"][name]["replicas"], 1)

    def test_delayed_shutdown_within_measured_grace_completes_handover(self):
        overrides = {
            "core.obanShutdownGracePeriodSeconds": 180,
            "core.terminationGracePeriodSeconds": 200,
        }
        state = {
            "clock": 1000,
            "deployments": {
                CORE: _dep(PLAINTEXT, replicas=1, grace=200),
                WEB: _dep(PLAINTEXT, replicas=1, grace=30),
                GATEWAY: _dep(PLAINTEXT, replicas=1, grace=30),
            },
            "pods": [
                _pod("core-0", CORE, PLAINTEXT, grace=200),
                _pod("web-0", WEB, PLAINTEXT, grace=30),
                _pod("gw-0", GATEWAY, PLAINTEXT, grace=30),
            ],
            "remove_pods_on_zero": False,
            "events": [
                {"at_time": 1002, "type": "remove_pod", "name": "web-0"},
                {"at_time": 1002, "type": "remove_pod", "name": "gw-0"},
                {"at_time": 1150, "type": "remove_pod", "name": "core-0"},
            ],
        }
        proc, final_state = self._run_hook(state, overrides=overrides)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertGreaterEqual(final_state["clock"], 1150)
        for name in (CORE, WEB, GATEWAY):
            self.assertEqual(final_state["deployments"][name]["replicas"], 0)

    def test_insufficient_job_budget_for_live_grace_fails_before_scaling(self):
        state = {
            "deployments": {
                CORE: _dep(PLAINTEXT, replicas=2, grace=300),
                WEB: _dep(PLAINTEXT, replicas=2, grace=30),
                GATEWAY: _dep(PLAINTEXT, replicas=1, grace=30),
            },
            "pods": [
                _pod("core-0", CORE, PLAINTEXT, grace=300),
                _pod("web-0", WEB, PLAINTEXT, grace=30),
                _pod("gw-0", GATEWAY, PLAINTEXT, grace=30),
            ],
        }
        proc, final_state = self._run_hook(state)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(final_state["deployments"][CORE]["replicas"], 2)
        self.assertEqual(final_state["deployments"][WEB]["replicas"], 2)
        self.assertEqual(final_state["deployments"][GATEWAY]["replicas"], 1)


if __name__ == "__main__":
    unittest.main()
