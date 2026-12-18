internal import SwiftUI

enum AppPalette {
  static let background = Color(red: 0.035, green: 0.047, blue: 0.055)
  static let surface = Color(red: 0.075, green: 0.090, blue: 0.100)
  static let raised = Color(red: 0.105, green: 0.125, blue: 0.135)
  static let line = Color.white.opacity(0.10)
  static let ink = Color(red: 0.94, green: 0.95, blue: 0.93)
  static let muted = Color(red: 0.62, green: 0.66, blue: 0.65)
  static let signal = Color(red: 1.0, green: 0.52, blue: 0.20)
  static let teal = Color(red: 0.28, green: 0.78, blue: 0.72)
  static let warning = Color(red: 0.98, green: 0.75, blue: 0.27)
  static let danger = Color(red: 0.96, green: 0.38, blue: 0.34)
}

struct SectionCard<Content: View>: View {
  let title: String
  let eyebrow: String?
  @ViewBuilder let content: Content

  init(
    _ title: String,
    eyebrow: String? = nil,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.eyebrow = eyebrow
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 3) {
        if let eyebrow {
          Text(eyebrow.uppercased())
            .font(.caption2.weight(.bold))
            .tracking(1.2)
            .foregroundStyle(AppPalette.signal)
        }
        Text(title)
          .font(.headline)
          .foregroundStyle(AppPalette.ink)
      }
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .stroke(AppPalette.line, lineWidth: 1)
    }
  }
}

struct StatusPill: View {
  let text: String
  let color: Color
  var systemImage: String?

  var body: some View {
    HStack(spacing: 5) {
      if let systemImage {
        Image(systemName: systemImage)
          .font(.caption2.weight(.bold))
      }
      Text(text)
        .font(.caption.weight(.semibold))
        .lineLimit(1)
    }
    .foregroundStyle(color)
    .padding(.horizontal, 9)
    .padding(.vertical, 6)
    .background(color.opacity(0.13), in: Capsule())
  }
}

struct DemoDataDisclosure: View {
  var body: some View {
    Label(
      "DEMO DATA — sample incidents; reviews stay only on this phone",
      systemImage: "shippingbox.fill"
    )
      .font(.caption.weight(.bold))
      .foregroundStyle(Color.black)
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .frame(maxWidth: .infinity)
      .background(AppPalette.warning)
      .accessibilityLabel("Demo data. Sample incidents. Reviews stay only on this phone.")
  }
}

struct MetricCell: View {
  let label: String
  let value: String
  var accent: Color = AppPalette.ink

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label.uppercased())
        .font(.caption2.weight(.semibold))
        .tracking(0.7)
        .foregroundStyle(AppPalette.muted)
      Text(value)
        .font(.subheadline.monospacedDigit().weight(.semibold))
        .foregroundStyle(accent)
        .lineLimit(2)
        .minimumScaleFactor(0.8)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
  }
}

extension View {
  func sevBackground() -> some View {
    background(AppPalette.background.ignoresSafeArea())
      .preferredColorScheme(.dark)
  }
  @ViewBuilder
  func demoDataDisclosure(isPresented: Bool) -> some View {
    if isPresented {
      safeAreaInset(edge: .top, spacing: 0) {
        DemoDataDisclosure()
      }
    } else {
      self
    }
  }
}

extension EventCategory {
  var displayName: String {
    switch self {
    case .interaction: "Interaction"
    case .presence: "Presence"
    case .departureReturn: "Departure / return"
    case .cameraFeed: "Camera feed"
    case .cameraScene: "Camera scene"
    case .other: "Other"
    case .unknown(let value): value.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }

  var symbol: String {
    switch self {
    case .interaction: "hand.raised.fingers.spread.fill"
    case .presence: "person.fill.viewfinder"
    case .departureReturn: "arrow.right.circle.fill"
    case .cameraFeed, .cameraScene: "video.slash.fill"
    case .other, .unknown: "waveform.path.ecg"
    }
  }

  var tint: Color {
    switch self {
    case .interaction: AppPalette.signal
    case .presence: AppPalette.teal
    case .departureReturn: AppPalette.warning
    case .cameraFeed, .cameraScene: AppPalette.danger
    case .other, .unknown: AppPalette.muted
    }
  }
}

extension EventSummary {
  var displayTitle: String {
    switch alert {
    case "interaction_observed": "Interaction observed"
    case "person_at_bike": "Person at motorcycle"
    case "camera_down": "Camera feed lost"
    case "camera_restored": "Camera feed restored"
    case nil where kind == .gone: "Motorcycle gone"
    case let value?: value.replacingOccurrences(of: "_", with: " ").capitalized
    default: "Event"
    }
  }

  var occurrenceText: String {
    guard let date = occurredAt.date else { return occurredAt.rawValue }
    return date.formatted(date: .abbreviated, time: .shortened)
  }

  var shortTimeText: String {
    guard let date = occurredAt.date else { return occurredAt.rawValue }
    return date.formatted(date: .omitted, time: .shortened)
  }
}

extension OccurrenceQuality {
  var displayName: String {
    switch self {
    case .exact: "Exact time"
    case .legacyFallback: "Time reconstructed"
    case .unknown(let value): "Time quality: \(value)"
    }
  }
}

extension LabelCertainty {
  var displayName: String {
    switch self {
    case .sure: "Sure"
    case .unsure: "Unsure"
    case .unknown(let value): value.capitalized
    }
  }
}

extension DescriptionStatus {
  var displayName: String {
    switch self {
    case .pending: "Description pending"
    case .ready: "Description ready"
    case .unavailable: "No description"
    case .unknown(let value): value
    }
  }
}

extension ClipStatus {
  var displayName: String {
    switch self {
    case .pending: "Clip pending"
    case .ready: "Clip ready"
    case .missing: "Clip missing"
    case .partial: "Clip up to alert"
    case .gap: "Recording gap"
    case .unknown(let value): value
    }
  }

  var symbol: String {
    switch self {
    case .ready: "play.circle.fill"
    case .pending: "clock.fill"
    case .partial: "circle.lefthalf.filled"
    case .missing, .gap: "video.slash.fill"
    case .unknown: "questionmark.circle.fill"
    }
  }
}

extension HumanReviewStatus {
  var displayName: String {
    switch self {
    case .needsReview: "Needs review"
    case .reviewed: "Reviewed"
    case .conflict: "Conflict"
    case .unknown(let value): value
    }
  }
}

extension PendingFeedback {
  var statusDisplayName: String {
    switch state {
    case .pending: "Saved locally"
    case .syncing: "Syncing"
    case .synced: "Reviewed"
    case .conflict: "Conflict"
    case .failed: (lastFailure?.retryable ?? true) ? "Will retry" : "Needs attention"
    }
  }

  var statusSymbol: String {
    switch state {
    case .pending: "tray.and.arrow.up.fill"
    case .syncing: "arrow.triangle.2.circlepath"
    case .synced: "checkmark.circle.fill"
    case .conflict: "arrow.triangle.branch"
    case .failed:
      (lastFailure?.retryable ?? true)
        ? "wifi.exclamationmark" : "exclamationmark.triangle.fill"
    }
  }

  var statusTint: Color {
    switch state {
    case .pending, .syncing: AppPalette.warning
    case .synced: AppPalette.teal
    case .conflict: AppPalette.danger
    case .failed: (lastFailure?.retryable ?? true) ? AppPalette.warning : AppPalette.danger
    }
  }

  var requiresUserAttention: Bool {
    state == .conflict || (state == .failed && lastFailure?.retryable == false)
  }

  var failureDisplayMessage: String? {
    guard state == .failed, let lastFailure else { return nil }
    return switch lastFailure.kind {
    case .connection:
      lastFailure.retryable
        ? "The review is safe on this phone and will retry when the gateway is reachable."
        : "The connection request was rejected. Automatic retries are paused."
    case .gatewayUnavailable:
      lastFailure.retryable
        ? "The review is safe on this phone and will retry after the gateway recovers."
        : "The gateway rejected retrying this operation. The review remains local."
    case .authentication:
      "Token missing or wrong: the backend answered 401. Enter its token in the backend settings; automatic retries are paused."
    case .forbidden: "The gateway refused this write. Automatic retries are paused."
    case .validation:
      "The gateway rejected this review. Reopen it, check the fields, and save a new attempt."
    case .taxonomyVersion: "This review needs a compatible app taxonomy before it can sync."
    case .protocolViolation:
      "The gateway response could not be verified, so the review remains local."
    case .unknown:
      lastFailure.retryable
        ? "The review remains local and will retry."
        : "The review remains local and needs attention before retrying."
    }
  }
}

extension FSMEvidenceQuality {
  var displayName: String {
    switch self {
    case .captured: "Captured"
    case .reconstructed: "Reconstructed"
    case .unavailable: "Unavailable"
    case .unknown(let value): value
    }
  }

  var tint: Color {
    switch self {
    case .captured: AppPalette.teal
    case .reconstructed: AppPalette.warning
    case .unavailable: AppPalette.danger
    case .unknown: AppPalette.muted
    }
  }
}

extension ShouldAlert {
  var displayName: String {
    switch self {
    case .yes: "Yes"
    case .no: "No"
    case .unsure: "Unsure"
    case .unknown(let value): value
    }
  }
}

extension ObservedEventType {
  var displayName: String {
    switch self {
    case .walkedPast: "Walked past"
    case .nearMotorcycle: "Near motorcycle"
    case .contactedMotorcycle: "Contacted motorcycle"
    case .coverRemoved: "Cover removed"
    case .coverReplaced: "Cover replaced"
    case .mounted: "Mounted"
    case .motorcycleDeparted: "Motorcycle departed"
    case .motorcycleReturned: "Motorcycle returned"
    case .vehiclePassed: "Vehicle passed"
    case .lightWeatherCameraChange: "Light / camera change"
    case .other: "Other"
    case .cannotTell: "Cannot tell"
    case .unknown(let value): value
    }
  }
}

extension MotorcycleState {
  var displayName: String {
    switch self {
    case .covered: "Covered"
    case .uncovered: "Uncovered"
    case .absent: "Absent"
    case .unknownState: "Unknown"
    case .unknown(let value): value
    }
  }
}

extension SystemEventCorrectness {
  var displayName: String {
    switch self {
    case .correct: "Correct"
    case .partlyCorrect: "Partly correct"
    case .incorrect: "Incorrect"
    case .notApplicable: "Not applicable"
    case .unknown(let value): value
    }
  }
}

extension ClipAssessment {
  var displayName: String {
    switch self {
    case .good: "Good"
    case .wrong: "Wrong"
    case .partial: "Partial"
    case .missing: "Missing"
    case .notApplicable: "N/A"
    case .unknown(let value): value
    }
  }
}

extension DescriptionAssessment {
  var displayName: String {
    switch self {
    case .accurate: "Accurate"
    case .partlyAccurate: "Partly accurate"
    case .wrong: "Wrong"
    case .notApplicable: "N/A"
    case .unknown(let value): value
    }
  }
}
