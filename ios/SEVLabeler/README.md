# SEVLabeler: iPhone app

A SwiftUI iPhone app for the swift-edge-vision pipeline. It does three things:

- **Events.** A review inbox of alert events with their clips, the notifier's
  state-machine evidence, the optional text description, and the surrounding
  events. For each event you can record a quick review label (was the alert
  correct, what happened, how good the clip and description were). Reviews are
  written to a protected local queue first and synced to the backend later.
- **Live.** Live video over WebRTC, with detector boxes drawn only on the exact
  video frame they were computed for. If the frame identity cannot be proven,
  the video stays up and the boxes are cleared. **Not available with the public
  backend yet**; see [Live video](#live-video).
- **Zones.** A touch editor for the detector's zone file (`ZoneSpec`), with
  optimistic concurrency (`If-Match`), on-device drafts that survive app
  restarts, and a camera-shift review that moves all zones and landmarks with
  one similarity transform.

The app talks to exactly one server: the dashboard backend in `dashboard/`.
It never connects to the Jetson, the camera, the relay or the notifier
directly. Everything goes through that one origin.

## Layout

| Path | Contents |
|------|----------|
| `App/` | App entry point, `AppModel` (inbox state, gateway lifecycle), launch configuration |
| `Core/API/` | `APIClient` actor and the wire types (events, feedback, inbox dispositions, errors) |
| `Core/Clips/` | Clip download, validation with AVFoundation, and the protected clip cache |
| `Core/Gateway/` | Backend origin validation, settings, the token (Keychain storage, same-origin `Authorization` header, redirect guard, redaction) and native-live availability |
| `Core/LiveOverlay/` | WHEP signaling, the WebRTC peer, and the Metal view that draws video and boxes together |
| `Core/Operations/` | Detection stream, zone spec loading and saving, registration reports |
| `Core/Persistence/`, `Core/Sync/` | Local feedback queue, zone drafts, the serialized feedback sync engine |
| `Features/` | SwiftUI screens: inbox, event detail, quick review, live, zones, backend settings |
| `Fixtures/` | Synthetic sample events for the Debug-only demo mode, and a synthetic zone spec for tests |
| `Tests/` | Swift Testing unit tests |
| `Vendor/` | Instructions and a check script for `WebRTC.xcframework` (the binary is not committed) |
| `../SEVSchema/` | Swift package with the `ZoneSpec` Codable types, shared with the tests |

Internal type names use the `SEV` prefix, like the rest of the repository. The
app's display name is "Edge Vision".

## Requirements

- A Mac with Xcode 26 or later (the reference build used Xcode 26.6 and the
  iOS 26.5 SDK; this copy has been built with Xcode 27.2, see
  [What has been verified](#what-has-been-verified)). The app targets iOS 17.0,
  iPhone only.
- Xcode's Metal Toolchain component, which compiles the overlay shader
  (`Core/LiveOverlay/OverlayShaders.metal`). If the build stops with "missing
  Metal Toolchain", install it with `xcodebuild -downloadComponent
  MetalToolchain`.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) to generate the Xcode
  project from `project.yml`.
- `WebRTC.xcframework`, built by you; see [Vendor/README.md](Vendor/README.md).
- An Apple developer account for signing, if you want to run on a phone.
- A running dashboard backend (`dashboard/`) reachable from the phone, run
  with `AUTH_MODE=token` (see [Token](#token)). The backend serves plain HTTP:
  keep it on a private network or VPN, or put HTTPS in front of it.

## Generate the project

The Xcode project is not committed; `project.yml` is the source of truth.

```sh
brew install xcodegen          # once
cd ios/SEVLabeler
xcodegen generate              # writes SEVLabeler.xcodeproj
open SEVLabeler.xcodeproj
```

`project.yml` references `Vendor/WebRTC.xcframework` and the local package
`../SEVSchema`. Build the framework first, or the link step fails.

## Signing and identifiers

All identifiers in `project.yml` are placeholders:

| Setting | Placeholder | Set it to |
|---------|-------------|-----------|
| `DEVELOPMENT_TEAM` | `""` | Your team ID, or choose a team in Xcode under Signing & Capabilities |
| `PRODUCT_BUNDLE_IDENTIFIER` (app) | `com.example.swiftedgevision.labeler` | A bundle ID you own |
| `PRODUCT_BUNDLE_IDENTIFIER` (tests) | `com.example.swiftedgevision.labeler.tests` | Your app ID plus `.tests` |
| `options.bundleIdPrefix` | `com.example.swiftedgevision` | Your prefix |

The app uses no entitlements: no app groups, keychain sharing, associated
domains or push notifications. The token is stored in the app's own default
Keychain access group, which needs no entitlement. There is no Firebase or APNs configuration, and
none is needed. Alerts reach the phone through ntfy, configured in the
notifier, not through this app.

## Backend address

Open the **Live** or **Zones** tab and tap the gear button to enter the
dashboard backend's origin, for example `http://10.0.0.20:8080` (the port the
compose file publishes by default) or `https://gateway.example:8443` behind a
TLS proxy. The address is stored in `UserDefaults` on the phone. Rules:

- Enter an origin only: scheme, host and optional port. No path, query,
  fragment, user name, password or token.
- HTTPS works for any host.
- Plain HTTP is allowed only for local and private addresses: `localhost`,
  `*.local`, single-label host names, `10/8`, `172.16/12`, `192.168/16`,
  `127/8`, `169.254/16`, `100.64/10` (carrier-grade NAT, used by some VPNs),
  and IPv6 loopback, unique-local and link-local. `Info.plist` has matching
  App Transport Security exceptions.

For development you can prefill the address in Debug builds by setting
`SEV_DEFAULT_GATEWAY_ORIGIN` under `settings.configs.Debug` in `project.yml`.
Keep the Release value empty; a unit test checks that it is.

## Token

The backend accepts the app only when it runs with `AUTH_MODE=token`. On the
backend host, generate a token, set it, and publish the port on the network the
phone uses (see `dashboard/README.md`):

```sh
openssl rand -hex 32            # becomes DASHBOARD_TOKEN
# in the dashboard's environment:
#   AUTH_MODE=token
#   DASHBOARD_TOKEN=<the value above>
#   DASHBOARD_PUBLISH_ADDR=0.0.0.0
```

In the app, open the same gear sheet and paste the value into **Token**. The
token must be 32 to 256 printable ASCII characters without spaces, the same
rule the backend applies.

- It is stored in the Keychain (`AfterFirstUnlockThisDeviceOnly`, not synced,
  not in backups that restore to another device), keyed by the backend origin.
  It is never written to `UserDefaults` and never shown again; leave the field
  empty to keep it, or use **Remove saved token**.
- Changing the backend address deletes the old address's token. Enter it again
  for the new address.
- It travels only as an `Authorization: Bearer` header, and only to the
  configured origin (same scheme, host and port): REST calls, the detection
  event stream, WHEP signaling, clip downloads, the zone baseline image and the
  zone save. A redirect to any other origin is refused, and a request to another
  origin has its `Authorization` header removed.
- The app never puts the token in a URL. The backend also accepts an
  `access_token` query parameter; the app does not use it, because everything it
  loads goes through `URLSession` (clips are downloaded, then played from the
  protected local cache).
- With a token set, partial clip downloads are resumed from memory only, since
  iOS resume data contains the original request headers.
- The token is redacted from client diagnostics before they are sent, and its
  `description`, `debugDescription` and mirror are redacted so logging the
  configuration cannot print it.

A `401` answer is shown as **Token missing or wrong** in the inbox, Live, Zones,
clip playback and review sync, and retries stop until the token is fixed.

## Live video

Live video is **not available with the public backend yet.** The app plays
live video only through a TURN relay (`iceTransportPolicy = relay`), and the
relay path that issues TURN credentials and answers WHEP is not part of this
repository. The public backend reports `native_live` as disabled in its
bootstrap and answers `GET /api/v1/live/turn-credentials` and
`POST /api/v1/live/whep` with a typed `503 native_live_unavailable`. The Live
tab reads the bootstrap capability and shows "Live video is not available from
this backend" without trying to connect; if signaling still answers with that
typed `503`, the connection loop stops instead of retrying. A backend that
reports `native_live` as enabled and `ready` gets the WebRTC path unchanged.

Events, clips and zones do not depend on live video.

## Bootstrap

On connect the app reads `GET /api/v1/bootstrap` and turns on each feature only
if the backend reports that capability as `enabled` and `ready` with a
compatible schema version. Changing the origin drops the previous session, its
visible events and its clip cache. The local feedback and inbox-discard queues
are kept, because the app assumes one installation reachable at several
addresses (for example LAN and VPN).

## Endpoints the app calls

All paths are relative to the configured origin, and every request carries
`Authorization: Bearer <token>` when a token is set. Request and response bodies
carry a `schema` field with a `swift-edge-vision.<name>/v<N>` identifier.

| Method | Path | Used for | Schema(s) |
|--------|------|----------|-----------|
| GET | `/api/v1/bootstrap` | Capabilities (`events`, `event_clip`, `feedback`, `inbox_dispositions`, `native_live`), limits, versions | `bootstrap/v1` |
| GET | `/api/v1/events?limit=<n>&alert_only=true` | Newest page of alert events | `event-page/v1`, `event-summary/v1` |
| GET | `/api/v1/events/{event_key}?context_before_s=120&context_after_s=120` | Event detail and surrounding timeline | `event-detail/v1` |
| GET | `playback_url` from the event, e.g. `/api/v1/events/{event_key}/clip` | Clip download; must be same-origin | (MP4 body) |
| PUT | `/api/v1/feedback/{operation_id}` | Idempotent review write, strong `ETag` in the response | `feedback/v1`, `feedback-resource/v1` |
| GET | `/api/v1/inbox/dispositions` | Events discarded from the inbox | `inbox-disposition-list/v1` |
| PUT | `/api/v1/inbox/dispositions/{operation_id}` | Idempotent discard | `inbox-disposition/v1`, `inbox-disposition-resource/v1` |
| POST | `/api/v1/client-diagnostics` | Fire-and-forget clip failure note | `client-diagnostic/v1` |
| GET | `/api/v1/live/turn-credentials` | Relay mode only: short-lived TURN credentials and relay policy; must be `no-store`. The public backend never offers relay mode and always answers `503 native_live_unavailable`; in direct mode the app must not call it | `turn-credentials/v1` |
| POST | `/api/v1/live/whep` | WHEP offer (`application/sdp`), expects `201` with the SDP answer; `X-SEV-Stream-Epoch` is optional. The public backend serves it when `native_live` reports `mode: direct` (LAN only, see `dashboard/README.md`, "Native live video") and otherwise answers `503 native_live_unavailable` | |
| GET | `/detector/api/detections/stream` | Detector frames as Server-Sent Events | `detection-frame/v2` |
| GET | `/zones/spec.json` | Current zone spec with a strong `ETag` | `zone-spec/v1` |
| PUT | `/zones/spec.json` | Save the zone spec with `If-Match` | `zone-spec/v1` |
| GET | `/zones/status` | Detector and notifier acknowledgement of the zone revision | |
| GET | `/zones/baseline.jpg[?fresh=1]` | Camera still to draw zones on | (JPEG body) |
| GET | `/detector/api/zones/registration` | Scene registration report (camera shift) | |
| POST | `/detector/api/zones/registration/sample` | Ask the detector for a fresh registration sample | |
| (any) | error responses | Typed errors | `error/v1` |

The response header `X-SEV-Stream-Epoch` carries the relay's stream epoch,
which the app uses to line detector boxes up with the video. Stock go2rtc
does not send it; without it the video still plays and the app hides the
boxes rather than draw them on the wrong frame.

Errors are typed and every surface fails closed: missing capabilities leave a
feature visibly unavailable rather than guessing, malformed optional evidence
does not hide the base event, and a review is never shown as synced until the
backend returns the matching resource.

## Demo mode

Debug builds launched with the `--demo-fixtures` argument (Xcode: Product >
Scheme > Edit Scheme > Run > Arguments) show the synthetic events in
`Fixtures/` with a permanent **DEMO DATA** banner. Demo reviews go to a separate
local queue that is never synced. Release builds exclude the fixture files.

## Tests

After generating the project and adding the framework:

```sh
xcodebuild test \
  -project SEVLabeler.xcodeproj \
  -scheme SEVLabeler \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  CODE_SIGNING_ALLOWED=NO
```

Use any iPhone simulator you have installed. The tests need no signing and no
backend, and they use an in-memory token store, never the Keychain.

The `SEVSchema` package tests run anywhere Swift 6.2 runs, including Linux:

```sh
cd ios/SEVSchema && swift test
```

On a Mac, run them with Xcode's toolchain (`xcrun swift test`) if another
Swift toolchain comes first on your `PATH`. A standalone toolchain older than
Xcode's cannot load Xcode's `Testing` module and the build fails with errors
about `Testing.swiftmodule`.

## Dependencies

| Dependency | How it is used | License |
|------------|----------------|---------|
| WebRTC (`WebRTC.xcframework`, built from source by you) | Live video | BSD-3-Clause; its `LICENSE.md` lists the bundled third-party code, all under permissive licenses |
| `SEVSchema` (`../SEVSchema`, this repository) | `ZoneSpec` types | Apache-2.0 |

Everything else is Apple system frameworks (SwiftUI, UIKit, Observation,
AVFoundation, AVKit, MetalKit, CoreImage, CryptoKit, Network, OSLog, Security). There are no Swift
Package Manager dependencies from outside this repository.

## What has been verified

This copy of the app was prepared on Linux and then built and tested on a Mac
with **Xcode 27.2** (Swift 6.4.2, macOS 27.3), for the iOS simulator only,
without code signing:

- The `SEVLabeler` app and the `SEVLabelerTests` target build in Debug, and the
  app builds in Release, for the iOS simulator (`CODE_SIGNING_ALLOWED=NO`), with
  `WebRTC.xcframework` at the reference revision (`Vendor/verify.sh` passed
  with the reference hashes).
- All 146 unit tests in 14 suites pass on an iPhone 15 simulator running
  iOS 17.5 (the deployment target's major version). This includes the tests
  for the token, the redirect policy, redaction, the in-memory token store,
  native-live availability and the rewritten synthetic fixtures; none needed
  changes.
- The `SEVSchema` package's 4 tests pass with `xcrun swift test` on macOS
  (Xcode 27.2), and earlier with Swift 6.2.3 on Linux.
- The first Xcode build found one problem: Swift 6.4.2 crashed while compiling
  the `async` form of the redirect delegate method in `GatewayRedirectGuard`.
  It now implements the completion-handler form of the same method, which has
  the same behavior.

The overlay shader `OverlayShaders.metal` has **not** been compiled: the build
Mac had no Metal Toolchain, so these builds left the shader out
(`EXCLUDED_SOURCE_FILE_NAMES=OverlayShaders.metal`). No test loads it.

## What has not been verified

- **A phone.** The app has not run on a device, and no device build has been
  signed. The bundle IDs are placeholders and the team is empty. Simulator
  builds do not need a team; device builds do.
- **Running the app.** The app has only been launched as the unit tests' host
  app. No screen has been checked by hand, and the demo mode has not been
  tried.
- **The real Keychain.** Unit tests use an in-memory token store.
  `KeychainGatewayTokenStore` compiles but has never saved or read a token.
- **Redirects through `URLSession`.** The tests check the redirect policy and
  that the guard is the session's delegate, but no test follows a real
  redirect.
- **Live video and the shader.** WebRTC links, but no live session has been
  started, and the Metal shader has not been compiled (see above).
- **Schema identifiers.** The app expects `swift-edge-vision.*` schema strings.
  A backend that still emits other identifiers will be reported as
  incompatible at bootstrap.
- **Against the public backend.** No request from this app has been made to the
  public `dashboard/` backend. The paths in the endpoint table match its routes
  as read from its source, and the events endpoints need its `MOBILE_*`
  settings.
