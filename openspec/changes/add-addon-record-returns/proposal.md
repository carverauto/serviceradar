# Change: Record returns and consumer identities for native add-ons

## Why

`record-relay:v1` (`add-addon-media-digest-and-record-relay`) carries an add-on's records up to
`addons.records.<addon_id>.v1`, and `addonRecords.consumers` lets an operator choose which NATS
identities may read them. Nothing travels the other way. A downstream consumer can't acknowledge
a record, answer a challenge in it, or tell the sending add-on instance to retry, so any
request/response exchange between an add-on and its consumer has to fall back to polling or to a
side channel the add-on would have to open on its own. Consumers named in `addonRecords.consumers`
also have no NATS identity in the chart unless an operator adds the static user by hand.

## What Changes

- **`record-return:v1` (consumer to core to agent to add-on).**
  - A consumer granted returns for an add-on publishes small opaque messages to
    `addons.returns.<addon_id>.v1`, in a core-owned `ADDON_RETURNS` stream. Each one is addressed
    to one add-on instance with the agent ID and instance headers that core already sets on that
    add-on's records.
  - Core routes each return to the addressed agent over the existing agent-gateway control
    channel. The agent hands it to the add-on, unmodified, over a new `StreamRecordReturns` RPC
    shaped like `StreamMetricFeed`.
  - Delivery is at least once, in order per instance, and bounded. A return is acknowledged
    upstream only after the add-on acknowledges it. Unaddressed or oversized returns are refused.
- **Consumer identities.** An `addonRecords.consumers` entry may name an mTLS client identity
  (certificate CN). The chart renders the matching static NATS user, and may grant it publish on
  `addons.returns.<addon_id>.v1` for its add-on IDs (`returns: true`). By default nobody can
  publish returns.

## Impact

- **Affected specs:** `native-addon-data-capabilities` (added by
  `add-addon-media-digest-and-record-relay`).
- **Affected code:**
  - `proto/agent/addon/v1/addon.proto` (`StreamRecordReturns` and its messages);
  - `go/pkg/agent`: the return pump and its bound;
  - the Go and Rust add-on SDK helpers;
  - `elixir/serviceradar_core`: the `ADDON_RETURNS` stream, the return router, and the gateway
    control-channel message;
  - `helm/serviceradar`: consumer identities, return grants, and stream sizing.
- **Depends on:** `add-addon-media-digest-and-record-relay`.
