#!/usr/bin/env python3
"""Contract tests for the Erlang distribution TLS pre-upgrade hook.

Covers:
- Pre-upgrade hook ordering: every distribution-tls-upgrade hook resource runs
  strictly after Core-dependent and all other rendered pre-upgrade hooks.
- Rendered hook execution against a stateful fake kubectl:
  - In-cluster auth (no inline kubeconfig, explicit namespace and request timeout).
  - Lost scale response recovery without overwriting concurrent scales.
  - Plaintext Deployment templates with an empty Pod list still trigger cutover,
    and the handover barrier waits for controller observedGeneration and status.
  - Unresolved valueFrom managed policy references trigger coordination, while
    concrete literal managed policy or chart TLS skips the stop barrier.
  - Wait budget and Job activeDeadlineSeconds scale with terminating workload
    grace periods.
"""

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

CONTAINERS = {
    CORE: ("core-elx", "ENABLE_TLS_DIST"),
    WEB: ("web-ng", "CLUSTER_TLS_ENABLED"),
    GATEWAY: ("agent-gateway", "ENABLE_TLS_DIST"),
}

FAKE_KUBECTL = r'''#!/usr/bin/env python3
import json
import os
import re
import sys


def load_state():
    with open(os.environ["FAKE_KUBE_STATE"], encoding="utf-8") as handle:
        return json.load(handle)


def save_state(state):
    with open(os.environ["FAKE_KUBE_STATE"], "w", encoding="utf-8") as handle:
        json.dump(state, handle)


def log_call(argv):
    with open(os.environ["FAKE_KUBE_LOG"], "a", encoding="utf-8") as handle:
        handle.write(json.dumps(argv) + "\n")


def split_path(expr):
    parts = []
    buf = []
    in_brackets = False
    i = 0
    while i < len(expr):
        ch = expr[i]
        if ch == "\\" and i + 1 < len(expr):
            buf.append(expr[i + 1])
            i += 2
            continue
        if ch == "[":
            if buf:
                parts.append("".join(buf))
                buf = []
            in_brackets = True
            buf.append(ch)
        elif ch == "]" and in_brackets:
            buf.append(ch)
            parts.append("".join(buf))
            buf = []
            in_brackets = False
        elif ch == "." and not in_brackets:
            if buf:
                parts.append("".join(buf))
                buf = []
        else:
            buf.append(ch)
        i += 1
    if buf:
        parts.append("".join(buf))
    return parts


def eval_field(obj, expr):
    values = [obj]
    for token in split_path(expr.lstrip(".")):
        nxt = []
        if token == "[*]":
            for v in values:
                if isinstance(v, list):
                    nxt.extend(v)
        elif token.startswith("[?(@.") and token.endswith(")]"):
            m = re.match(r'\[\?\(@\.([A-Za-z0-9_.-]+)=="([^"]*)"\)\]', token)
            if not m:
                raise ValueError(f"unsupported filter: {token}")
            key, expected = m.group(1), m.group(2)
            for v in values:
                if isinstance(v, list):
                    for item in v:
                        if isinstance(item, dict) and item.get(key) == expected:
                            nxt.append(item)
        else:
            for v in values:
                if isinstance(v, dict) and token in v and v[token] is not None:
                    nxt.append(v[token])
        values = nxt
    formatted = []
    for v in values:
        if isinstance(v, dict):
            formatted.append("map[" + " ".join(f"{k}:{val}" for k, val in sorted(v.items())) + "]")
        elif isinstance(v, bool):
            formatted.append("true" if v else "false")
        else:
            formatted.append(str(v))
    return " ".join(formatted)


def eval_jsonpath_segment(obj, template):
    out = []
    pos = 0
    while pos < len(template):
        start = template.find("{", pos)
        if start == -1:
            out.append(template[pos:])
            break
        out.append(template[pos:start])
        end = template.find("}", start + 1)
        if end == -1:
            raise ValueError(f"unclosed brace in {template}")
        expr = template[start + 1:end]
        if (expr.startswith("'") and expr.endswith("'")) or (expr.startswith('"') and expr.endswith('"')):
            lit = expr[1:-1].replace("\\n", "\n")
            out.append(lit)
        else:
            out.append(eval_field(obj, expr))
        pos = end + 1
    return "".join(out)


def eval_jsonpath(obj, template):
    m = re.match(r"^\{range \.items\[\*\]\}(.*)\{end\}$", template)
    if m:
        body = m.group(1)
        return "".join(eval_jsonpath_segment(item, body) for item in obj.get("items", []))
    return eval_jsonpath_segment(obj, template)


def advance_on_poll(state):
    clock = state.get("clock", 0)
    polls = state.get("polls", 0) + 1
    state["polls"] = polls
    for event in state.get("events", []):
        if event.get("fired"):
            continue
        if "at_poll" in event and polls < event["at_poll"]:
            continue
        if "at_time" in event and clock < event["at_time"]:
            continue
        kind = event["type"]
        if kind == "sync_deployment":
            dep = state["deployments"][event["name"]]
            dep["status"]["observedGeneration"] = dep["metadata"]["generation"]
            dep["status"]["replicas"] = dep["spec"].get("replicas", 1)
        elif kind == "remove_pod":
            state["pods"] = [p for p in state["pods"] if p["metadata"]["name"] != event["name"]]
        elif kind == "set_replicas":
            dep = state["deployments"][event["name"]]
            dep["spec"]["replicas"] = event["replicas"]
            dep["metadata"]["generation"] = dep["metadata"].get("generation", 1) + 1
        event["fired"] = True


def main():
    raw_argv = sys.argv[1:]
    log_call(raw_argv)

    args = []
    namespace = None
    output = None
    selector = None
    ignore_not_found = False
    current_replicas = None
    target_replicas = None
    i = 0
    while i < len(raw_argv):
        arg = raw_argv[i]
        if arg in ("-n", "--namespace"):
            namespace = raw_argv[i + 1]
            i += 2
            continue
        if arg.startswith("--namespace="):
            namespace = arg.split("=", 1)[1]
            i += 1
            continue
        if arg.startswith("--request-timeout="):
            i += 1
            continue
        if arg == "--request-timeout":
            i += 2
            continue
        if arg == "-o":
            output = raw_argv[i + 1]
            i += 2
            continue
        if arg.startswith("-o="):
            output = arg.split("=", 1)[1]
            i += 1
            continue
        if arg == "-l":
            selector = raw_argv[i + 1]
            i += 2
            continue
        if arg == "--ignore-not-found":
            ignore_not_found = True
            i += 1
            continue
        if arg.startswith("--current-replicas="):
            current_replicas = int(arg.split("=", 1)[1])
            i += 1
            continue
        if arg.startswith("--replicas="):
            target_replicas = int(arg.split("=", 1)[1])
            i += 1
            continue
        if arg.startswith("--kubeconfig"):
            sys.stderr.write("unexpected --kubeconfig flag\n")
            sys.exit(2)
        args.append(arg)
        i += 1

    state = load_state()
    if state.get("expected_namespace") and namespace != state["expected_namespace"]:
        sys.stderr.write(f"wrong namespace: {namespace}\n")
        sys.exit(1)

    cmd = args[0]
    if cmd == "get" and args[1] == "deployment":
        name = args[2]
        if state.get("in_wait_phase"):
            advance_on_poll(state)
            save_state(state)
        dep = state["deployments"].get(name)
        if dep is None:
            if ignore_not_found:
                sys.exit(0)
            sys.stderr.write(f"deployments.apps {name} not found\n")
            sys.exit(1)
        if output and output.startswith("jsonpath="):
            sys.stdout.write(eval_jsonpath(dep, output[len("jsonpath="):]))
            sys.exit(0)
        sys.exit(0)

    if cmd == "get" and args[1] == "pods":
        if state.get("in_wait_phase"):
            advance_on_poll(state)
            save_state(state)
        pods = list(state.get("pods", []))
        if selector:
            if selector.startswith("app="):
                want = {selector.split("=", 1)[1]}
            else:
                m = re.match(r"app in \(([^)]+)\)", selector)
                want = {s.strip() for s in m.group(1).split(",")} if m else set()
            pods = [p for p in pods if p.get("metadata", {}).get("labels", {}).get("app") in want]
        if output == "name":
            for p in pods:
                sys.stdout.write(f"pod/{p['metadata']['name']}\n")
            sys.exit(0)
        if output and output.startswith("jsonpath="):
            sys.stdout.write(eval_jsonpath({"items": pods}, output[len("jsonpath="):]))
            sys.exit(0)
        sys.exit(0)

    if cmd == "scale":
        target = args[1]
        _, name = target.split("/", 1)
        dep = state["deployments"].get(name)
        if dep is None:
            sys.stderr.write(f"deployment {name} not found\n")
            sys.exit(1)
        cur = dep["spec"].get("replicas", 1)
        if current_replicas is not None and cur != current_replicas:
            sys.stderr.write(f"Expected replicas to be {current_replicas}, was {cur}\n")
            sys.exit(1)

        faults = state.get("scale_faults", {})
        fault = faults.pop(name, None) if target_replicas == 0 else None

        if fault == "timeout_after_apply":
            dep["spec"]["replicas"] = target_replicas
            dep["metadata"]["generation"] = dep["metadata"].get("generation", 1) + 1
            save_state(state)
            sys.stderr.write("context deadline exceeded\n")
            sys.exit(1)

        dep["spec"]["replicas"] = target_replicas
        dep["metadata"]["generation"] = dep["metadata"].get("generation", 1) + 1
        if target_replicas == 0:
            state["in_wait_phase"] = True
            if not state.get("delay_controller_sync"):
                dep["status"]["observedGeneration"] = dep["metadata"]["generation"]
                dep["status"]["replicas"] = 0
            if state.get("auto_remove_pods_on_scale_zero", True):
                state["pods"] = [
                    p for p in state["pods"]
                    if p.get("metadata", {}).get("labels", {}).get("app") != name
                ]
        else:
            dep["status"]["observedGeneration"] = dep["metadata"]["generation"]
            dep["status"]["replicas"] = target_replicas

        save_state(state)
        sys.exit(0)

    sys.stderr.write(f"unsupported kubectl command: {raw_argv}\n")
    sys.exit(2)


if __name__ == "__main__":
    main()
'''

FAKE_DATE = r'''#!/usr/bin/env python3
import json
import os
import sys

with open(os.environ["FAKE_KUBE_STATE"], encoding="utf-8") as handle:
    state = json.load(handle)
sys.stdout.write(f"{state.get('clock', 0)}\n")
'''

FAKE_SLEEP = r'''#!/usr/bin/env python3
import json
import os
import sys

step = int(sys.argv[1]) if len(sys.argv) > 1 else 1
with open(os.environ["FAKE_KUBE_STATE"], encoding="utf-8") as handle:
    state = json.load(handle)
state["clock"] = state.get("clock", 0) + step
with open(os.environ["FAKE_KUBE_STATE"], "w", encoding="utf-8") as handle:
    json.dump(state, handle)
'''


def _chart_tls_env(deployment: str) -> list[dict]:
    _, flag = CONTAINERS[deployment]
    return [
        {"name": flag, "value": "true"},
        {"name": "SSL_DIST_OPTFILE", "value": "/etc/serviceradar/distribution/ssl_dist.conf"},
    ]


def _managed_literal_env() -> list[dict]:
    return [
        {
            "name": "SERVICERADAR_CERT_POLICY_URL",
            "value": "https://policy.example.invalid/.well-known/serviceradar/certificate-policy",
        },
        {
            "name": "SERVICERADAR_CERT_POLICY_KEY_FILE",
            "value": "/etc/serviceradar/policy/key.pub",
        },
    ]


def _managed_value_from_env() -> list[dict]:
    return [
        {
            "name": "SERVICERADAR_CERT_POLICY_URL",
            "valueFrom": {
                "configMapKeyRef": {"name": "policy-env", "key": "url", "optional": True}
            },
        },
        {
            "name": "SERVICERADAR_CERT_POLICY_KEY_FILE",
            "valueFrom": {
                "configMapKeyRef": {"name": "policy-env", "key": "key-file", "optional": True}
            },
        },
    ]


def _deployment(
    name: str,
    env: list[dict],
    *,
    replicas: int = 1,
    generation: int = 2,
    observed_generation: int | None = None,
    status_replicas: int | None = None,
    grace: int | None = None,
) -> dict:
    container, _ = CONTAINERS[name]
    pod_spec: dict = {"containers": [{"name": container, "env": env}]}
    if grace is not None:
        pod_spec["terminationGracePeriodSeconds"] = grace
    status: dict = {
        "observedGeneration": generation if observed_generation is None else observed_generation,
    }
    eff_status_replicas = replicas if status_replicas is None else status_replicas
    if eff_status_replicas:
        status["replicas"] = eff_status_replicas
    return {
        "metadata": {
            "name": name,
            "generation": generation,
            "annotations": {
                "meta.helm.sh/release-name": RELEASE,
                "meta.helm.sh/release-namespace": NAMESPACE,
            },
        },
        "spec": {
            "replicas": replicas,
            "template": {"spec": pod_spec},
        },
        "status": status,
    }


def _pod(name: str, app: str, env: list[dict], *, grace: int = 30) -> dict:
    container, _ = CONTAINERS[app]
    return {
        "metadata": {"name": name, "labels": {"app": app}},
        "spec": {
            "terminationGracePeriodSeconds": grace,
            "containers": [{"name": container, "env": env}],
        },
    }


class DistributionTlsUpgradeTest(unittest.TestCase):
    @staticmethod
    def _render_hook_job(overrides: dict | None = None) -> dict:
        return render_document(
            "templates/distribution-tls-upgrade.yaml",
            overrides or {},
            namespace=NAMESPACE,
            kind="Job",
            name="serviceradar-distribution-tls-upgrade",
            upgrade=True,
        )

    def _run_hook(self, state: dict, overrides: dict | None = None) -> tuple[subprocess.CompletedProcess, dict, list[list[str]]]:
        job = self._render_hook_job(overrides)
        container = job["spec"]["template"]["spec"]["containers"][0]
        script = container["args"][0]
        env_vars = {item["name"]: str(item["value"]) for item in container["env"]}

        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            tmp_path = Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            for tool_name, content in (
                ("kubectl", FAKE_KUBECTL),
                ("date", FAKE_DATE),
                ("sleep", FAKE_SLEEP),
            ):
                tool_path = bin_dir / tool_name
                tool_path.write_text(content, encoding="utf-8")
                tool_path.chmod(tool_path.stat().st_mode | stat.S_IEXEC)

            state_path = tmp_path / "state.json"
            log_path = tmp_path / "calls.jsonl"
            state = dict(state)
            state.setdefault("expected_namespace", NAMESPACE)
            state.setdefault("clock", 1000)
            state_path.write_text(json.dumps(state), encoding="utf-8")
            log_path.write_text("", encoding="utf-8")

            env = {
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "FAKE_KUBE_STATE": str(state_path),
                "FAKE_KUBE_LOG": str(log_path),
                **env_vars,
            }
            proc = subprocess.run(
                ["/bin/sh", "-ec", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            final_state = json.loads(state_path.read_text(encoding="utf-8"))
            calls = [
                json.loads(line)
                for line in log_path.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            return proc, final_state, calls

    def test_cutover_hook_orders_after_all_other_pre_upgrade_hooks(self):
        docs = render_release(
            {
                "flowCollector.enabled": True,
                "analytics.starrocks.enabled": True,
                "analytics.starrocks.catalog.fePasswordSecretName": "synthetic-sr-fe-password",
                "cnpg.extensionUpdate.enabled": True,
            },
            release=RELEASE,
            namespace=NAMESPACE,
            upgrade=True,
        )

        pre_upgrade_hooks = []
        for doc in docs:
            annotations = (doc.get("metadata") or {}).get("annotations") or {}
            hook_value = annotations.get("helm.sh/hook", "")
            phases = {part.strip() for part in hook_value.split(",") if part.strip()}
            if "pre-upgrade" in phases:
                weight = int(annotations.get("helm.sh/hook-weight", "0"))
                pre_upgrade_hooks.append((doc["kind"], doc["metadata"]["name"], weight))

        cutover_hooks = [
            (kind, name, weight)
            for kind, name, weight in pre_upgrade_hooks
            if name == "serviceradar-distribution-tls-upgrade"
        ]
        other_hooks = [
            (kind, name, weight)
            for kind, name, weight in pre_upgrade_hooks
            if name != "serviceradar-distribution-tls-upgrade"
        ]

        other_names = {name for _, name, _ in other_hooks}
        self.assertIn("serviceradar-flow-collector-bootstrap", other_names)
        self.assertIn("serviceradar-core-migrations", other_names)
        self.assertTrue(
            any(kind == "Job" for kind, _, _ in cutover_hooks),
            f"expected cutover Job among pre-upgrade hooks: {cutover_hooks}",
        )

        max_other_weight = max(weight for _, _, weight in other_hooks)
        for kind, name, weight in cutover_hooks:
            self.assertGreater(
                weight,
                max_other_weight,
                f"{kind}/{name} weight {weight} must be greater than all other pre-upgrade hooks (max {max_other_weight}): {other_hooks}",
            )

    def test_in_cluster_kubectl_without_inline_kubeconfig(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, _chart_tls_env(CORE)),
                WEB: _deployment(WEB, _chart_tls_env(WEB)),
                GATEWAY: _deployment(GATEWAY, _chart_tls_env(GATEWAY)),
            },
            "pods": [
                _pod("core-0", CORE, _chart_tls_env(CORE)),
                _pod("web-0", WEB, _chart_tls_env(WEB)),
                _pod("gw-0", GATEWAY, _chart_tls_env(GATEWAY)),
            ],
        }
        proc, _, calls = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(calls)
        for argv in calls:
            self.assertFalse(any(a.startswith("--kubeconfig") for a in argv), argv)
            self.assertIn("--namespace", argv)
            self.assertTrue(any(a.startswith("--request-timeout=") for a in argv), argv)

    def test_lost_scale_response_restores_zeroed_deployment_without_clobbering_concurrent_scale(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, [], replicas=2),
                WEB: _deployment(WEB, [], replicas=2),
                GATEWAY: _deployment(GATEWAY, [], replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, []),
                _pod("web-0", WEB, []),
                _pod("gw-0", GATEWAY, []),
            ],
            "scale_faults": {WEB: "timeout_after_apply"},
        }
        proc, final_state, calls = self._run_hook(state)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(final_state["deployments"][CORE]["spec"]["replicas"], 2)
        self.assertEqual(final_state["deployments"][WEB]["spec"]["replicas"], 2)
        self.assertEqual(final_state["deployments"][GATEWAY]["spec"]["replicas"], 1)
        scale_calls = [argv for argv in calls if "scale" in argv]
        self.assertTrue(
            any("deployment/serviceradar-web-ng" in argv and "--current-replicas=0" in argv and "--replicas=2" in argv for argv in scale_calls),
            scale_calls,
        )

    def test_restore_does_not_overwrite_concurrent_scale_up(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, [], replicas=2),
                WEB: _deployment(WEB, [], replicas=1),
                GATEWAY: _deployment(GATEWAY, [], replicas=1),
            },
            "pods": [_pod("core-0", CORE, []), _pod("web-0", WEB, []), _pod("gw-0", GATEWAY, [])],
            "auto_remove_pods_on_scale_zero": False,
            "events": [
                {"at_poll": 2, "type": "set_replicas", "name": CORE, "replicas": 4},
            ],
        }
        proc, final_state, _ = self._run_hook(state)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(final_state["deployments"][CORE]["spec"]["replicas"], 4)
        self.assertEqual(final_state["deployments"][WEB]["spec"]["replicas"], 1)
        self.assertEqual(final_state["deployments"][GATEWAY]["spec"]["replicas"], 1)

    def test_plaintext_deployment_template_with_empty_pod_list_triggers_cutover(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, _chart_tls_env(CORE), replicas=1),
                WEB: _deployment(WEB, [], replicas=1),
                GATEWAY: _deployment(GATEWAY, _chart_tls_env(GATEWAY), replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, _chart_tls_env(CORE)),
                _pod("gw-0", GATEWAY, _chart_tls_env(GATEWAY)),
            ],
        }
        proc, final_state, _ = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for name in (CORE, WEB, GATEWAY):
            self.assertEqual(final_state["deployments"][name]["spec"]["replicas"], 0)

    def test_handover_barrier_waits_for_controller_observed_generation_even_when_pods_empty(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, [], replicas=1),
                WEB: _deployment(WEB, [], replicas=1),
                GATEWAY: _deployment(GATEWAY, [], replicas=1),
            },
            "pods": [],
            "delay_controller_sync": True,
            "events": [
                {"at_poll": 4, "type": "sync_deployment", "name": CORE},
                {"at_poll": 4, "type": "sync_deployment", "name": WEB},
                {"at_poll": 4, "type": "sync_deployment", "name": GATEWAY},
            ],
        }
        proc, final_state, _ = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertGreaterEqual(final_state["polls"], 4)
        for name in (CORE, WEB, GATEWAY):
            dep = final_state["deployments"][name]
            self.assertEqual(dep["status"]["observedGeneration"], dep["metadata"]["generation"])

    def test_unresolved_value_from_managed_policy_triggers_coordination(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, _chart_tls_env(CORE), replicas=1),
                WEB: _deployment(WEB, _managed_value_from_env(), replicas=1),
                GATEWAY: _deployment(GATEWAY, _chart_tls_env(GATEWAY), replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, _chart_tls_env(CORE)),
                _pod("web-0", WEB, _managed_value_from_env()),
                _pod("gw-0", GATEWAY, _chart_tls_env(GATEWAY)),
            ],
        }
        proc, final_state, _ = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for name in (CORE, WEB, GATEWAY):
            self.assertEqual(final_state["deployments"][name]["spec"]["replicas"], 0)

    def test_concrete_literal_managed_policy_skips_restart(self):
        state = {
            "deployments": {
                CORE: _deployment(CORE, _managed_literal_env(), replicas=1),
                WEB: _deployment(WEB, _managed_literal_env(), replicas=1),
                GATEWAY: _deployment(GATEWAY, _managed_literal_env(), replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, _managed_literal_env()),
                _pod("web-0", WEB, _managed_literal_env()),
                _pod("gw-0", GATEWAY, _managed_literal_env()),
            ],
        }
        proc, final_state, calls = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(any("scale" in argv for argv in calls), calls)
        for name in (CORE, WEB, GATEWAY):
            self.assertEqual(final_state["deployments"][name]["spec"]["replicas"], 1)

    def test_chart_tls_with_value_from_managed_policy_skips_restart(self):
        web_env = _chart_tls_env(WEB) + _managed_value_from_env()
        state = {
            "deployments": {
                CORE: _deployment(CORE, _chart_tls_env(CORE), replicas=1),
                WEB: _deployment(WEB, web_env, replicas=1),
                GATEWAY: _deployment(GATEWAY, _chart_tls_env(GATEWAY), replicas=1),
            },
            "pods": [
                _pod("core-0", CORE, _chart_tls_env(CORE)),
                _pod("web-0", WEB, web_env),
                _pod("gw-0", GATEWAY, _chart_tls_env(GATEWAY)),
            ],
        }
        proc, _, calls = self._run_hook(state)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(any("scale" in argv for argv in calls), calls)

    def test_wait_budget_and_job_deadline_accommodate_configured_core_grace(self):
        overrides = {
            "core.obanShutdownGracePeriodSeconds": 180,
            "core.terminationGracePeriodSeconds": 200,
        }
        job = self._render_hook_job(overrides)
        self.assertGreaterEqual(job["spec"]["activeDeadlineSeconds"], 200 + 30 + 60)

        state = {
            "clock": 1000,
            "deployments": {
                CORE: _deployment(CORE, [], replicas=1, grace=200),
                WEB: _deployment(WEB, [], replicas=1, grace=30),
                GATEWAY: _deployment(GATEWAY, [], replicas=1, grace=30),
            },
            "pods": [
                _pod("core-0", CORE, [], grace=200),
                _pod("web-0", WEB, [], grace=30),
                _pod("gw-0", GATEWAY, [], grace=30),
            ],
            "auto_remove_pods_on_scale_zero": False,
            "events": [
                {"at_time": 1002, "type": "remove_pod", "name": "web-0"},
                {"at_time": 1002, "type": "remove_pod", "name": "gw-0"},
                {"at_time": 1150, "type": "remove_pod", "name": "core-0"},
            ],
        }
        proc, final_state, _ = self._run_hook(state, overrides)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertGreaterEqual(final_state["clock"], 1150)


if __name__ == "__main__":
    unittest.main()
