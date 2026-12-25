# deploy

A Docker Compose stack that runs the whole pipeline on one Jetson:

```
camera --RTSP--> go2rtc --RTSP--> detector --MQTT--> mosquitto --MQTT--> notifier --> ntfy
```

| Service | What it does | Port (host, loopback by default) |
|---|---|---|
| `go2rtc` | The only RTSP client of the camera. Restreams it as `rtsp://go2rtc:8554/camera`. | `1984` (UI/API), `8554` (RTSP) |
| `mosquitto` | MQTT broker for detections. Reachable only inside the compose network. | none |
| `detector` | Swift + DeepStream + TensorRT detector, built from `../detector`. | `9090` |
| `notifier` | Go alert state machines, built from `../notifier`. Sends ntfy pushes. | `9093` |
| `describe` | Optional, off by default. A small vision-language model writes a description of each alert, built from `../describe`. See [Descriptions](#descriptions). | none |
| `recorder` | Optional, off by default. MediaMTX keeps a rolling recording of the relay's stream and serves clips from it. See [Recording and clips](#recording-and-clips). | `9996` |

## Prerequisites

- A Jetson Orin running **JetPack 7.2.1** (L4T r39.2.1; check with
  `cat /etc/nv_tegra_release`). Tested on an Orin Nano 8 GB.
- **Docker Engine** with the **Compose** v2 plugin. Tested with Docker 29.1.3
  and Compose 2.40.3 from the Ubuntu 24.04 packages (`docker.io`,
  `docker-compose-v2`). `docker compose build` uses BuildKit; the separate
  `docker buildx` plugin is not needed for the steps on this page.
- **git**, to clone the repository on the Jetson. JetPack does not always
  have it: `sudo apt install git`.
- **About 30 GB of free disk** where Docker stores its data
  (`docker info --format '{{.DockerRootDir}}'`), and internet access to
  `nvcr.io`, Docker Hub, `download.swift.org` and GitHub. No NGC login is
  needed. See [What it costs](#what-it-costs).
- The **NVIDIA Container Toolkit** with **CDI** enabled, so that
  `devices: [nvidia.com/gpu=all]` works. Check with `nvidia-ctk cdi list`. It
  should list `nvidia.com/gpu=all`. If it doesn't, generate the spec:
  `sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml`.
- A camera with an RTSP stream (H.264). For a first run without one, see
  [Try it without a camera](#try-it-without-a-camera).
- A YOLO26-style end-to-end ONNX detection model. This repository ships no
  weights. Step 2 below shows how to export one.

The compose file publishes host ports 1984, 8554, 9090 and 9093. If something
on the Jetson already uses one of them (Prometheus also defaults to 9090), set
`GO2RTC_API_PORT`, `GO2RTC_RTSP_PORT`, `DETECTOR_PORT` or `NOTIFIER_PORT` in
`.env` and use that port in the `curl` commands below. The optional recorder
adds port 9996 (`RECORDER_PLAYBACK_PORT`).

## Setup

All commands run from this directory (`deploy/`).

1. **Configure.**

   ```sh
   cp .env.example .env
   ```

   Set `RTSP_URL` to your camera's URL. Set `NTFY_TOPIC` to a long random
   topic name, and subscribe to that topic in the ntfy app.

2. **Model.** Put your ONNX export at `models/model.onnx` (or wherever
   `MODELS_DIR` points). The detector sees it at `/models/model.onnx`.

   The model must have a single output of shape `[1, 300, 6]`. With
   [Ultralytics](https://docs.ultralytics.com/) (its code and pretrained
   weights are AGPL-3.0; check that this suits your use), export on any
   machine with Python:

   ```sh
   pip install ultralytics onnx onnxslim
   yolo export model=yolo26n.pt format=onnx imgsz=640 end2end=True max_det=300
   ```

   Keep both flags. Without `end2end=True`, Ultralytics 8.4 exported the same
   weights with a `[1, 84, 8400]` output, which the detector's parser rejects.
   Without `max_det=300`, Ultralytics 8.4.244 exported `[1, 1000, 6]` (8.4.225
   gave 300 by default). 8.4.244 also prints a deprecation warning for
   `end2end=True`; the export still works. The
   export prints the output shape; you can also check the file:

   ```sh
   python3 -c "import onnx; m = onnx.load('yolo26n.onnx'); print([[d.dim_value for d in o.type.tensor_type.shape.dim] for o in m.graph.output])"
   # [[1, 300, 6]]
   ```

   The label file and the `nvinfer` settings are copied into the detector
   image when it is built, so make them match your model **before step 4**:
   edit [`../detector/labels.txt`](../detector/labels.txt) (class names in
   class-id order) and, in
   [`../detector/nvinfer_config.txt`](../detector/nvinfer_config.txt),
   `num-detected-classes` and `infer-dims` (`3;640;640` for the export above;
   the file ships with `3;1280;1280`). Rebuild the image after changing them.
   The notifier's alert rules expect the class ids of the shipped label set;
   see [`../detector/README.md`](../detector/README.md#bring-your-own-model).

3. **Zones.** The detector and the notifier read the same zone file,
   `data/scene/zones.json`. Start from the example:

   ```sh
   mkdir -p data/scene
   cp ../detector/scene-zones/example.json data/scene/zones.json
   ```

   The example's polygons and landmark templates are synthetic. The stack
   starts with them, but on a real camera the landmarks never match, scene
   validity stays `suspect`, and the notifier keeps zone-based (spatial)
   alerts paused. Set the file up for your camera as described in
   [Zones for a real camera](#zones-for-a-real-camera) before you rely on
   alerts.

4. **Build the images.**

   ```sh
   docker compose build
   ```

   The first build downloads NVIDIA's DeepStream image (6.4 GB compressed)
   and the Swift toolchain, then compiles about 900 units. On an Orin Nano
   the compile step alone took 14 minutes with two jobs. The Dockerfile
   defaults to eight parallel jobs; if the board runs short of memory, use
   `docker compose build --build-arg BUILD_JOBS=2`. It ends with:

   ```
    notifier  Built
    detector  Built
   ```

   `docker images` then lists `swift-edge-vision/detector:local` (16.6 GB,
   nearly all of it the DeepStream base) and
   `swift-edge-vision/notifier:local` (about 200 MB).

5. **Build the TensorRT engine, once.** TensorRT engines aren't portable
   across GPUs or TensorRT versions, so the engine is built on the device,
   inside the detector image. The result lands in `engine-cache/`. The build
   takes several minutes. The detector won't start without an engine.

   ```sh
   docker compose run --rm --no-deps detector /app/build-engine.sh
   ```

   It prints two lines straight away and then stays quiet while TensorRT
   works. A nano-sized model at 640×640 took 7.5 minutes on an Orin Nano;
   allow longer at 1280×1280:

   ```
   build-engine: TensorRT 10.16.1.11-1+cuda13.2, ONNX /models/model.onnx (<sha256>)
   build-engine: building FP16 engine, workspace 2048M; log /var/cache/detector/engine-build-<UTC>.log
   ```

   Follow the progress with `tail -f engine-cache/engine-build-*.log`. On
   success the last line is `build-engine: installed
   /var/cache/detector/model_fp16.engine (<sha256>)` and
   `engine-cache/model_fp16.engine` exists.

   The engine build is the most memory-hungry step. On an 8 GB board, stop
   other GPU and memory-heavy workloads first: it peaked at about 1.5 GB for
   YOLO26n at 640×640. If the build is killed, delete
   the leftover `engine-cache/model_fp16.engine.tmp-*` file.

   After you replace the model, add `--force` to rebuild.

6. **Start.**

   ```sh
   docker compose up -d
   docker compose ps
   ```

   All four services should be `Up`. A detector that shows
   `Restarting (78)` has no engine: run step 5, and read
   `docker compose logs detector` for the reason. Then check the detector:

   ```sh
   curl -s localhost:9090/healthz
   curl -s localhost:9090/metrics | grep ^deepstream_fps
   curl -sN localhost:9090/api/detections/stream
   ```

   `/healthz` reports `"status": "degraded"` with the example zone file and
   `"ready"` once the zone file matches your camera. `deepstream_fps` should
   sit near the camera's frame rate, and the detections stream prints one
   `data: {...}` JSON line per frame. The notifier logs `mqtt_connected` at
   startup, and `ntfy_disabled` if `NTFY_TOPIC` is empty.

## Try it without a camera

You can run the detector on a looping video file before you point it at a
camera. The DeepStream image the detector is built on already contains
NVIDIA's sample clips, and `compose.sample.yaml` makes the relay serve one of
them in place of a camera. This path uses a stock YOLO26n COCO model, so it
needs no changes to `labels.txt` or `nvinfer_config.txt`: the overlay mounts
[`sample/labels.txt`](sample/labels.txt) and
[`sample/nvinfer_config.txt`](sample/nvinfer_config.txt) (80 classes,
640×640) over the ones in the image.

1. Do steps 1, 3 and 4 above. In `.env`, leave `RTSP_URL` at its placeholder.
2. Export the stock model as shown in step 2 and copy it to
   `models/model.onnx`. Skip the edits to `labels.txt` and
   `nvinfer_config.txt`.
3. Copy a sample clip (1080p H.264, 48 seconds) out of the detector image and
   re-encode it once without B-frames:

   ```sh
   docker compose run --rm --no-deps detector \
     cp /opt/nvidia/deepstream/deepstream/samples/streams/sample_1080p_h264.mp4 /data/sample-src.mp4
   docker run --rm --entrypoint ffmpeg -v "$PWD/data:/d" alexxit/go2rtc:1.9.14 \
     -hide_banner -v error -i /d/sample-src.mp4 -an -c:v libx264 -preset veryfast \
     -tune zerolatency -bf 0 -g 30 -pix_fmt yuv420p /d/sample.mp4
   ```

   The result is `data/sample.mp4` (use your `DATA_DIR` if you changed it);
   the re-encode took 33 seconds on an Orin Nano. It is needed because
   NVIDIA's clip contains B-frames: the relay serves it, but the detector
   stays at `deepstream_fps 0`. IP cameras normally send no B-frames. An
   H.264 MP4 of your own works too, re-encoded the same way.
4. Build the engine (step 5 above), then start the stack with the overlay:

   ```sh
   docker compose -f compose.yaml -f compose.sample.yaml up -d
   ```

5. Check the relay first, then the detector as in step 6:

   ```sh
   curl -s localhost:1984/api/streams
   # {"camera":{"producers":[{"url":"ffmpeg:/media/sample.mp4#video=copy"}],"consumers":null}}
   ```

   Once the detector connects, `consumers` is no longer `null`. The clip shows
   road traffic, so the detections are mostly `car` and `person`. `/healthz`
   stays `"degraded"`: the example zone file's landmarks are synthetic.

The overlay also gives the notifier the COCO label file and maps the roles
for it (`motorcycle` is the uncovered motorcycle; there is no covered class),
as described under [Class mapping](#class-mapping). The sample clip has no
motorcycle parked in the example zones, so expect no alerts from it.

To stop: `docker compose -f compose.yaml -f compose.sample.yaml down`.

## What it costs

Measured on a Jetson Orin Nano 8 GB (JetPack 7.2.1, NVMe storage) that was
running another GPU workload at the same time:

| Step | Time | Disk | Memory |
|---|---|---|---|
| Pull the DeepStream base image | depends on your connection | 6.4 GB download, 16.6 GB unpacked | |
| `docker compose build` (detector, `BUILD_JOBS=2`) | 17.5 min, of which 14 min is `swift build` | about 4.5 GB while building, about 7 GB of build cache afterwards | under 1 GB |
| `docker compose build` (notifier) | under 1 min | 200 MB image | |
| Engine build (YOLO26n, 640×640, FP16) | 7.5 min (measured on a later run with the board otherwise idle) | 8 MB engine | about 1.5 GB at peak |
| Detector on the sample clip (1080p, 30 fps) | | | about 410 MB, half of one CPU core |
| Relay, broker and notifier at idle | | | about 35 MB together |

`docker builder prune` frees the build cache once the images are built.

## Class mapping

The alerts are about three roles: a person, a motorcycle under a cover and a
motorcycle without one. Which of the model's classes plays each role is
configuration, set in `.env`:

| Variable | Default | Stock COCO-80 model | Read by |
|---|---|---|---|
| `CLASS_PERSON` | `person` (id 3) | `person` (id 0) | detector, notifier |
| `CLASS_COVERED_MOTORCYCLE` | `covered_motorcycle` (id 0) | `none` | notifier |
| `CLASS_UNCOVERED_MOTORCYCLE` | `uncovered_motorcycle` (id 1) | `motorcycle` (id 3) | notifier |
| `CLASS_OCCLUDERS` | `person,bicycle,car,truck,bus` (ids 3,4,5,7,8) | the same names (ids 0,1,2,7,5) | notifier |

Each value is a label name or a class id. Names are looked up in the model's
label file, [`../detector/labels.txt`](../detector/labels.txt): the detector
image contains it, and `compose.yaml` mounts the same file into the notifier.
With the default 11-class label set, leave all four unset.

For a model with other classes, replace `labels.txt` with the model's own
label file (one name per line, in class-id order), rebuild the detector image
and set the roles that are named differently. A stock COCO-80 export needs
two lines in `.env`:

```sh
CLASS_COVERED_MOTORCYCLE=none
CLASS_UNCOVERED_MOTORCYCLE=motorcycle
```

`none` is accepted for either motorcycle role, not for both. Both services
check the mapping at startup and exit with a message naming the variable when
a name is not in the label file, an id is outside it, a name appears twice in
it, or two roles resolve to the same class. For the detector the message is
in its log file (see [Where to look](#where-to-look)); for the notifier it is
in `docker compose logs notifier`.

The per-class confidence thresholds in
[`../detector/nvinfer_config.txt`](../detector/nvinfer_config.txt)
(`[class-attrs-N]`) and `num-detected-classes` are keyed by class id and are
not covered by these variables. Edit them for your model.

## Zones for a real camera

The zone file (`swift-edge-vision.zone-spec/v1`, parsed by
[`SceneZones.swift`](../detector/Sources/DetectorCore/SceneZones.swift)) holds
two things: zone polygons, and calibration landmarks the detector uses to
prove the camera has not moved since the polygons were drawn.

The steps below need `ffmpeg`, `python3`, `curl` and `jq` on the machine where
you run them. A stock JetPack install may lack `ffmpeg`:
`sudo apt install ffmpeg jq`.

1. **Grab a reference frame** from the relay, at the camera's full
   resolution (the `frame_size` in the file, 1920×1080 in the example):

   ```sh
   ffmpeg -rtsp_transport tcp -i 'rtsp://127.0.0.1:8554/camera?video' \
     -frames:v 1 reference.png
   ```

2. **Draw the polygons** on that frame, in its pixel coordinates, and put them
   under `zones`. The notifier needs `motorcycle_zone` and
   `motorcycle_buffer_zone`. A detection's zone is decided by its footpoint
   (bottom-centre of the box).

3. **Capture landmark templates.** The detector matches landmarks on a
   320×180 luma (grayscale) tap of the stream (`calibration.tap_size`). It
   does not export that tap, so approximate it from the reference frame:

   ```sh
   ffmpeg -i reference.png -vf scale=320:180,format=gray -f rawvideo tap.gray
   ```

   Pick at least three (up to 16) static, textured points spread across the
   frame: corners of fixed structures, not foliage, sky or places where cars
   park. For each, cut a 16×16 patch out of `tap.gray` and record its SHA-256:

   ```python
   import base64, hashlib, json
   TAP_W, TAP_H, FRAME_W, FRAME_H, SIZE = 320, 180, 1920, 1080, 16
   tap = open("tap.gray", "rb").read()

   def landmark(name, px, py):           # px, py: integer frame pixels
       cx, cy = px * TAP_W / FRAME_W, py * TAP_H / FRAME_H
       left, top = round(cx - SIZE / 2), round(cy - SIZE / 2)
       patch = bytes(tap[(top + r) * TAP_W + left + c]
                     for r in range(SIZE) for c in range(SIZE))
       return {"name": name, "px": [px, py],
               "template_size": [SIZE, SIZE],
               "template_anchor": [cx - left, cy - top],
               "template_gray_b64": base64.b64encode(patch).decode(),
               "template_sha256": hashlib.sha256(patch).hexdigest(),
               "ncc_min": 0.55, "search_radius_px": 84}

   print(json.dumps([landmark("landmark_a", 480, 240)], indent=2))
   ```

   Put the results in `calibration_landmarks`. Set
   `calibration.min_confident_landmarks` (at least 3, at most the number of
   landmarks), and set `calibration.reference_image_sha256` to
   `sha256sum reference.png` as a record of which frame you used. The
   detector checks each template's bytes against its SHA-256 and rejects
   flat (zero-variance) patches.

4. **Raise `revision`** whenever you change the file; a change without a
   higher revision is rejected. Then reload both services
   (`curl -X POST localhost:9090/api/zones/reload` and
   `curl -X POST localhost:9093/api/zones/reload`) or restart them.

5. **Check the result.** Force a registration sample, then read the state:

   ```sh
   curl -s -X POST localhost:9090/api/zones/registration/sample
   curl -s localhost:9090/healthz | jq .scene_validity
   curl -s localhost:9090/api/zones/registration   # per-landmark scores
   curl -s localhost:9093/api/zones/status         # the notifier's gate
   ```

   `scene_validity.level` should be `valid`. If it is `suspect` with
   `landmark_evidence_unavailable`, too few landmarks scored above `ncc_min`:
   check the per-landmark scores and recapture or replace the weak ones. The
   ffmpeg scaling is not identical to the detector's `nvvideoconvert`, which
   normalised cross-correlation mostly tolerates, but a low score is a reason
   to try a more distinctive point.

There is no escape hatch. A zone file with fewer than three landmarks, or a
`min_confident_landmarks` below 3, fails validation, and the detector refuses
to start with an invalid or missing zone file. The notifier fails closed: it
pauses zone-based alerts for any frame whose `scene_validity` is missing, is
not `valid`, or acknowledges a different zone file than the one the notifier
loaded, and it sends a camera-scene notification when such a pause starts.
While validity is not `valid`, `/healthz` also reports `"status": "degraded"`.

## Recording and clips

This part is optional and off by default, because it writes your camera's
video to disk. With it on:

- The `recorder` service (MediaMTX) reads the relay's stream and keeps a
  rolling recording in one-minute fragmented-MP4 segments under
  `RECORDINGS_DIR`. Segments older than `RECORD_RETENTION` are deleted.
- You can cut a clip of any time range that is still inside the retention
  window.
- The notifier stamps each alert with a clip range (from 10 seconds before the
  episode started to 5 seconds after the alert) and, with `CLIP_PIN_ENABLED=1`,
  saves that clip to `data/events/<event_id>.mp4`. Pinned clips are kept after
  the rolling recording has expired.

To turn it on, uncomment these two lines in `.env` and run `up` again:

```sh
COMPOSE_PROFILES=recording
CLIP_PIN_ENABLED=1
```

```sh
docker compose up -d
```

Check it:

```sh
docker compose logs recorder | grep recording
# INF [path camera] [recorder] recording 1 track (H264)

# what is recorded
curl -s 'localhost:9996/list?path=camera'

# a 10-second clip that starts one minute ago
curl -s -o clip.mp4 \
  "localhost:9996/get?path=camera&duration=10&start=$(date -u -d '-1 minute' +%FT%TZ)"

# the pinned clip of an alert, by the event_id from the history
curl -s -o alert.mp4 localhost:9093/api/events/pinned/<event_id>
```

What to know before you turn it on:

- **Disk.** The recorder stores the camera's stream as it arrives, without
  re-encoding. At 2 Mbit/s, 24 hours is about 21 GB. Put `RECORDINGS_DIR` on a
  disk with room, and lower `RECORD_RETENTION` (for example `6h`) if you have
  to. MediaMTX deletes old segments by age only; it does not look at free
  space.
- **Privacy.** The recording is everything the camera sees, around the clock.
  The playback API on port 9996 has no authentication, and neither has the
  notifier's pinned-clip route. Keep both on loopback or a private network.
- **Video only.** The recorder reads the relay's video-only view, like the
  detector. Clips have no sound.
- **File ownership.** The recorder runs as root in its container, so the
  files under `RECORDINGS_DIR` belong to root on the host.
- **Pinned clips are not pruned.** Delete old files from `data/events/`
  yourself.

Only the recorder and the clip requests above were run for this guide. The
notifier's pinning code is covered by its unit tests (`go test ./...` in
`../notifier`); an alert pinning a clip from end to end was not run on this
compose stack.

## Descriptions

This part is optional and off by default. With it on, a small
vision-language model (Qwen3.5-4B on TensorRT Edge-LLM) looks at each alert's
clip and writes one or two sentences into the event history. For an
interaction alert it also records whether the clip showed contact with the
monitored object. Details: [`../describe/README.md`](../describe/README.md).

Descriptions come after the alert. They never delay or cancel a notification,
and they can be wrong.

What you need first:

- **The recorder.** The service reads each alert's clip from it, so turn on
  [Recording and clips](#recording-and-clips) as well.
- **JetPack 7.2.1 on a Jetson Orin.** The image installs TensorRT
  10.16.2.10 and CUDA 13.2 to match it.
- **An engine bundle** in `DESCRIBE_ENGINE_DIR` (default `./describe-engine`).
  The engines are not in the image. The layout of the directory, and how to
  build one, are in [`../describe/README.md`](../describe/README.md#the-engine-bundle).
  An engine only loads on the GPU architecture and TensorRT version it was
  built for.

  A prebuilt bundle for the Orin Nano is not published yet; until it is, build
  one as described in [`../describe/README.md`](../describe/README.md).

To turn it on, set both profiles in `.env`, then build and start:

```sh
COMPOSE_PROFILES=recording,descriptions
```

```sh
docker compose build describe
docker compose up -d
```

Check it:

```sh
docker compose logs describe | grep -E 'backend=|starting describe_worker'
# [describe] backend=trt-edge-llm-qwen35 engine=/models/engine manifest=unpinned
# [describe] starting describe_worker

# alerts still waiting for a description
curl -s 'localhost:9093/api/events/pending-description'

# described alerts carry "description" and "desc_model" in the history
curl -s 'localhost:9093/api/events/history?limit=10'
```

The worker's log is `data/log/describe.log`; the model server's log is
`data/log/describe-trt-edge-llm-server.log`.

What to know before you turn it on:

- **Memory.** The container is capped at 5.5 GiB of memory plus 2 GiB of
  swap, the scope the bundle was measured under. On the author's Orin Nano
  8 GB, at 25 W with the detector running, the model held about 3.2 GiB of
  GPU memory and about 0.95 GiB of process memory, and the board's available
  memory did not fall below about 1.9 GiB. Do not build a detector engine
  while it runs.
- **It goes first.** Its `oom_score_adj` is 500, above the detector's 300. If
  the board runs out of memory, the kernel stops this container before the
  detector.
- **Speed.** One alert took about 4 seconds on that board (8 frames). An
  uncertain interaction verdict is run a second time with 16 frames.
- **It waits for a quiet scene.** Frame extraction is a CPU burst, so the
  worker waits until the detector sees no person, for at most two minutes.
- **Zone names.** The crop follows the zones `motorcycle_zone` and
  `motorcycle_buffer_zone` in your zone file. Without them the model sees the
  full frame, which gave worse answers.
- **Privacy.** Clips stay on the board. The model server listens on loopback
  inside the container, and nothing is sent to a cloud service.

What was run for this guide, on an Orin Nano with the Qwen3.5-4B bundle: the
image builds from this repository (6.9 GB); the container starts, the model
server is ready about 15 seconds later, and its warm-up request is answered in
1.2 seconds, with the container at 3.1 GiB. It was started on its own, without
the notifier and recorder, so a description of a real alert was not produced
on this compose stack. The worker's unit tests pass (see
[`../describe/README.md`](../describe/README.md#tests)); the other
measurements above come from the deployment this code was taken from.

## Dashboard

This part is optional and off by default. The `dashboard` profile adds a web
page with live video, detection boxes, event history and clips, snooze, and a
zone editor. It also serves the iPhone app's API. Details, including every
setting: [`../dashboard/README.md`](../dashboard/README.md).

```sh
docker compose --profile dashboard up -d
# open http://localhost:8080/ on the Jetson
```

By default it listens on `127.0.0.1:8080` with no sign-in, and its source
allowlist admits only the Jetson itself, so publishing on `0.0.0.0` alone does
not open it to the LAN. Anyone who can reach it without a token can watch the
camera and change the zones. To open it to other machines on your LAN, set in
`.env`:

```sh
DASHBOARD_PUBLISH_ADDR=0.0.0.0
AUTH_MODE=token
DASHBOARD_TOKEN=<output of: openssl rand -hex 32>
TRUSTED_CLIENT_CIDRS=127.0.0.0/8,::1/128,172.30.83.1/32,<your LAN range>
```

The page then asks for the token once per browser. It is plain HTTP, so the
token is not encrypted on the network.

Saving zones rewrites `${DATA_DIR}/scene/zones.json` (the previous version is
kept as `zones.json.bak`) and asks the detector and notifier to reload it. The
dashboard runs as uid 1000, so `${DATA_DIR}/scene` must be writable by that
user (set `DASHBOARD_UID`/`DASHBOARD_GID` in `.env` if your account has
another id).
Clips in the page need [Recording and clips](#recording-and-clips). The snooze
button needs the same `SNOOZE_TOKEN` in the notifier and the dashboard; set it
in `.env` and both get it.

## Live video in the iPhone app

This part is optional and off by default. With it on, the iPhone app plays the
camera as WebRTC video straight from go2rtc on this host. It works only on the
LAN: there is no relay, so a phone on mobile data or another network gets no
live video. The dashboard must already be open to the LAN with a token (see
[Dashboard](#dashboard)); the app does its signalling through it.

It needs `AUTH_MODE=token`: the dashboard refuses to start with
`LIVE_CANDIDATE_HOST` set and `AUTH_MODE=none`, because the app cannot pass
the browser checks that mode applies. Turn it on in `.env`, with this host's
address on the LAN (give the host a
fixed address or a DHCP reservation; if it changes, update this line):

```sh
COMPOSE_FILE=compose.yaml:compose.live.yaml
LIVE_CANDIDATE_HOST=192.168.1.50   # this host's private IPv4 address
#LIVE_WEBRTC_PORT=8555             # change if 8555 is taken on the host
```

then `docker compose --profile dashboard up -d`. `compose.live.yaml` is
loaded only through `COMPOSE_FILE` (or `-f compose.yaml -f compose.live.yaml`);
loaded without `LIVE_CANDIDATE_HOST`, compose refuses to start. Without it,
nothing below happens: no port is published and the app's live routes answer
`503 native_live_unavailable`.

What changes when it is on:

- **Ports.** `LIVE_WEBRTC_PORT` (default `8555`) is published on the host for
  both **TCP and UDP**, on all interfaces. Docker's published ports bypass
  host firewalls such as `ufw`; if the host has a network interface you do not
  trust, set `LIVE_PUBLISH_ADDR` to the LAN address to publish on that one
  only. Then go2rtc, and with it the detector, does not start while that
  address is missing (for example before DHCP has answered), so leave it
  unset unless you need it.
- **go2rtc** also loads [`go2rtc/live.yaml`](go2rtc/live.yaml): it listens
  for WebRTC on that port (IPv4 only), and advertises
  `LIVE_CANDIDATE_HOST:LIVE_WEBRTC_PORT` as its manual ICE candidate.
- **The dashboard** reports `native_live` as ready in direct mode. It is the
  enforcement point: in every WebRTC answer it hands the app it keeps only
  that one address and port (and sets the other address fields to
  `0.0.0.0`), so a misconfigured go2rtc cannot give the phone any other
  address. It accepts only offers to receive one video stream and removes the
  offer's candidates, so go2rtc contacts no address the phone chose.

What is and is not protected:

- **Media** is encrypted end to end between the phone and go2rtc. WebRTC
  always uses DTLS-SRTP, keyed by certificate fingerprints exchanged in the
  signalling. Someone who only watches LAN traffic can see that a stream is
  flowing and roughly how much, not the picture. Someone who can intercept
  and change the plain-HTTP signalling (below) can substitute their own
  answer and watch.
- **Signalling is plain HTTP** to the dashboard, with the `DASHBOARD_TOKEN` as
  a bearer token. Someone who can read your LAN traffic can read the token and
  then watch the camera and use the rest of the dashboard. Put a TLS reverse
  proxy in front of the dashboard if that matters on your network.
- **Wi-Fi client isolation** (common on guest networks and some mesh systems)
  blocks phone-to-host traffic and with it live video, even when the
  dashboard itself is reachable through the router.

To check it from the host: `docker compose ps go2rtc` should list
`0.0.0.0:8555->8555/tcp` and `0.0.0.0:8555->8555/udp`, and
`docker compose logs dashboard` logs `native live: WHEP answer sent` with `kept_candidates` for each session
the app opens. `kept_candidates=0` (the app gets `502
invalid_upstream_response`) means go2rtc is not advertising
`LIVE_CANDIDATE_HOST`; check that `compose.live.yaml` is loaded.

## Where to look

| What | How |
|---|---|
| Detector health | `curl -s localhost:9090/healthz` |
| Detector metrics (`deepstream_fps` should sit near the camera frame rate) | `curl -s localhost:9090/metrics` |
| Live detections | `curl -sN localhost:9090/api/detections/stream` |
| Relay status and preview | `http://localhost:1984/`. Under `/api/streams`, the `camera` producer's byte counters should keep advancing. |
| Notifier metrics | `curl -s localhost:9093/metrics` |
| Recent alerts | `curl -s 'localhost:9093/api/events/history?limit=10'` |
| Why the detector restarts | `docker compose ps` shows `Restarting (78)` for a configuration error (no engine, no model) and `Restarting (99)` after a watchdog exit. `docker compose logs detector` has the entrypoint's message. |
| Detector logs | The detector redirects its stdout and stderr to `/var/cache/detector/detector.log`, which is `engine-cache/detector.log` on the host: `tail -f engine-cache/detector.log`, or `docker compose exec detector tail -f /var/cache/detector/detector.log`. `docker compose logs detector` only shows the entrypoint's messages from before the process starts, such as a missing engine. |
| Notifier logs | `docker compose logs -f notifier` |
| Descriptions (optional) | `docker compose logs -f describe`; `data/log/describe.log` |
| Dashboard (optional) | `docker compose logs -f dashboard`; `http://localhost:8080/` |
| Live video in the app (optional) | `docker compose logs dashboard \| grep "native live"` |
| Recorder (optional) | `docker compose logs -f recorder`; `curl -s 'localhost:9996/list?path=camera'` lists the recorded time ranges. |

To reach these ports from another machine, set `PUBLISH_ADDR=0.0.0.0` in
`.env`. None of them has authentication, so do this only on a network you
trust.

## Notes

- The detector reads `rtsp://go2rtc:8554/camera?video`. The `?video` is
  deliberate. Without it, go2rtc also offers the camera's audio track, and an
  audio track crashes GStreamer's `rtspsrc` at pipeline startup.
- The relay is configured with no STUN servers (`ice_servers: []` in
  `go2rtc/go2rtc.yaml`; go2rtc's default asks Cloudflare and Google). It never
  learns this network's public address, so no WebRTC answer it gives can carry
  one. The dashboard's default live view (MSE over a WebSocket) does not use
  ICE and is unaffected. Of the page's live modes only the optional WebRTC one
  uses ICE, and this removes only public-address candidates from its answers.
- Only the `go2rtc` service receives your `RTSP_URL`. The detector's
  `RTSP_URL` is fixed to the relay in `compose.yaml`.
- The detector is capped at 5 GiB of memory plus 5 GiB of swap, with
  `oom_score_adj: 300`. The positive score makes the kernel more likely to
  pick the detector if the board runs out of memory, so the largest,
  restartable container goes before host processes. The other services have
  small memory caps.
- Alert logic, rules, and notifier settings are documented in
  [`../notifier/README.md`](../notifier/README.md).
