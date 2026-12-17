# notifier

Detections in, alerts out. The notifier subscribes to the detector's per-frame
detections, runs them through dwell/hysteresis presence state machines
([dwellfsm](vendor/github.com/mihai-chiorean/dwellfsm)), and sends
[ntfy](https://ntfy.sh) push notifications.

## Alerts

| Kind | Rule |
|---|---|
| `BIKE_GONE` | The motorcycle has been absent from `motorcycle_zone` for 60 s. Presence is the best intersection-over-zone of any motorcycle box, smoothed with an EMA (alpha 0.05) and hysteresis. |
| `PERSON_AT_BIKE` | A person's box centroid has stayed inside `motorcycle_buffer_zone` for 15 s while the bike is present. It fires while the person is still there. |
| `INTERACTION_OBSERVED` | Sustained person-bike proximity followed by an observable outcome: the cover changing, strong local change with motion, or motion followed by the bike leaving. |
| `camera_down` / `camera_restored` | No frames for 30 s (`FEED_DOWN_AFTER`). The machines freeze while the feed is down, so a dead camera can't decay presence into a false `BIKE_GONE`. |

Each alert kind has its own 5-minute rate limit.

Two guards hold state rather than react to bad input:

- **Scene-validity gate.** Spatial alerts run only while the detector reports
  that the frame is registered against the exact same zone file
  (`scene_validity.zone_spec` must match this process's zone file
  byte-for-byte). Otherwise the machines freeze and rebaseline.
- **Lightning freeze.** A frame flagged `global_change` (a lightning flash, an
  auto-exposure swing), plus a 2 s cooldown after it, never updates the
  machines.

## Inputs

- **Detections:** MQTT (`DETECTIONS_TRANSPORT=mqtt`, topics under
  `MQTT_TOPIC_PREFIX`), or the detector's SSE stream at `SSE_URL` (the
  default transport). Both feed the same frame path.
- **Zones:** a JSON zone file at `ZONES_PATH` (default
  `/data/scene/zones.json`), schema `swift-edge-vision.zone-spec/v1`. It must
  define `motorcycle_zone` and `motorcycle_buffer_zone`. It's reloaded every
  30 s, and a new version is accepted only with a higher `revision`. The
  detector must read the same file.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `NTFY_TOPIC` | *(none)* | ntfy topic. Required for delivery: without it the notifier logs an error at startup and pushes fail. On public ntfy.sh the topic name is the credential. |
| `NTFY_BASE_URL` | `https://ntfy.sh` | ntfy server. |
| `DETECTIONS_TRANSPORT` | `sse` | `sse` or `mqtt`. |
| `SSE_URL` | `http://127.0.0.1:9090/api/detections/stream` | Detector SSE endpoint. |
| `MQTT_BROKER_HOST` / `MQTT_BROKER_PORT` | `127.0.0.1` / `1883` | Broker address. |
| `MQTT_TOPIC_PREFIX` | `sev/camera` | Must match the detector's prefix. |
| `MQTT_CLIENT_ID` | `sev-notifier` | Broker session identity. |
| `ZONES_PATH` | `/data/scene/zones.json` | Zone file shared with the detector. |
| `CLASS_PERSON` | `person`; id `3` without `LABELS_PATH` | The model's person class, as a label name or a class id. |
| `CLASS_COVERED_MOTORCYCLE` | `covered_motorcycle`; id `0` without `LABELS_PATH` | The class for a motorcycle under a cover, or `none`. |
| `CLASS_UNCOVERED_MOTORCYCLE` | `uncovered_motorcycle`; id `1` without `LABELS_PATH` | The class for a motorcycle without a cover, or `none`. Both motorcycle classes feed the bike machine; at least one is required. |
| `CLASS_OCCLUDERS` | `person,bicycle,car,truck,bus`; ids `3,4,5,7,8` without `LABELS_PATH` | Comma-separated classes that can hide the motorcycle. Used only by `MOTORCYCLE_OBSERVATION_MODE`. |
| `LABELS_PATH` | unset; compose sets `/app/labels.txt` | The model's label file: one name per line, in class-id order. Needed for label names, and used to range-check class ids. |
| `EVENTS_LISTEN` | `127.0.0.1:9093` | Local event API: live SSE feed, history, `/metrics`. |
| `EVENTS_HISTORY_PATH` | `/data/notifier/events.jsonl` | Durable event history. |
| `STATE_CHECKPOINT_PATH` | `/data/notifier/state-v1.json` | Restart checkpoint for the machines. |
| `FEED_DOWN_AFTER` | `30` | Seconds without frames before `camera_down`. |
| `NOTIFIER_DEBUG` | unset | `1` for debug logs. |

The `CLASS_*` values map the notifier's roles to the detector model's classes;
see [Class mapping](../deploy/README.md#class-mapping) for the values for a
stock COCO-80 model. The notifier exits at startup, logging
`invalid class mapping`, if a value does not resolve or two roles share a
class. The `sev_notifier_detector_confidence_floor` metric mirrors the
thresholds of the shipped `nvinfer_config.txt`, so it is exported only with
the default mapping.

### Optional features, all off by default

These came from a larger deployment that included a recorder, a dashboard, and a
clip-description model. The code is kept, but it stays inert unless you enable
it:

- **Clip pinning** (`CLIP_PIN_ENABLED=1`, `CLIP_PLAYBACK_URL`, `CLIP_PATH`):
  copies each alert's clip from a MediaMTX playback API into `/data/events`.
  The compose stack has an optional recorder for it; see "Recording and
  clips" in [`../deploy/README.md`](../deploy/README.md).
- **Snooze** (`SNOOZE_TOKEN`, `SNOOZE_ACTION_BASE_URL`,
  `SNOOZE_ACTION_SECRET`): suppresses the ride-out alerts when the owner leaves
  with the bike. Without a token, the mutating routes return 503.
- **Dashboard deep links** (`DASHBOARD_BASE_URL`): adds an ntfy Click URL to
  each push.
- **History v2 / mobile API** (`HISTORY_V2_ENABLED=1`, `HISTORY_V2_TOKEN`) and
  the SQLite history backend (`EVENTS_HISTORY_BACKEND=sqlite`).
- **Scene-registrar status** (`registration.go`, `zonenudge.go`): the consumer
  side of a scene registrar, a separate service that re-registers the zones
  after the camera moves. That service is not published yet, so nothing ever
  arrives and this stays idle. With `DETECTIONS_TRANSPORT=mqtt` the notifier
  subscribes to the retained topic `<MQTT_TOPIC_PREFIX>/state/registration`,
  serves the latest document on `GET /api/registration/status` and exports
  `sev_notifier_registration_*` metrics. When a status names a new zone spec,
  the zones are reloaded at once instead of at the next 30-second poll. It
  sends pushes only with `REGISTRATION_PUSH_ENABLED=1` and a status whose
  `mode` is `active`. `REGISTRATION_STALE_AFTER` (default `1h`) and
  `REGISTRATION_PUSH_STATE_PATH` (default
  `/data/notifier/registration-push-v1.json`) tune it.
- **Description endpoints** (`/api/events/.../description`): a work queue for
  a clip-description service. They're passive and receive whatever gets
  written to them. The service that uses them is in
  [`../describe/`](../describe/); the compose stack runs it under the
  optional `descriptions` profile.

The `:9093` API has no authentication. Keep it on loopback or a private network.

## Build and test

```sh
go build ./... && go vet ./... && go test ./...
docker build -t notifier .
```

Dependencies are vendored, so builds and tests need no network access.
