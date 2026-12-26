# Ingest GitHub webhooks and ship a GitHub alerts Solution Pack

## Why

Operators need to see a failed deployment alongside the infrastructure events
that followed it. Today they have to arrange their own receiver and write the
alert logic. A private GitHub Enterprise Server may only reach a local agent.

## What Changes

- Add Settings > Integrations > Webhooks. An authorized operator selects
  GitHub, binds a signing credential, limits sources and event types, copies
  the URL, verifies a ping and follows a delivery into Events.
- Normalize accepted events once for SRQL and stateful alert evaluation.
  Receiving events works independently of installing a pack.
- Ship an offline GitHub Alerts Solution Pack with two paused rules for
  deployment and workflow failures. Show a link from setup to the pack and
  from each rule to the event subscriptions it needs.
- Deliver central HTTPS ingress first. Add an optional agent-hosted native
  receiver using the same endpoint resource, policies and event contract in
  a second milestone. Keep socket access out of Wasm.

## Impact

- Specs: inbound-webhooks, solution-packs-catalog, native-addon-data-capabilities.
- Code: web-ng Settings, router and raw-body handling, core Ash resources,
  unified credentials, RBAC, Events, catalog, agent add-on assignments,
  record relay consumer, packaging and ingress documentation.
- Additive. No listener, public route exposure at the deployment proxy, rule
  activation or extra privileges are enabled by installing the pack.
  Existing camera callbacks and outbound notifications remain independent.
- Deferred: arbitrary JSON mapping, additional providers, automatic GitHub
  hook registration, raw payload replay and chart annotations.
