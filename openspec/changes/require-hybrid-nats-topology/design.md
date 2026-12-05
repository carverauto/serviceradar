# NATS route and leaf TLS design

## Policy ownership

NATS reads route policy from `cluster.tls`, hub leaf policy from
`leafnodes.tls`, and the connecting leaf's policy from
`leafnodes.remotes[].tls`. Each strict block sets `min_version` to `1.3` and
`curve_preferences` to the single group `X25519MLKEM768`. The cluster TLS
block applies to both directions of route establishment. The managed leaf
configuration carries the leaf policy to the edge host via its current
provisioning path. Reuse the same hub leaf setting in the managed generator
so the two sides agree. Keep certificate verification, authorization, route
discovery, and leaf account permissions in their existing paths.

Use separate Helm values for route and leaf enforcement, with strict
defaults and an explicit compatibility value for each. Test that an explicit
`false` survives rendering and reaches the managed leaf generator. The CLI
bootstrap and supported package configurations must express the same TLS
requirements when they configure these links. A strict configuration with
missing TLS inputs must fail with a clear error.

The existing client-listener control is independent. The change concerns
key exchange. Certificate and application signatures are covered by their
own migration work.

## Qualification and rollout

1. Record the broker versions, route topology, JetStream quorum, and every
   expected leaf deployment and its installed NATS version. Include leaves
   that are offline during the baseline. A live connection count alone
   cannot qualify a peer or identify its key exchange.
2. Start disposable brokers using the shipped hub and leaf binaries and
   synthetic credentials. Exercise the installed-version upgrade path,
   including a mixed route rollout. Require routes and leaf links to
   establish with the hybrid group, reject a mutually trusted classical-only
   peer, and carry a scoped JetStream write after reconnect. Exercise the
   compatibility override and both managed leaf authentication paths in use.
3. After qualification, roll route enforcement independently in the first
   test cluster. Recheck each broker's routes and JetStream quorum after the
   rollout finishes. Qualify leaf reconnect and delivery with the actual
   managed installation before enabling the hub leaf policy. Promote to the
   second test cluster after both phases pass.
4. For existing deployments with unqualified peers, apply the documented
   compatibility values before upgrading. Enable strict policy once all
   peers in that topology qualify. If routes, quorum, or an expected leaf
   fail to recover during the rollout, restore the preceding configuration
   and verify fresh delivery. Record handshake metadata from disposable
   tests and the live rollout state, including the image versions.

References: [NATS cluster TLS](https://beta-docs.nats.io/reference/2.14/config/cluster/tls/)
and [NATS leaf TLS](https://beta-docs.nats.io/reference/2.14/config/leafnodes/).
