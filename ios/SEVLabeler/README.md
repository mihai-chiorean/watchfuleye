# SEVLabeler: iPhone app

A SwiftUI iPhone app for the swift-edge-vision pipeline. It does three things:

- **Events.** A review inbox of alert events with their clips, the notifier's
  state-machine evidence, the optional text description, and the surrounding
  events. For each event you can record a quick review label (was the alert
  correct, what happened, how good the clip and description were). Reviews are
  written to a protected local queue first and synced to the backend later.
- **Live.** Live video over WebRTC, with detector boxes drawn only on the exact
  video frame they were computed for. If the frame identity cannot be proven,
  the video stays up and the boxes are cleared.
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
| `Core/Gateway/` | Backend origin validation and settings |
| `Core/LiveOverlay/` | WHEP signaling, the WebRTC peer, and the Metal view that draws video and boxes together |
| `Core/Operations/` | Detection stream, zone spec loading and saving, registration reports |
| `Core/Persistence/`, `Core/Sync/` | Local feedback queue, zone drafts, the serialized feedback sync engine |
| `Features/` | SwiftUI screens: inbox, event detail, quick review, live, zones |
| `Fixtures/` | Synthetic sample events for the Debug-only demo mode, and a synthetic zone spec for tests |
| `Tests/` | Swift Testing unit tests |
| `Vendor/` | Instructions and a check script for `WebRTC.xcframework` (the binary is not committed) |
| `../SEVSchema/` | Swift package with the `ZoneSpec` Codable types, shared with the tests |

Internal type names use the `SEV` prefix, like the rest of the repository. The
app's display name is "Edge Vision".

## Requirements

- A Mac with Xcode 26 or later (the reference build used Xcode 26.6 and the
  iOS 26.5 SDK). The app targets iOS 17.0, iPhone only.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) to generate the Xcode
  project from `project.yml`.
- `WebRTC.xcframework`, built by you; see [Vendor/README.md](Vendor/README.md).
- An Apple developer account for signing, if you want to run on a phone.
- A running dashboard backend (`dashboard/`) reachable from the phone. The
  backend has no app-level login: keep it on a private network or VPN, or put
  it behind HTTPS with access control of your own.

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
domains or push notifications. There is no Firebase or APNs configuration, and
none is needed. Alerts reach the phone through ntfy, configured in the
notifier, not through this app.

## Backend address

Open the **Live** or **Zones** tab and tap the gear button to enter the
dashboard backend's origin, for example `https://gateway.example:8443` or
`http://10.0.0.20:8002`. The value is stored in `UserDefaults` on the phone.
Rules:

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

On connect the app reads `GET /api/v1/bootstrap` and turns on each feature only
if the backend reports that capability as `enabled` and `ready` with a
compatible schema version. Changing the origin drops the previous session, its
visible events and its clip cache. The local feedback and inbox-discard queues
are kept, because the app assumes one installation reachable at several
addresses (for example LAN and VPN).

## Endpoints the app calls

All paths are relative to the configured origin. Request and response bodies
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
| GET | `/api/v1/live/turn-credentials` | Short-lived TURN credentials and relay policy; must be `no-store` | `turn-credentials/v1` |
| POST | `/api/v1/live/whep` | WHEP offer (`application/sdp`), expects `201` with the SDP answer and an `X-SEV-Stream-Epoch` header | |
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
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

The `SEVSchema` package tests run anywhere Swift 6.2 runs, including Linux:

```sh
cd ios/SEVSchema && swift test
```

## Dependencies

| Dependency | How it is used | License |
|------------|----------------|---------|
| WebRTC (`WebRTC.xcframework`, built from source by you) | Live video | BSD-3-Clause; its `LICENSE.md` lists the bundled third-party code, all under permissive licenses |
| `SEVSchema` (`../SEVSchema`, this repository) | `ZoneSpec` types | Apache-2.0 |

Everything else is Apple system frameworks (SwiftUI, UIKit, Observation,
AVFoundation, AVKit, MetalKit, CoreImage, CryptoKit, Network, OSLog). There are no Swift
Package Manager dependencies from outside this repository.

## What has not been verified

This copy of the app was prepared on Linux. After the export, it has **not**
been built, tested or run in Xcode, on a simulator or on a phone. The
`SEVSchema` package was built and its tests passed with Swift 6.2.3 on Linux.
Things most likely to need attention on a first build:

- **Renames.** Targets, the module, the scheme and several types were renamed
  to the `SEV` prefix with a text replacement (`SEVLabeler`, `SEVLabelerTests`,
  `SEVSchema`, `SEVLabelerApp`). A missed reference shows up as an unresolved
  name or a failed `@testable import`.
- **WebRTC.** The framework is not in the repository. Without it the project
  generates but does not link.
- **Signing.** The bundle IDs are placeholders and the team is empty. Simulator
  builds do not need a team; device builds do.
- **Schema identifiers.** The app expects `swift-edge-vision.*` schema strings.
  A backend that still emits other identifiers will be reported as
  incompatible at bootstrap.
- **Test fixtures.** The sample events and the zone spec were replaced with
  synthetic data, and test expectations were updated to match without being
  run.
