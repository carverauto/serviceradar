## 1. Confirm supported inputs

- [x] 1.1 Audit service-oriented monitoring against current code and record reuse and gaps.
- [x] 1.2 Compare vendor and community evidence for NAS, service and container health. Audit host authentication, typed inventory and Docker support.
- [ ] 1.3 Verify package list v2 with a non-administrator over verified HTTPS. Confirm package identity, selection visibility, runtime state and version support. Record support only. Stop plugin delivery if the package-state criteria in evidence.md fail.
- [x] 1.4 Define the [scoped host operation and typed service observation contract](../../../go/cmd/wasm-plugins/synology/README.md). Exercise denial, expiry, unsupported versions, operation restrictions and redaction with synthetic responses.

## 2. Connect approved inventory to existing checks

- [ ] 2.1 Represent candidates independently of status history. Preserve canonical device relations, selections, evidence and stable identity across updates and merges.
- [ ] 2.2 Add the shared inventory resolver, preserving static bindings. Exercise two targets through the real compiler and evaluator without injecting a loader.
- [ ] 2.3 Add scoped, audited list, preview, apply and disable operations through the JSON API, SRQL projection and device UI. Test replay, concurrent selection, denial, stale preview, changed endpoints and opt-out.
- [ ] 2.4 Verify service-specific allowlists, independent state, alert cooldown and recovery. Prove lookup errors cannot prune previous instances.

## 3. Ship the Synology integration

- [ ] 3.1 Package a first-party Go/TinyGo WASM integration with verified HTTPS, approved scope, recurring collection and Run Now. Test the compiled plugin with synthetic provider responses.
- [ ] 3.2 Reconcile bounded typed observations. Exercise partial pages, failed authentication, out-of-order runs, confirmed absence, reappearance and revocation.
- [ ] 3.3 Reuse independently supplied SNMPv3 health templates with a disabled profile and provide monitoring content using existing check, alert and dashboard facilities. Verify each condition has one alert owner.
- [ ] 3.4 Document onboarding, least privilege, version support, retained history and cleanup. Validate an external observing agent and a supported local deployment.
- [ ] 3.5 Run focused remote Bazel tests and relevant shared gates. Verify enrollment, two independent services, failure, recovery and stale data through the operator workflow. Use only synthetic fixtures.

## 4. Optional container discovery (separately gated milestone)

- [ ] 4.1 Evaluate approved read-only container status sources without blocking DSM package or SNMPv3 delivery: confirm restricted DSM Container and Project list authorization behavior (including advertised-but-denied permissions) and assess design feasibility of a separately authorized, minimal sanitized one-way host-side status snapshot without granting the agent or WASM a Docker socket, silently adding privileges, changing SPK privileges, adding a new listener or deploying a second agent. Keep this milestone limited to design and feasibility until separately authorized.
- [ ] 4.2 Define the opt-in container observation contract and strict redaction boundary reusing the shared service inventory, selection, resolver, API, SRQL, alert and credential boundaries, while keeping the first DSM package API contract narrow. Exclude raw inspect payloads, container logs, filesystem paths, arbitrary labels, sessions, credentials, environment variables and commands.
- [ ] 4.3 Verify gated container discovery semantics with synthetic fixtures only: explicit opt-in gating, running and stopped services, stable project and service identity across recreations when available, replica grouping against explicit expectations, explicit standalone selection, missing health as unknown, intentional stops and successful one-shot jobs, separation of lifecycle, optional health and reachability, and no synthetic outage, removal or recovery from denied, partial or stale reads.
