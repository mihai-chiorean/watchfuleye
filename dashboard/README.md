# dashboard

A web dashboard for the compose stack, and the HTTP API the iPhone app uses.
It is one Go binary that serves a static page (`web/monitor.html`) and
forwards a fixed set of routes to the detector, go2rtc, the notifier and the
recorder.

The page shows:

- **Live video** from go2rtc (MSE over a WebSocket), with the detector's boxes
  drawn in the browser.
- **Detector health and metrics**, read from `/healthz` and `/metrics`.
- **Events**: the notifier's live feed and its history, with clip playback
  from the recorder.
- **Snooze**: arm or clear the notifier's ride-out snooze.
- **Zone editor**: draw zones on a camera still, move landmarks after the
  camera shifts, and save. Saving rewrites `scene/zones.json` in place and
  asks the detector and notifier to reload it.

It is optional. The detector and notifier run the same without it.

## Run it

With the compose stack (see [`../deploy/README.md`](../deploy/README.md#dashboard)):

```sh
cd deploy
docker compose --profile dashboard up -d
# open http://localhost:8080/
```

The compose service publishes on `127.0.0.1:8080` by default
(`DASHBOARD_PUBLISH_ADDR`, `DASHBOARD_PORT` in `.env`). Clips need the
`recording` profile too; without it the clip routes answer `502`.

Without Docker, next to a stack whose ports are published on localhost:

```sh
cd dashboard
go run .                      # listens on 127.0.0.1:8080, serves ./web
ZONE_SPEC_PATH=../deploy/data/scene/zones.json go run .   # with zone editing
```

The binary needs `sh`, `flock`, `sha256sum`, `awk` and `sed` on `PATH` for
zone saves (BusyBox in the image provides them).

## Auth

There are two modes, set with `AUTH_MODE`.

- **`none`** (default). No sign-in. Anyone who can reach the server can
  watch the camera, read the event history, snooze alerts and change the
  zones, so in compose only the host itself can reach it (see "Who can
  connect" below).
- **`token`**. Every data route needs the shared `DASHBOARD_TOKEN` (32 to 256
  printable characters, for example `openssl rand -hex 32`), sent as
  `Authorization: Bearer <token>`. Streams that cannot set headers
  (EventSource, WebSocket, `<video src>`) may send it as `?access_token=` on
  `GET` and `HEAD` requests and WebSocket upgrades only; the server removes it
  before forwarding anything upstream. The page asks for the token once and keeps it in the browser's
  `localStorage` until you sign out. There is one token and no user accounts.

To open the dashboard to a LAN, set all four in `deploy/.env`:

```sh
DASHBOARD_PUBLISH_ADDR=0.0.0.0
AUTH_MODE=token
DASHBOARD_TOKEN=<32+ random characters>
TRUSTED_CLIENT_CIDRS=127.0.0.0/8,::1/128,172.30.83.1/32,<your LAN range>
```

The connection is plain HTTP, so the token crosses the LAN in clear text. Put
a TLS reverse proxy in front if that matters on your network.

### Who can connect

- **`TRUSTED_CLIENT_CIDRS`** is a source-address allowlist, checked before
  auth on every request; anything else gets `403`. It is not
  authentication. In compose it defaults to `127.0.0.0/8,::1/128,172.30.83.1/32`.
  The compose network `edge` has the fixed subnet `172.30.83.0/24`, and a
  connection to a port published on `127.0.0.1` reaches the container from
  that network's gateway, `172.30.83.1`. A connection from another machine
  to a port published on `0.0.0.0` keeps its own LAN address, so it is
  refused unless you add your LAN range. Setting only
  `DASHBOARD_PUBLISH_ADDR=0.0.0.0` therefore does not open the dashboard to
  the LAN.
- **What startup refuses.** Inside compose the server always listens on
  `0.0.0.0` in its container, so the listen address alone says nothing. The
  server refuses to start when:
  - `AUTH_MODE=none` and `TRUSTED_CLIENT_CIDRS` is empty on a non-loopback
    listen address;
  - `AUTH_MODE=none` and `TRUSTED_CLIENT_CIDRS` holds a range wider than one
    address that is not loopback (for example `10.0.0.0/8`), unless
    `AUTH_NONE_ALLOW_NETWORKS=1` says you accept that everyone in that range
    can use the dashboard without a token;
  - `AUTH_MODE=token` has no valid `DASHBOARD_TOKEN`.
- **Browser checks in `AUTH_MODE=none`.** The `Host` header must be an IP
  address, `localhost`, or a name listed in `ALLOWED_HOSTS` (compose:
  `DASHBOARD_ALLOWED_HOSTS`); anything else gets `421`, which stops DNS
  rebinding. A request whose `Origin` is another site gets `403`, and every
  request other than `GET` and `HEAD` must carry a same-origin `Origin` or
  `Sec-Fetch-Site: same-origin`. In `AUTH_MODE=token` these checks are off:
  another site's page does not have the token.

`GET /whoami` is public and answers `{"auth":"none"}` or `{"auth":"token"}`.
`GET /whoami/check` answers `204` with an accepted token and `401` without one.
`POST /api/snooze/action` is also public: it is the one-tap snooze action in
alerts, and it only accepts a short-lived ticket signed with
`SNOOZE_ACTION_SECRET`.

The upstream ports of the stack (go2rtc `:1984`, detector `:9090`, notifier
`:9093`, recorder `:9996`) have no auth of their own. The dashboard's auth
does not protect them; keep `PUBLISH_ADDR=127.0.0.1` for those.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `LISTEN_ADDR` | `127.0.0.1` (image: `0.0.0.0`) | Listen address |
| `LISTEN_PORT` | `8080` | Listen port |
| `STATIC_ROOT` | `web/` next to the source or binary (image: `/app/web`) | The page and its scripts |
| `STATE_DIR` | `$XDG_STATE_HOME/swift-edge-vision-dashboard` (image: `/data/dashboard`) | Cached camera still, feedback database |
| `DETECTOR_URL` | `http://127.0.0.1:9090` | Detector |
| `GO2RTC_URL` | `http://127.0.0.1:1984` | go2rtc API |
| `NOTIFIER_URL` | `http://127.0.0.1:9093` | Notifier (events, history, snooze, zones, mobile source) |
| `RECORDER_URL` | `http://127.0.0.1:9996` | MediaMTX playback API |
| `ZONE_SPEC_PATH` | empty: zone routes answer `503` | The `zones.json` the detector and notifier read |
| `AUTH_MODE` | `none` | `none` or `token` |
| `DASHBOARD_TOKEN`, `DASHBOARD_TOKEN_FILE` | empty | The shared token, or a file holding it |
| `TRUSTED_CLIENT_CIDRS` | empty (compose: loopback and `172.30.83.1/32`) | Comma-separated source allowlist |
| `AUTH_NONE_ALLOW_NETWORKS` | `0` | `1` accepts `AUTH_MODE=none` with allowlist ranges wider than one address |
| `ALLOWED_HOSTS` | empty | Extra `Host` names accepted in `AUTH_MODE=none` |
| `LABELS_PATH` | empty (compose: the detector's `labels.txt`) | Label file served at `/api/labels` |
| `CORS_ORIGINS` | empty | Exact origins allowed cross-origin; never `*` |
| `SNOOZE_TOKEN` | empty | Same value as the notifier's; the dashboard adds it to snooze calls |
| `SNOOZE_ACTION_SECRET` | empty | Same value as the notifier's; empty disables `/api/snooze/action` |
| `GO2RTC_API_USERNAME`, `GO2RTC_API_PASSWORD` | empty | If go2rtc's API has basic auth |
| `MAX_SSE_CONSUMERS` | `20` | Concurrent detections streams |
| `MOBILE_EVENTS_ENABLED` | `0` | `1` serves `/api/v1/events*` (needs `HISTORY_V2_TOKEN`) |
| `MOBILE_EVENT_CLIPS_ENABLED` | `0` | `1` serves `/api/v1/events/{key}/clip` (needs events) |
| `MOBILE_EVENT_CLIP_PATH` | `camera` | Recorder path for clips |
| `MOBILE_FEEDBACK_ENABLED` | `0` | `1` serves feedback and inbox dispositions |
| `MOBILE_FEEDBACK_DB_PATH` | `$STATE_DIR/mobile-feedback.db` | SQLite file for feedback |
| `HISTORY_V2_TOKEN` | empty | Same value as the notifier's, 32 to 256 characters |
| `MQTT_BRIDGE_MODE` | `off` | `shadow` also reads detections from MQTT (diagnostics only) |
| `MQTT_BROKER_HOST`, `MQTT_BROKER_PORT` | `127.0.0.1`, `1883` | Broker for the bridge |
| `MQTT_DETECTIONS_TOPIC` | `sev/camera/detections` | Topic for the bridge |
| `MQTT_CLIENT_ID`, `MQTT_USERNAME`, `MQTT_PASSWORD`, `MQTT_MAX_FRAME_AGE_MS` | | Bridge client settings |

## Routes

| Path | Goes to |
|---|---|
| `/`, `/*.js` | The static page |
| `/detector/*` | Detector, read-only: `GET`/`HEAD` on any path (`healthz`, `metrics`, `api/detections/stream`, `api/zones/registration`, ...), plus `POST api/zones/registration/sample`. Other methods get `405`. |
| `/webrtc/*` | go2rtc, live video only: `api/ws?src=camera` (MSE), `api/webrtc?src=camera` (WHEP), HLS. Admin routes and other sources are refused. |
| `/api/events/stream`, `/api/events/history` | Notifier event feed and history |
| `/api/snooze` (GET, POST), `/api/snooze/clear` (POST), `/api/snooze/action` (POST) | Notifier snooze |
| `/api/labels` | The detector's class names from `LABELS_PATH` (`404` when unset) |
| `/clips/get`, `/clips/list`, `/clips/pinned/{id}` | Recorder playback, notifier pinned clips |
| `/zones/spec.json` (GET, PUT with `If-Match`), `/zones/status`, `/zones/baseline.jpg` | Zone editing |
| `/api/v1/*` | iPhone app API, below |

### Zone saves

`PUT /zones/spec.json` needs the `ETag` from the last `GET` in `If-Match`.
The server assigns the next revision, then runs a shell compare-and-swap next
to the file: it takes a lock directory (`.zones.json.lock`, held with
`flock`), checks the file still has the expected hash, keeps the previous
version as `zones.json.bak`, and renames the new file into place. A stale
`If-Match` gets `409`. Then it asks the detector (`POST /api/zones/reload`)
and the notifier to load it and reports each one's acknowledgement: `200`
when both loaded the new revision, `207` when the file was saved but a
consumer did not confirm.

The image runs as uid/gid 1000 (compose: `DASHBOARD_UID`, `DASHBOARD_GID`)
and mounts only `${DATA_DIR}/scene` and a named volume for its own state. The
lock directory and the temp files are created in `scene/`, so that directory
must be writable by that user: create it yourself with `mkdir -p
data/scene` (a directory Docker creates for a missing mount is owned by
root). Saved files are mode `0644`, so the detector and notifier, which run
as root, read them as before.

### Class names

Detection frames carry class ids only. The page asks `/api/labels` for the
detector's label file (compose mounts `detector/labels.txt`; the sample
overlay mounts its COCO list) and names boxes from it. Without `LABELS_PATH`
the page falls back to the built-in names of the default 11-class label set,
so boxes from a model with other classes are named wrongly.

## iPhone app API

The app talks only to this server. Every JSON body carries a
`schema: "swift-edge-vision.<name>/v<N>"` field; errors are
`swift-edge-vision.error/v1`. In compose the app's origin is
`http://<host>:8080` (`DASHBOARD_PORT`), and it needs `AUTH_MODE=token` (and
the LAN settings in "Auth"). The app sends the token as
`Authorization: Bearer <token>`, and `?access_token=` only where a header
cannot be set; the server accepts both.

To turn the event endpoints on, set these in `deploy/.env` (the notifier
switches its history to SQLite and exposes its token-protected source):

```sh
EVENTS_HISTORY_BACKEND=sqlite
HISTORY_V2_ENABLED=1
HISTORY_V2_TOKEN=<32+ random characters>
MOBILE_EVENTS_ENABLED=1
MOBILE_EVENT_CLIPS_ENABLED=1   # needs the recording profile
MOBILE_FEEDBACK_ENABLED=1
```

| Method | Path | Status in this build |
|---|---|---|
| GET | `/api/v1/bootstrap` | Served. Capabilities `events`, `event_clip`, `feedback`, `inbox_dispositions` read `ready`, `disabled` or `unavailable` from the settings above. `native_live` is always `disabled`. |
| GET | `/api/v1/events?limit=&alert_only=` | Served when `events` is `ready`, else a typed `503`. |
| GET | `/api/v1/events/{event_key}` | Same. |
| GET | `/api/v1/events/{event_key}/clip` | Served when `event_clip` is `ready`. Downloads from the recorder, so it needs the `recording` profile. Each clip (up to 64 MiB) is held in memory, so at most two download at once; a third gets a retryable `503` `clip_busy`. |
| PUT | `/api/v1/feedback/{operation_id}` | Served when `feedback` is `ready`. Idempotent; stored in `MOBILE_FEEDBACK_DB_PATH`. |
| GET, PUT | `/api/v1/inbox/dispositions[/{operation_id}]` | Served with feedback. |
| POST | `/api/v1/client-diagnostics` | Served. Logged, rate-limited per client, answers `204`. |
| GET | `/api/v1/live/turn-credentials` | Not served: typed `503` `native_live_unavailable`, `Cache-Control: no-store`. |
| POST | `/api/v1/live/whep` | Not served: the same `503`. |
| GET | `/detector/api/detections/stream` | Served (proxied). |
| GET, PUT | `/zones/spec.json` | Served when `ZONE_SPEC_PATH` is set. |
| GET | `/zones/status`, `/zones/baseline.jpg[?fresh=1]` | Served. `?fresh=1` answers `503` when go2rtc cannot produce a new frame. |
| GET, POST | `/detector/api/zones/registration`, `/detector/api/zones/registration/sample` | Served (proxied). |

Native live video needs TURN credentials and a relay, which this build does
not ship. The bootstrap reports `native_live` as `disabled`, and both live
routes answer the typed `503` above. The browser page's live view does not use
these routes.

**Stream epoch.** When the relay's WHEP answer carries an
`X-SEV-Stream-Epoch` header, `/webrtc/api/webrtc` passes it through
unchanged; when it does not, none is added. Stock go2rtc does not send one.
Frame-exact boxes on native WebRTC video need a relay that provides the epoch;
without it a client should hide boxes rather than draw them on the wrong frame.

## Left out

These features need infrastructure this repository does not have, so they
are not included:

- **Firebase sign-in and push notifications.** Replaced by the single shared
  token. Alerts still go through the notifier's ntfy pushes.
- **Remote access** through a cloud gateway or a private overlay network.
- **TURN relay and native WebRTC for the app** (see above).
- **The GPU statistics card.** It read a separate telemetry service that is
  not part of this stack.
- **Automatic camera-shift recalibration** and its scene-registration
  service. Manual landmark re-pinning in the zone editor is kept.
- **A second go2rtc stream with server-drawn boxes.** Only `camera` is
  served; boxes are drawn in the browser.

## Tests

```sh
cd dashboard
go vet ./... && go test ./...
cd web && npm test          # node --test, no dependencies
```

The CAS tests in `device_script_linux_test.go` run the real shell script under
`/bin/sh`; `ZONE_CAS_TEST_SHELL=bash` runs them under bash.

## Dependencies

No AGPL code. Go modules compiled into the binary: Eclipse Paho MQTT
(`github.com/eclipse/paho.mqtt.golang`, EPL-2.0 or EDL-1.0 at your choice),
`github.com/ncruces/go-sqlite3` (MIT) with its embedded SQLite build
(MIT-0), `github.com/gorilla/websocket` (BSD-2-Clause) and `golang.org/x/*`
(BSD-3-Clause). The smoke-test tool in `cmd/smoke` also uses
`github.com/coder/websocket` (ISC). The page loads nothing from a CDN.
