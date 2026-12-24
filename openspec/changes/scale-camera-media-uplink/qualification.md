# Qualification

Targets, not results. This adds the transport's own steps to
[capacity and acceptance](../add-scalable-camera-recording-plane/capacity-and-acceptance.md)
of the recording plane. That file keeps the 100, 1,000 and 10,000-stream ladder with
real storage, and its rules apply here: synthetic sources only, generator capacity
proved separately, a level that was not run is not qualified, and a run without a
verdict on every number is inconclusive.

Passing here says that the transport carries the streams. It says nothing about how
many cameras can be recorded.

## Load

- H.264 test streams made by the generator: 4 Mb/s, 25 frames a second, a keyframe every
  2 seconds that is about ten times a normal frame. No captured video.
- One run in three uses mixed rates of 1 to 12 Mb/s and one in three starts all
  keyframes together.
- Two generator modes: an RTSP server that agents connect to, and a `StreamMedia` client
  that takes the place of agents to load a gateway.
- Each frame carries its camera, number and send time, so that the receiver can count
  loss and delay for every camera.
- First prove that the generator and the network carry 1.5 times the step without the
  product in between.
- Record CPU model, limits, scheduler count of every BEAM node, network and versions.
  Machines used below: gateway 16 CPU and 16 GiB, agent 8 CPU and 8 GiB, 10 GbE.
- The bench starts its own gateway and core nodes with an explicit scheduler count equal
  to the CPU limit of the test pod, so that G1 measures cost per stream and not the
  shipped caps. A shipped gateway has 2 schedulers and would stop at about 2 CPUs
  whatever the pod limit (design.md, section 1).

## Phase 0: stop gate

The prototype is only: `StreamMedia`, a gateway handler that reads a message, calls the
relay's ingress and waits, and a client. No settings, no admission, no queue rules.

| # | Measurement | Pass | Middle | Stop |
| --- | --- | --- | --- | --- |
| G1 | Gateway CPU per 4 Mb/s stream at 250 streams, into core over Erlang distribution | up to 11 millicores | 11 to 25 | above 25 |
| G2 | Growth of CPU per stream from 100 to 250 streams | up to 20% | 20 to 50% | above 50% |
| G3 | Gateway memory per stream | up to 4 MiB | 4 to 8 MiB | above 8 MiB |
| G4 | Agent, 250 RTSP cameras | up to 4 CPU and 2 GiB | up to 6 CPU and 4 GiB | above |
| G5 | One gateway to one core node, 1 Gb/s for 30 minutes | cluster message round trip p99 below 100 ms | - | 100 ms or more, or the rate is not reached |
| G6 | 10% of streams blocked, others healthy | healthy streams: no loss, delay within the limit below | - | otherwise |

11 millicores is what 1,000 streams may use on 16 CPUs at 70%.

- All pass: continue as designed.
- Any middle: publish the density it gives, and ask the owner before continuing.
- G5 stops: use `StreamMedia` from gateway to core and repeat G1 to G5 with it.
- Any other stop: no further phase starts. The owner chooses between more gateways, a Go
  media listener and ending this change.

Run the same test once with today's `UploadMedia`, for comparison only.

## Ladder

| Step | One agent | One gateway | Duration |
| --- | --- | --- | --- |
| 1 | 50 | 100 | 1 h |
| 2 | 100 | 250 | 1 h |
| 3 | **250, required** | 500 | 4 h |
| 4 | 500, target | **1,000, required** | 24 h |

The gateway steps use at least 4 agents or generators. A step starts only when the one
before it has passed. The highest passed step sets the safety ceiling and the default
budget per CPU core.

Pass, for every step:

| Property | Limit |
| --- | --- |
| Frames lost without a report | 0 |
| Frames lost with a report, no fault injected | 0 |
| Delay from agent receipt to acceptance by core or recorder | p99 250 ms, maximum 1 s |
| Round trip of a control command while media runs at full load | p99 500 ms |
| CPU of agent and gateway | at most 70% of the limit |
| Memory | within 80% of the limit, and growth below 2% between hour 2 and the end |
| Opening all cameras after a cold start | all streaming within 60 s |
| Media streams ended by the platform | 0 |

## Faults, at steps 3 and 4

| Fault | Pass |
| --- | --- |
| Agent uplink limited to 70% of the load, half the cameras recorded | Recorded cameras lose nothing while the reduced link can carry them. Viewer-only cameras stop with a reason |
| Uplink limited below the recorded load | Every missing frame is inside a reported gap. Numbers and times match the generator |
| Uplink cut for 3 s and for 5 min | 3 s: no loss for recorded cameras. 5 min: one gap per camera with the right ends |
| 1% packet loss | Delay p99 below 1 s. Control p99 below 500 ms |
| Gateway killed, others at 80% before | All cameras back within 60 s, gap at most 60 s, no gateway above its limit |
| Core replica killed | The same |
| Gateway drained | Gap at most 5 s |
| Agent of a group killed (after phase 5) | Cameras on other agents within 90 s. Never two accepted epochs |
| Certificate revoked during a stream | Streams end within 2 s on that gateway |
| More cameras than the budget | Refused with the right reason. Running cameras are not affected |

Mixed versions: each row of the table in [design, section 8](design.md#8-compatibility)
runs step 1.
