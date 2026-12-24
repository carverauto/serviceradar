# RTSP replayer (showcase demo video)

Serves licensed drone clips as looping RTSP paths through the real product
relay. Design: `add-showcase-demo-portfolio` D8 (tasks 9.1-9.2).

## How it works

The `replayer` supervisor (Go, stdlib only) runs MediaMTX plus one ffmpeg
publisher per entry in [paths.json](paths.json):

1. List the bucket and **refuse startup** if any object falls outside
   [clips.lock.json](clips.lock.json), or if a download's SHA-256 mismatches.
   Reuse cached clips only after verifying their digests; replace missing or
   mismatched cached clips with verified downloads.
2. Generate a random publish password and render the embedded MediaMTX template
   to a mode-0600 file next to the clips directory. Start MediaMTX with that file
   and wait for its RTSP port.
3. Encode each clip once, one clip at a time, into the `main` and `sub`
   renditions below. Files go to `prepared/` next to the clips directory.
4. As soon as a clip is ready, start one authenticated publisher per path that
   uses it, without waiting for the other clips:
   `ffmpeg -re -stream_loop -1 -i <rendition> -c copy -f rtsp ...`.
5. If an encode fails or MediaMTX or any publisher exits, stop the rest and
   exit nonzero (Kubernetes restarts).

Readers need no credentials. Publishing requires the per-boot `replayer`
password and a loopback source address (`127.0.0.1` or `::1`). The supervisor
injects the password into every ffmpeg RTSP URL. Both stdout and stderr from
each child are forwarded to the supervisor log with a child-name prefix.
The generated config is removed when the supervisor returns.

The clip lock, six-path catalog, and MediaMTX template are embedded in the
binary; there are no runtime file overrides or permissive inventory mode.
S3 requests use the configured signing region without region discovery.

### Renditions

The source clips run at up to 18 Mb/s, far more than a real camera sends, and
one of them can overload a WebRTC relay for every tile on a page. Publishers
therefore loop these encodes instead:

| rendition | size | rate | keyframes |
| --- | --- | --- | --- |
| `main` | up to 1920x1080 | 2 Mb/s | every 60 frames (about 2 s) |
| `sub` | up to 640x360 | 600 kb/s | every 60 frames (about 2 s) |

Both are H.264 Constrained Baseline without B-frames (`-tune zerolatency` with
tight VBV and `ipratio=1.1` to keep IDR keyframes compact), never larger than
the source. The settings are in [prepare.go](prepare.go).

A rendition is written under a temporary name and renamed once ffmpeg has
succeeded, and its name includes a hash of the source digest and the encode
settings. A container restart therefore reuses finished files only. Looping them
is a stream copy, so CPU is needed only for the first start.

### Paths

Each clip is one camera. The plain path is its main stream and the `-b` path is
its sub stream, so a camera configured with `stream_path` `/drone-quarry` and
`sub_stream_path` `/drone-quarry-b` has a real low-resolution sub stream. The
two start together and stay in step.

`start_offset_seconds` delays a publisher after its clip is ready. Use it to
show one clip on several cameras at different phases, with the same offset on
a camera's main and sub paths. No RTSP publishing session opens during the
delay, so a publisher never times out while idle.

## Clips

All footage is aerial/drone perspective with detectable content (vehicles,
machinery, people, infrastructure), transcoded once to H.264 with no
B-frames. Originals live on
Wikimedia Commons; transcodes live in the Linode bucket
`serviceradar-demo-drone-clips`, never in git.

| clip | content | license | author | source |
| --- | --- | --- | --- | --- |
| highway-401 | Highway 401 overpasses at sunset, traffic | CC BY 2.0 | InOldNews / Katherine KY Cheng | [Commons](https://commons.wikimedia.org/wiki/File:Aerial_view_(zoom_in)_of_overpasses_crossing_over_Highway_401_during_sunset_in_Toronto,_Canada..webm) |
| quarry-excavators | Quarry with excavators and haul trucks | CC0 1.0 | Bellergy | [Commons](https://commons.wikimedia.org/wiki/File:Miejscu-pracy-koparka-budowlanych-3741.webm) |
| tamarama-surf | Drone over body surfers, Tamarama | CC BY 3.0 | Poseidon's Reach | [Commons](https://commons.wikimedia.org/wiki/File:Drone_video_of_people_in_water_-_body_surfing_(East_Sydney_at_Tamarama).webm) |

CC BY clips require attribution: credit author + license wherever demo
footage is shown or described. `clips.lock.json` records key, sha256,
duration, resolution, license and source per clip.

The bucket holds high-quality sources, not what is streamed; the replayer makes
the camera-like renditions itself. Recipe for a new source (ffmpeg 8.x):

```sh
ffmpeg -i <original> -c:v libx264 -preset slow -crf 20 -bf 0 -g 60 \
  -pix_fmt yuv420p -an -movflags +faststart <clip>.mp4
# quarry only: scale the 4K original down with -vf scale=1920:1080
```

## Build and publish

```sh
bazel test --config=remote //demo/rtsp-replayer:replayer_test
bazel test --config=remote //demo/rtsp-replayer:encode_test  # real encode, image's ffmpeg
bazel build --config=remote //demo/rtsp-replayer:image   # multiarch index
```

Do not push from a workstation. Publish a signed, promoted image through
[`.github/workflows/publish-onvif-replayer.yml`](../../.github/workflows/publish-onvif-replayer.yml)
from `staging` (or a `test/demo-test-*` branch):

```sh
gh workflow run publish-onvif-replayer.yml --ref staging -f image=rtsp-replayer
```

Pinned third-party artifacts (MODULE.bazel `http_file`):

- MediaMTX v1.21.1 (MIT), linux amd64 + arm64
- Static ffmpeg 7.0.2 (GPLv3; `GPLv3.txt` ships in the image layer),
  linux amd64 + arm64

## Deploy (demo namespace)

The digest-pinned Deployment and bucket-read Secret are follow-up work in
`carverauto/gitops` (demo namespace). The configuration below is the deployment
contract. A Kubernetes Secret is acceptable here because the replayer is demo
infrastructure, not a monitored device (D8).

Secret (values from the maintainer; never commit):

```yaml
apiVersion: v1
kind: Secret
metadata:
  {name: rtsp-replayer-obj, namespace: demo}
type: Opaque
stringData:
  access-key: <read-only key for serviceradar-demo-drone-clips>
  secret-key: <read-only secret>
```

Container env (Secret mounted at `/etc/replayer-secret`):

| var | value |
| --- | --- |
| REPLAYER_S3_ENDPOINT | https://us-ord-10.linodeobjects.com |
| REPLAYER_S3_BUCKET | serviceradar-demo-drone-clips |
| REPLAYER_S3_REGION | us-ord |
| REPLAYER_S3_ACCESS_KEY_FILE | /etc/replayer-secret/access-key |
| REPLAYER_S3_SECRET_KEY_FILE | /etc/replayer-secret/secret-key |

`REPLAYER_S3_REGION` defaults to `us-ord`. `REPLAYER_CLIPS_DIR` defaults to
`/var/lib/replayer/clips`; its parent must also be writable for the generated
config and `prepared/`. Publishers always connect to `rtsp://127.0.0.1:8554`.
`REPLAYER_MEDIAMTX_BIN` and `REPLAYER_FFMPEG_BIN`
default to the corresponding binaries under `/usr/local/bin`.

Port: 8554/tcp (RTSP over TCP only). Use TCP probes on 8554. Mount an
`emptyDir` at `/var/lib/replayer` so container restarts skip the clip
re-download and the encode, and the supervisor can write its config beside
`clips/`. Sources take about 135 MB and renditions about 95 MB. The probes only
cover MediaMTX: on a new pod the port opens before the clips are encoded.
Deploy the image **by digest** from the workflow summary, not
`:latest`.

### Synthetic Axis MQTT Event Emission (Opt-In)

When `MQTT_BROKER_ADDR` is set, the supervisor also starts the shared
`demo/mqttemitter` background publisher to emit synthetic AXIS OS MQTT event
JSON payloads to `<MQTT_TOPIC_PREFIX>/<MQTT_SITE>/<serial>/<event_slug>`.
When `MQTT_BROKER_ADDR` is unset, the emitter is inactive.

See [demo/onvif-replayer/README.md](../onvif-replayer/README.md#synthetic-axis-mqtt-event-emission-opt-in)
for the shared `MQTT_*` environment variables. In `rtsp-replayer`,
`MQTT_CLIENT_ID` defaults to `rtsp-replayer` and `MQTT_CAMERA_SERIALS` defaults
to the six path names in [paths.json](paths.json).

## Verify

Run `replayer -fetch-only` with the same S3 configuration to fetch and verify
the clips without encoding or serving them. For playback checks on a new pod,
wait for the `clip <name> prepared` line for all three clips.

```sh
# Paths serve H.264 with no B-frames, and -b paths are 640x360:
for p in drone-highway drone-highway-b drone-quarry drone-quarry-b \
         drone-surf drone-surf-b; do
  ffprobe -v error -rtsp_transport tcp -show_entries stream=codec_name,width,height,has_b_frames \
    -of default=noprint_wrappers=1 rtsp://<host>:8554/$p
done
```

Then verify a relay session to one replayer path plays through web-ng
(`/cameras` or the drone multiview once the `drone-fleet` plugin lands).
