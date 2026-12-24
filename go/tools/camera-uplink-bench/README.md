# Camera uplink bench

Runs the phase 0 stop gate (G1 to G6) of
`openspec/changes/scale-camera-media-uplink`: a synthetic camera load, the simplest
prototype of `StreamMedia`, and a verdict on every number. It is not part of any
release. The prototype's Go code compiles only with the `uplink_prototype` gotag, which
only the binary here sets, and its gateway handler is a script that only the bench loads.

## What runs

| Part | Real | Stands in |
| --- | --- | --- |
| Agent | relay manager, RTSP receiver, gateway client | push loop, plugins, discovery |
| Gateway | release image, mTLS listener, certificate identity, interceptors, forwarder | NATS, Horde, status traffic |
| Core | release image, relay ingress, session, Membrane pipeline over TLS distribution | database writes of the relay's life cycle, viewers, recorder, NATS |
| Cameras | H.264 with valid headers, 25 frames/s, keyframe every 2 s at ten times a frame | decodable pictures: slices hold filler |

So the numbers say nothing about relays being opened against a database, viewers,
recording, or a gateway that also carries its other work.

## Before a run

Build and push three images from the same commit:

```
bazel run --config=remote //go/tools/camera-uplink-bench:image_push
bazel run --config=remote //docker/images:agent_gateway_image_amd64_push_commit_only
bazel run --config=remote //docker/images:core_elx_image_amd64_push_commit_only
```

Choose a different node for each of `GATEWAY_NODE`, `CORE_NODE`, `GENERATOR_NODE` and
`AGENT_NODE` (values of the `kubernetes.io/hostname` label), linked at 10 Gb/s. Pods
request what they are limited to, so a node without room refuses them instead of
squeezing its other work. **The network has no limit**: a run takes the bandwidth in the
table from everything else on those nodes and the links between them. Nodes must keep
their clocks within 25 ms of each other, or delay is inconclusive.

```
export KUBE_CONTEXT=... GATEWAY_NODE=... CORE_NODE=... GENERATOR_NODE=... AGENT_NODE=...
export BENCH_IMAGE=... GATEWAY_IMAGE=... CORE_IMAGE=...   # by digest
export PULL_SECRET_FILE=...                                # only if the registry asks for one
k8s/run.sh setup
```

`k8s/run.sh render <kind>` prints the manifests without applying them. Everything is in
the namespace `uplink-bench`, which reaches only itself and cluster DNS. Certificates are
made by a pod in it and are gone with it.

## Runs

Every run starts new pods, waits 90 s, measures for `WINDOW_MINUTES` (10 if not set) and
removes its pods. Add 1 to 3 minutes for starting. Mb/s below is one direction of one link.

| # | Command | Answers | Minutes | Network |
| --- | --- | --- | --- | --- |
| 1 | `CAMERAS=375 k8s/run.sh run generator-only 1.json` | generator and network at 1.5 times | 13 | 1.5 Gb/s generator to gateway node |
| 2 | `CAMERAS=375 k8s/run.sh run rtsp-only 2.json` | RTSP cameras at 1.5 times | 13 | 1.5 Gb/s generator to agent node |
| 3 | `CAMERAS=100 k8s/run.sh run gateway 3.json` | reference for G2 | 13 | 0.4 Gb/s generator to gateway, 0.4 gateway to core |
| 4 | `WINDOW_MINUTES=30 k8s/run.sh run gateway 4.json` | G1, G2, G3, G5 | 33 | 1 Gb/s generator to gateway, 1 gateway to core |
| 5 | `PROFILE=mixed k8s/run.sh run gateway 5.json` | G1 to G3, mixed rates | 13 | as 4 |
| 6 | `PROFILE=aligned k8s/run.sh run gateway 6.json` | G1 to G3, keyframes together | 13 | as 4, in bursts of about 10 Gb/s if the link allows |
| 7 | `BLOCKED_EVERY=10 k8s/run.sh run gateway 7.json` | G6 | 13 | 0.9 Gb/s on both |
| 8 | `k8s/run.sh run agent 8.json` | G4 | 13 | 1 Gb/s on each of three hops |
| 9 | `CAMERAS=90 k8s/run.sh run upload 9.json` | comparison with `UploadMedia` | 13 | 0.36 Gb/s on both |

For runs 4 to 6 first take the reference from run 3:

```
export REFERENCE=$(jq '.numbers[] | select(.name == "G1_gateway_cpu_per_stream").value' 3.json)
```

Repeat 4 and 7 with `STREAMS_PER_CONNECTION=32` and `96` (default 64). Run 9 stops at 90
because today's agent has one connection and the gateway allows 100 calls on it.

CPU is capped, not predicted: gateway and core 16 each, generator and agent 8 each. The
gate passes at 2.75 CPUs of gateway and 4 of agent, and stops above 6.25 and 6.

The runs take about two and a half hours, with the repeats about four.

```
k8s/run.sh clean      # deletes the namespace uplink-bench and nothing else
```

## Reading a result

`<name>.json` has one entry per number with `pass`, `middle`, `stop`, `inconclusive` or
`not_judged` (this run has the wrong shape for that gate). `run.sh` ends with 0, 2, 3 or
4 for the first four. The overall verdict covers the traffic and the gates listed in
`gates_judged`, nothing else: a pass with an empty list answers no gate. Beside it are the pods, with nodes and image digests, and their logs.
The bench cannot see the link speed or the versions of the nodes: write them down.

A result is valid only when:

- Runs 1 and 2 passed on the same nodes on the same day. If they did not, a later loss may
  be the generator's.
- It is not `inconclusive`, and it is the run named in the table for that gate. A verdict
  needs a window of at least 10 minutes, and 30 for G5.
- All three images come from one commit, and `hosts` shows 16 schedulers for gateway and
  core. The images themselves are set to 2 and 4, so **a pass here is not what today's
  images do**.

`core_pipeline_queue_max` has no limit but matters. Core accepts a frame before its
pipeline has handled it, so a growing queue there does not slow the sender down and is
not a loss either.

## Tests

`//go/tools/camera-uplink-bench/...` has the unit tests. The end-to-end test runs every
kind at a few cameras, with both releases as separate nodes, and is manual:

```
bazel test --config=remote //go/tools/camera-uplink-bench/e2e:e2e_test
```
