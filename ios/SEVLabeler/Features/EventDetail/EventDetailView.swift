internal import AVKit
internal import Foundation
internal import SwiftUI

struct EventDetailView: View {
  let record: EventRecord
  let model: AppModel
  var focusOnFSM = false
  var showsReviewButton = true

  @State private var showingReview = false
  @State private var diagnosticsExpanded = false

  private var displayedRecord: EventRecord { model.event(for: record.id) ?? record }
  private var detail: EventDetail { displayedRecord.detail }
  private var event: EventSummary { detail.event }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          hero
          if displayedRecord.detailAvailability == .notRequested {
            detailLoadingBanner
          } else if displayedRecord.detailAvailability == .unavailable {
            detailUnavailableBanner
          }
          clipSection
          descriptionSection
          if let interaction = detail.interactionEvidence {
            interactionSection(interaction)
          }
          fsmSection
            .id("fsm-evidence")
          timelineSection
          diagnosticsSection
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 100)
      }
      .task {
        await model.loadEventDetail(for: record.id)
        guard focusOnFSM else { return }
        do {
          try await Task.sleep(for: .milliseconds(450))
          try Task.checkCancellation()
          withAnimation(.easeInOut(duration: 0.35)) {
            proxy.scrollTo("fsm-evidence", anchor: .top)
          }
        } catch is CancellationError {
          return
        } catch {
          return
        }
      }
    }
    .navigationTitle("Event detail")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(AppPalette.background, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .safeAreaInset(edge: .bottom) {
      if showsReviewButton {
        reviewButton
      }
    }
    .sheet(isPresented: $showingReview) {
      QuickReviewView(record: displayedRecord, model: model)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
  }

  private var hero: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        StatusPill(
          text: event.category.displayName, color: event.category.tint,
          systemImage: event.category.symbol)
        Spacer()
        Text(event.occurrenceText)
          .font(.subheadline.monospacedDigit().weight(.semibold))
          .foregroundStyle(AppPalette.muted)
      }
      Text(event.displayTitle)
        .font(.system(size: 32, weight: .bold, design: .rounded))
        .foregroundStyle(AppPalette.ink)
      HStack(spacing: 8) {
        Image(
          systemName: event.occurrenceQuality == .exact
            ? "clock.badge.checkmark.fill" : "clock.badge.questionmark.fill")
        Text(event.occurrenceQuality.displayName)
        Text("•")
        Text("rev \(event.revision)")
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(event.occurrenceQuality == .exact ? AppPalette.teal : AppPalette.warning)
    }
    .padding(.top, 12)
  }

  private var clipSection: some View {
    SectionCard("Clip", eyebrow: event.clip.status.displayName) {
      ProtectedClipView(event: event, model: model)
        .frame(height: 176)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 15, style: .continuous)
            .stroke(AppPalette.line)
        }
    }
  }

  private var detailUnavailableBanner: some View {
    Label(
      "The base event loaded, but evidence, timeline, and raw detail could not be refreshed. Retry from the inbox; no values were reconstructed to fill the gap.",
      systemImage: "doc.badge.ellipsis"
    )
    .font(.caption)
    .foregroundStyle(AppPalette.warning)
    .padding(13)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
  }

  private var detailLoadingBanner: some View {
    HStack(spacing: 10) {
      ProgressView().tint(AppPalette.signal)
      Text("Loading event-time evidence…")
        .font(.caption.weight(.semibold))
        .foregroundStyle(AppPalette.muted)
    }
    .padding(13)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 14))
  }

  private var descriptionSection: some View {
    SectionCard("Neutral description", eyebrow: "VLM assessment") {
      Text(event.description.text ?? "No description is available for this event.")
        .font(.body)
        .foregroundStyle(event.description.text == nil ? AppPalette.muted : AppPalette.ink)
        .fixedSize(horizontal: false, vertical: true)

      if let assessment = event.description.assessment {
        Divider().overlay(AppPalette.line)
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text("Tamper assessment")
              .font(.caption)
              .foregroundStyle(AppPalette.muted)
            Text(
              assessment.tamperLabel.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppPalette.ink)
          }
          Spacer()
          if let probability = assessment.tamperProbability {
            Text(probability, format: .percent.precision(.fractionLength(0)))
              .font(.title3.monospacedDigit().bold())
              .foregroundStyle(AppPalette.warning)
          }
        }
        ForEach(assessment.evidence, id: \.self) { evidence in
          Label(evidence, systemImage: "circle.fill")
            .font(.caption)
            .foregroundStyle(AppPalette.muted)
            .symbolRenderingMode(.monochrome)
        }
      }

      HStack {
        Text("Verifier")
          .font(.caption)
          .foregroundStyle(AppPalette.muted)
        Spacer()
        StatusPill(
          text: event.description.verifier.rawValue.replacingOccurrences(of: "_", with: " ")
            .capitalized,
          color: event.description.verifier == .supported ? AppPalette.teal : AppPalette.muted,
          systemImage: "checkmark.seal.fill"
        )
      }
    }
  }

  private func interactionSection(_ evidence: InteractionEvidence) -> some View {
    SectionCard("Why policy fired", eyebrow: "Deterministic evidence") {
      evidenceRow(
        "Proximity",
        value:
          "\(evidence.temporal.nearSeconds.formatted(.number.precision(.fractionLength(1)))) s · \(evidence.proximity.sampleCount) samples",
        passed: evidence.proximity.observed
      )
      evidenceRow(
        "Bike motion",
        value:
          "max move \(evidence.motionOrDeparture.maximumNormalizedMove.formatted(.number.precision(.fractionLength(2))))",
        passed: evidence.motionOrDeparture.motionObserved
      )
      evidenceRow(
        "Bike / cover change",
        value:
          "\(evidence.localBikeOrCoverChange.classBefore) → \(evidence.localBikeOrCoverChange.classAfter)",
        passed: evidence.localBikeOrCoverChange.observed
      )
      evidenceRow(
        "Sustained departure",
        value: evidence.motionOrDeparture.departed ? "Observed" : "Not observed",
        passed: evidence.motionOrDeparture.departed
      )

      Divider().overlay(AppPalette.line)
      Text("Decision basis")
        .font(.caption.weight(.semibold))
        .foregroundStyle(AppPalette.muted)
      Text(evidence.decisionBasis.map(\.rawValue).joined(separator: " · "))
        .font(.caption.monospaced())
        .foregroundStyle(AppPalette.ink.opacity(0.85))

      Label(
        "Supporting only: bent posture \(evidence.supportingOnly.bentObserved ? "observed" : "not observed"), track loss \(evidence.temporal.personTrackLost ? "observed" : "not observed")",
        systemImage: "info.circle.fill"
      )
      .font(.caption)
      .foregroundStyle(AppPalette.muted)
    }
  }

  private var fsmSection: some View {
    SectionCard("FSM at alert", eyebrow: "Event-time provenance") {
      HStack {
        StatusPill(
          text: detail.fsmEvidence.quality.displayName,
          color: detail.fsmEvidence.quality.tint,
          systemImage: detail.fsmEvidence.quality == .captured
            ? "camera.metering.center.weighted" : "clock.arrow.circlepath"
        )
        Spacer()
        if detail.fsmEvidence.quality == .reconstructed {
          Text("Context, not fact")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppPalette.warning)
        }
      }

      if detail.fsmEvidence.quality == .unavailable {
        HStack(alignment: .top, spacing: 12) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(AppPalette.danger)
          VStack(alignment: .leading, spacing: 4) {
            Text("Evidence unavailable")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(AppPalette.ink)
            Text(detail.fsmEvidence.reason ?? "No event-time FSM snapshot exists.")
              .font(.caption)
              .foregroundStyle(AppPalette.muted)
          }
        }
        .padding(12)
        .background(AppPalette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 13))
      } else {
        if let bike = detail.fsmEvidence.bike {
          machineSection("Motorcycle", snapshot: bike, tint: AppPalette.signal)
        }
        if let person = detail.fsmEvidence.person {
          machineSection("Person", snapshot: person, tint: AppPalette.teal)
        }
        if let shadow = detail.fsmEvidence.shadow {
          shadowSection(shadow)
        }
      }

      if let sha = detail.fsmEvidence.zoneSpecSHA256 {
        Divider().overlay(AppPalette.line)
        VStack(alignment: .leading, spacing: 3) {
          Text("CONFIG REVISION")
            .font(.caption2.weight(.semibold))
            .tracking(0.7)
            .foregroundStyle(AppPalette.muted)
          Text(event.stream.configRevision.isEmpty ? "Unavailable" : event.stream.configRevision)
            .font(.caption2.monospaced())
            .foregroundStyle(AppPalette.ink.opacity(0.75))
        }
        VStack(alignment: .leading, spacing: 3) {
          Text("ZONESPEC SHA-256")
            .font(.caption2.weight(.semibold))
            .tracking(0.7)
            .foregroundStyle(AppPalette.muted)
          Text(sha)
            .font(.caption2.monospaced())
            .foregroundStyle(AppPalette.ink.opacity(0.75))
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
    }
  }

  private var timelineSection: some View {
    SectionCard("Surrounding events", eyebrow: "± 2 minutes") {
      if detail.timeline.isEmpty {
        Text(
          displayedRecord.detailAvailability == .unavailable
            ? "Surrounding events could not be loaded."
            : "No surrounding events were captured."
        )
        .font(.subheadline)
        .foregroundStyle(AppPalette.muted)
      } else {
        ForEach(Array(detail.timeline.enumerated()), id: \.element.id) { index, item in
          HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
              Circle()
                .fill(item.eventKey == event.eventKey ? AppPalette.signal : item.category.tint)
                .frame(width: 10, height: 10)
              if index < detail.timeline.count - 1 {
                Rectangle()
                  .fill(AppPalette.line)
                  .frame(width: 2, height: 32)
              }
            }
            VStack(alignment: .leading, spacing: 2) {
              Text(item.label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppPalette.ink)
              Text(
                item.occurredAt.date?.formatted(date: .omitted, time: .standard)
                  ?? item.occurredAt.rawValue
              )
              .font(.caption.monospacedDigit())
              .foregroundStyle(AppPalette.muted)
            }
          }
        }
      }
    }
  }

  private var diagnosticsSection: some View {
    SectionCard("Raw diagnostics", eyebrow: "Engineering") {
      DisclosureGroup(isExpanded: $diagnosticsExpanded) {
        ScrollView(.horizontal) {
          Text(displayedRecord.rawJSON)
            .font(.caption2.monospaced())
            .foregroundStyle(AppPalette.muted)
            .textSelection(.enabled)
            .padding(.top, 10)
        }
      } label: {
        Text(
          displayedRecord.fixtureName == "gateway"
            ? "Protected diagnostics availability" : "Fixture JSON and provenance"
        )
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(AppPalette.ink)
      }
    }
  }

  private var reviewButton: some View {
    let localFeedback = model.localFeedback(for: event.eventKey)
    return Button {
      showingReview = true
    } label: {
      HStack {
        Image(systemName: localFeedback?.statusSymbol ?? "checkmark.bubble.fill")
        Text(reviewButtonTitle(localFeedback))
        Spacer()
        Image(systemName: "chevron.up")
          .font(.caption.bold())
      }
      .font(.headline)
      .padding(.vertical, 14)
      .padding(.horizontal, 18)
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(.borderedProminent)
    .tint(localFeedback?.statusTint ?? AppPalette.signal)
    .foregroundStyle(.black)
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(.ultraThinMaterial)
  }

  private func reviewButtonTitle(_ feedback: PendingFeedback?) -> String {
    guard let feedback else {
      return detail.feedback == nil ? "Quick review" : "Edit reviewed label"
    }
    return switch feedback.state {
    case .pending: "Edit saved review"
    case .syncing: "Edit syncing review"
    case .synced: "Edit reviewed label"
    case .conflict: "Resolve review conflict"
    case .failed:
      (feedback.lastFailure?.retryable ?? true)
        ? "Review waiting to retry" : "Review sync issue"
    }
  }

  private func evidenceRow(_ title: String, value: String, passed: Bool) -> some View {
    HStack(spacing: 10) {
      Image(systemName: passed ? "checkmark.circle.fill" : "minus.circle.fill")
        .foregroundStyle(passed ? AppPalette.teal : AppPalette.muted)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(AppPalette.ink)
        Text(value)
          .font(.caption.monospacedDigit())
          .foregroundStyle(AppPalette.muted)
      }
    }
  }

  private func machineSection(_ title: String, snapshot: MachineSnapshot, tint: Color) -> some View
  {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(title)
          .font(.subheadline.weight(.bold))
          .foregroundStyle(AppPalette.ink)
        Spacer()
        StatusPill(text: snapshot.state.rawValue.capitalized, color: tint)
      }
      HStack(spacing: 8) {
        MetricCell(
          label: "EMA", value: snapshot.ema.formatted(.number.precision(.fractionLength(3))),
          accent: tint)
        MetricCell(
          label: "Raw", value: snapshot.raw.formatted(.number.precision(.fractionLength(3))))
        MetricCell(label: "Sequence", value: "\(snapshot.sequence)")
      }
      Text(smootherDescription(snapshot.smoother))
        .font(.caption.monospaced())
        .foregroundStyle(AppPalette.muted)
    }
    .padding(.top, 2)
  }

  private func shadowSection(_ snapshot: ShadowMachineSnapshot) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Divider().overlay(AppPalette.line)
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("AsymmetricEMA shadow")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(AppPalette.ink)
          Text("Non-authoritative observer")
            .font(.caption)
            .foregroundStyle(AppPalette.warning)
        }
        Spacer()
        StatusPill(text: snapshot.state.rawValue.capitalized, color: AppPalette.warning)
      }
      HStack(spacing: 8) {
        MetricCell(
          label: "EMA", value: snapshot.ema.formatted(.number.precision(.fractionLength(3))),
          accent: AppPalette.warning)
        MetricCell(label: "Baseline", value: snapshot.baselineReady ? "Ready" : "Cold")
        MetricCell(label: "Episode", value: snapshot.episodeEligible ? "Eligible" : "Ineligible")
      }
      Text(smootherDescription(snapshot.smoother))
        .font(.caption.monospaced())
        .foregroundStyle(AppPalette.muted)
    }
  }

  private func smootherDescription(_ smoother: Smoother) -> String {
    switch smoother.kind {
    case .ema:
      "EMA · α \(smoother.alpha?.formatted(.number.precision(.fractionLength(2))) ?? "—")"
    case .timeAwareEMA:
      "Time-aware EMA · τ \(smoother.tauSeconds?.formatted(.number.precision(.fractionLength(1))) ?? "—") s"
    case .asymmetricEMA:
      "AsymmetricEMA · attack \(smoother.attackAlpha?.formatted(.number.precision(.fractionLength(2))) ?? "—") · release \(smoother.releaseAlpha?.formatted(.number.precision(.fractionLength(2))) ?? "—")"
    case .unknown(let value):
      value
    }
  }
}

@MainActor
private struct ProtectedClipView: View {
  let event: EventSummary
  let model: AppModel

  @State private var player: AVPlayer?
  @State private var playerItem: AVPlayerItem?
  @State private var phase: Phase = .idle
  @State private var loadRequest = 0
  // Opening an event starts its clip; Cancel is the opt-out.
  @State private var shouldLoad = true
  @State private var clearCacheBeforeRetry = false
  @State private var evictCachedClipBeforeRetry = false
  @State private var loadedTaskID: String?
  @State private var isFullScreen = false

  private var clipTaskID: String { "\(loadRequest)-\(model.clipConfigurationGeneration)" }

  var body: some View {
    ZStack {
      LinearGradient(
        colors: [Color.black.opacity(0.95), event.category.tint.opacity(0.18)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )

      if let player, let playerItem {
        Group {
          // One AVPlayer renders in one place: the inline player steps aside
          // while the full-screen cover shows it.
          if isFullScreen {
            Color.black
          } else {
            FullScreenCapablePlayer(player: player)
          }
        }
        .onReceive(playerItem.publisher(for: \.status)) { status in
          playerItemDidFail(status)
        }
        .overlay(alignment: .topTrailing) {
          if !isFullScreen {
            Button {
              isFullScreen = true
            } label: {
              Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(8)
                .background(.black.opacity(0.55), in: Circle())
            }
            .padding(8)
            .accessibilityLabel("Play clip full screen")
          }
        }
      } else {
        placeholder
      }
    }
    .fullScreenCover(isPresented: $isFullScreen) {
      if let player {
        FullScreenClipPlayer(player: player)
      }
    }
    .task(id: clipTaskID) {
      guard model.supportsClipPlayback,
        event.clip.status == .ready || event.clip.status == .partial,
        shouldLoad
      else { return }
      // The detail is a LazyVStack, so scrolling the clip away and back re-runs
      // this task; keep the loaded player instead of restarting the clip.
      if player != nil, loadedTaskID == clipTaskID { return }

      phase = .loading
      do {
        if clearCacheBeforeRetry {
          try await model.clearClipCache()
          clearCacheBeforeRetry = false
        }
        if evictCachedClipBeforeRetry {
          // The player rejected the cached file; replaying it would fail the
          // same way, so the retry downloads it again.
          try await model.evictClip(for: event)
          evictCachedClipBeforeRetry = false
        }
        let localURL = try await model.localClip(for: event)
        try Task.checkCancellation()
        let item = AVPlayerItem(url: localURL)
        playerItem = item
        let newPlayer = AVPlayer(playerItem: item)
        // Auto-play starts muted so opening an event never interrupts other
        // audio; the player controls unmute it.
        newPlayer.isMuted = true
        player = newPlayer
        loadedTaskID = clipTaskID
        phase = .ready
        newPlayer.play()
      } catch is CancellationError {
        return
      } catch {
        let specificReason = ClipFailureDescription.line(for: error)
        phase = .failed(ClipFailureReason.classify(error), specificReason: specificReason)
        model.reportClipFailure(
          kind: "clip_failed",
          eventKey: event.eventKey,
          reason: ClipFailureDescription.slug(for: error),
          detail: specificReason
        )
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)
    ) { notification in
      guard let failedItem = notification.object as? AVPlayerItem,
        failedItem === player?.currentItem
      else { return }
      playerItemDidFail(.failed)
    }
  }

  private func playerItemDidFail(_ status: AVPlayerItem.Status) {
    guard status == .failed, phase.failure == nil else { return }
    player?.pause()
    player = nil
    evictCachedClipBeforeRetry = true
    let specificReason = ClipFailureDescription.playerItemLine(for: playerItem?.error)
    phase = .failed(.invalidContent, specificReason: specificReason)
    model.reportClipFailure(
      kind: "player_failed",
      eventKey: event.eventKey,
      reason: "AVPlayerItem.failed",
      detail: specificReason
    )
  }

  private var placeholder: some View {
    VStack(spacing: 10) {
      if phase == .loading {
        ProgressView()
          .tint(AppPalette.signal)
      } else {
        Image(systemName: placeholderSymbol)
          .font(.system(size: 46, weight: .light))
          .foregroundStyle(event.clip.status == .ready ? AppPalette.signal : AppPalette.muted)
      }
      Text(placeholderTitle)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(AppPalette.ink)
      Text(placeholderDetail)
        .font(.caption)
        .foregroundStyle(phase.failure == nil ? AppPalette.muted : AppPalette.warning)
      if let specificReason = phase.specificReason {
        Text(specificReason)
          .font(.caption2.monospaced())
          .foregroundStyle(AppPalette.muted)
      }
      recoveryControls
      if let duration = event.clip.durationSeconds {
        Text("\(duration, format: .number.precision(.fractionLength(1))) seconds")
          .font(.caption.monospacedDigit())
          .foregroundStyle(AppPalette.teal)
      }
    }
    .multilineTextAlignment(.center)
    .padding()
  }

  private var placeholderSymbol: String {
    phase.failure == nil ? "video.slash.fill" : "exclamationmark.triangle.fill"
  }

  private var placeholderTitle: String {
    switch phase {
    case .loading: "Downloading protected clip…"
    case .failed(let reason, _): failureTitle(reason)
    case .cancelled: "Clip download cancelled"
    case .idle, .ready:
      event.clip.status == .ready
        ? "Clip ready" : event.clip.status.displayName
    }
  }

  private var placeholderDetail: String {
    switch phase {
    case .failed(let reason, _): failureDetail(reason)
    case .loading: "The file stays inside Edge Vision’s protected cache"
    case .cancelled: "The event remains available. Retry whenever the connection is ready."
    case .idle, .ready:
      model.supportsClipPlayback
        ? "Download this clip through the private gateway when you’re ready"
        : "Add the private gateway in Live or Zones to download clips through the proxy"
    }
  }

  @ViewBuilder
  private var recoveryControls: some View {
    switch phase {
    case .loading:
      Button("Cancel") {
        shouldLoad = false
        phase = .cancelled
        loadRequest += 1
      }
      .font(.caption.weight(.semibold))
    case .failed(let reason, _):
      if reason.canClearCache {
        Button("Clear protected cache and retry") {
          clearCacheBeforeRetry = true
          retry()
        }
        .font(.caption.weight(.semibold))
      } else if reason.isRetryable {
        Button("Retry clip") { retry() }
          .font(.caption.weight(.semibold))
      }
    case .cancelled:
      Button("Retry clip") { retry() }
        .font(.caption.weight(.semibold))
    case .idle:
      if model.supportsClipPlayback,
        event.clip.status == .ready || event.clip.status == .partial
      {
        Button("Play clip") { retry() }
          .font(.caption.weight(.semibold))
      }
    case .ready:
      EmptyView()
    }
  }

  private func retry() {
    shouldLoad = true
    player = nil
    playerItem = nil
    loadRequest += 1
  }

  private func failureTitle(_ reason: ClipFailureReason) -> String {
    switch reason {
    case .unavailable: "No clip is available"
    case .connectionInterrupted: "Clip connection interrupted"
    case .resumeRestartRequired: "Clip download must restart"
    case .accessDenied: "Clip access required"
    case .tokenRejected: "Token missing or wrong"
    case .noLongerAvailable: "Clip is no longer available"
    case .gatewayUnavailable: "Clip service temporarily unavailable"
    case .unsafeLocation: "Clip blocked for safety"
    case .invalidContent: "Clip could not be played"
    case .tooLarge: "Clip is too large to cache"
    case .protectedStorage: "Protected clip storage unavailable"
    case .unknown: "Clip could not be loaded"
    }
  }

  private func failureDetail(_ reason: ClipFailureReason) -> String {
    switch reason {
    case .unavailable: "This event has no playable clip. The rest of the event remains available."
    case .connectionInterrupted:
      "The event remains available. Retry continues the partial download when iOS supplied resume data."
    case .resumeRestartRequired:
      "The saved partial download could not be reused and was discarded. Retry starts from the beginning."
    case .accessDenied: "Reconnect to the authorized private gateway before trying again."
    case .tokenRejected:
      "The backend answered 401. Enter its token in the backend settings (gear button in Live or Zones)."
    case .noLongerAvailable: "The recording is missing or expired; retrying will not recreate it."
    case .gatewayUnavailable: "The gateway timed out or is recovering. Retry when it is reachable."
    case .unsafeLocation: "The app refused a non-private, insecure, or cross-origin clip address."
    case .invalidContent: "The downloaded file was empty, incomplete, or not valid playable media."
    case .tooLarge: "The clip exceeds the protected cache limit and was discarded."
    case .protectedStorage: "Keep the phone unlocked, then clear the protected cache and retry."
    case .unknown: "The event remains available. Retry the clip without leaving this screen."
    }
  }

  private enum Phase: Equatable {
    case idle
    case loading
    case ready
    case cancelled
    case failed(ClipFailureReason, specificReason: String)

    var failure: ClipFailureReason? {
      guard case .failed(let reason, _) = self else { return nil }
      return reason
    }

    var specificReason: String? {
      guard case .failed(_, let specificReason) = self else { return nil }
      return specificReason
    }
  }
}

/// One-line reasons for clip failures: a human-readable line under
/// the player, and a bounded machine slug for the client diagnostic POST.
/// No failure reaches the player without one.
enum ClipFailureDescription {
  /// Machine-slug reason bounded for the BFF's 64-byte `reason` field.
  static func slug(for error: any Error) -> String {
    if let transferError = error as? ClipTransferError {
      return switch transferError {
      case .unavailable: "unavailable"
      case .invalidGatewayURL: "invalidGatewayURL"
      case .invalidPlaybackURL: "invalidPlaybackURL"
      case .crossOriginPlaybackURL: "crossOriginPlaybackURL"
      case .insecureTransport: "insecureTransport"
      case .invalidResponse: "invalidResponse"
      case .httpStatus(let status): "httpStatus(\(status))"
      case .emptyFile: "emptyFile"
      case .fileTooLarge: "fileTooLarge"
      case .invalidMedia: "invalidMedia"
      case .resumeDataRejected: "resumeDataRejected"
      case .transferLimitReached: "transferLimitReached"
      }
    }
    if let urlError = error as? URLError {
      return "URLError(\(urlError.code.rawValue))"
    }
    let nsError = error as NSError
    return "\(nsError.domain)(\(nsError.code))"
  }

  /// Human-readable one-liner bounded for the BFF's 512-byte `detail` field.
  static func line(for error: any Error) -> String {
    if let transferError = error as? ClipTransferError {
      return transferErrorLine(transferError)
    }
    if let urlError = error as? URLError {
      return "Network error \(urlError.code.rawValue): \(urlError.localizedDescription)"
    }
    let nsError = error as NSError
    return "\(nsError.domain) error \(nsError.code)."
  }

  /// Reason from a failed AVPlayerItem: its error domain and code.
  static func playerItemLine(for error: (any Error)?) -> String {
    guard let error else { return "Playback failed without an error report." }
    let nsError = error as NSError
    return "Playback failed: \(nsError.domain) \(nsError.code)."
  }

  private static func transferErrorLine(_ error: ClipTransferError) -> String {
    switch error {
    case .unavailable: "The gateway reported no playable clip for this event."
    case .invalidGatewayURL: "The configured gateway address is not a valid origin."
    case .invalidPlaybackURL: "The gateway returned an invalid clip address."
    case .crossOriginPlaybackURL: "The clip address pointed outside the private gateway origin."
    case .insecureTransport: "The clip address was not an allowed private HTTP or HTTPS origin."
    case .invalidResponse: "The gateway response was not a usable clip transfer."
    case .httpStatus(let status): "The gateway answered HTTP \(status)."
    case .emptyFile: "The clip download arrived empty."
    case .fileTooLarge: "The clip exceeded the transfer size limit."
    case .invalidMedia: "The downloaded file was not playable video."
    case .resumeDataRejected: "The saved partial download could not be continued."
    case .transferLimitReached: "The app is already transferring its maximum number of clips."
    }
  }
}

/// Wraps AVPlayerViewController rather than SwiftUI's VideoPlayer, which has no
/// full-screen control. The system player adds the full-screen button and
/// plays full-screen clips in landscape.
private struct FullScreenCapablePlayer: UIViewControllerRepresentable {
  let player: AVPlayer

  func makeUIViewController(context _: Context) -> AVPlayerViewController {
    let controller = AVPlayerViewController()
    controller.player = player
    controller.allowsPictureInPicturePlayback = false
    controller.entersFullScreenWhenPlaybackBegins = false
    controller.exitsFullScreenWhenPlaybackEnds = false
    return controller
  }

  func updateUIViewController(_ controller: AVPlayerViewController, context _: Context) {
    if controller.player !== player {
      controller.player = player
    }
  }
}

/// Full-screen clip playback that rotates the phone to landscape on open and
/// back to portrait on Done.
private struct FullScreenClipPlayer: View {
  let player: AVPlayer
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    FullScreenCapablePlayer(player: player)
      .ignoresSafeArea()
      .background(Color.black)
      .overlay(alignment: .topLeading) {
        Button("Done") { dismiss() }
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(.black.opacity(0.55), in: Capsule())
          .padding()
      }
      .onAppear { Self.requestOrientation(.landscape) }
      .onDisappear { Self.requestOrientation(.portrait) }
  }

  private static func requestOrientation(_ orientations: UIInterfaceOrientationMask) {
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
    scene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in }
  }
}
