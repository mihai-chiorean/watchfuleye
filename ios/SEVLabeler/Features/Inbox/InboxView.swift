internal import SwiftUI

struct InboxView: View {
  let model: AppModel
  let onRetry: () -> Void
  let onRefresh: @MainActor () async -> Void
  @State private var showingMissedEvent = false
  @State private var demoClearFailure = false
  @State private var demoClearRequest = 0
  @State private var showingDiscardAllConfirmation = false

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 14) {
        inboxHeader

        if model.isDemoMode {
          demoBanner
        }

        if model.eventLoadFailure != nil, !model.events.isEmpty {
          staleBanner
        }

        if let failure = model.feedbackStoreFailure {
          failureBanner(failure)
        }

        if model.unavailableDetailCount > 0 {
          partialDetailsBanner
        }

        if !model.locallyQueuedFeedback.isEmpty {
          pendingBanner
        }

        HStack {
          Text("Needs review")
            .font(.title3.bold())
            .foregroundStyle(AppPalette.ink)
          Spacer()
          if !model.events.isEmpty {
            Button("Discard all", role: .destructive) {
              showingDiscardAllConfirmation = true
            }
            .font(.caption.weight(.semibold))
          }
          if model.pendingInboxDispositionCount > 0 {
            Text("\(model.pendingInboxDispositionCount) discard(s) queued")
              .font(.caption2.weight(.medium))
              .foregroundStyle(AppPalette.warning)
          }
          Text("\(model.events.count) events")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppPalette.muted)
        }
        .padding(.top, 6)

        if model.events.isEmpty {
          ContentUnavailableView(
            "No events to review",
            systemImage: "checkmark.circle",
            description: Text("The latest refresh completed without any matching events.")
          )
          .frame(maxWidth: .infinity)
          .padding(.vertical, 28)
        } else {
          ForEach(model.events) { record in
            NavigationLink {
              EventDetailView(record: record, model: model)
            } label: {
              EventInboxCard(
                record: record,
                localFeedback: model.localFeedback(for: record.id)
              )
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
              Button(role: .destructive) {
                model.dismiss(record)
              } label: {
                Label("Discard", systemImage: "archivebox")
              }
            }
          }
        }
      }
      .padding(.horizontal, 18)
      .padding(.bottom, 36)
    }
    .refreshable {
      await onRefresh()
    }
    .navigationBarHidden(true)
    .safeAreaInset(edge: .bottom) {
      Button {
        showingMissedEvent = true
      } label: {
        Label("Missed event (preview)", systemImage: "plus.circle.fill")
          .font(.headline)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 14)
      }
      .buttonStyle(.borderedProminent)
      .tint(AppPalette.signal)
      .foregroundStyle(.black)
      .padding(.horizontal, 18)
      .padding(.vertical, 10)
      .background(.ultraThinMaterial)
    }
    .sheet(isPresented: $showingMissedEvent) {
      ObservationCaptureView()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
    .confirmationDialog(
      "Discard all visible events?",
      isPresented: $showingDiscardAllConfirmation,
      titleVisibility: .visible
    ) {
      Button("Discard all visible events", role: .destructive) {
        model.dismissAllVisibleEvents()
      }
    } message: {
      Text(
        "Discarded events stay out of the review inbox after sync, but remain in Edge Vision history."
      )
    }
    .task(id: demoClearRequest) {
      guard demoClearRequest > 0 else { return }
      do {
        try await model.clearDemoFeedback()
        demoClearFailure = false
      } catch is CancellationError {
        return
      } catch {
        demoClearFailure = true
      }
    }
  }

  private var inboxHeader: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(alignment: .center) {
        VStack(alignment: .leading, spacing: 3) {
          Text("EDGE VISION")
            .font(.caption.weight(.black))
            .tracking(2.2)
            .foregroundStyle(AppPalette.signal)
          Text("Review inbox")
            .font(.largeTitle.weight(.bold))
            .foregroundStyle(AppPalette.ink)
        }
        Spacer()
        ZStack {
          Circle().fill(AppPalette.surface)
          Image(systemName: "eye.fill")
            .font(.title3.weight(.semibold))
            .foregroundStyle(AppPalette.signal)
        }
        .frame(width: 48, height: 48)
        .overlay { Circle().stroke(AppPalette.line) }
      }

      HStack(spacing: 8) {
        if model.isDemoMode {
          StatusPill(text: "DEMO DATA", color: AppPalette.warning, systemImage: "shippingbox.fill")
        }
        StatusPill(text: "Private", color: AppPalette.teal, systemImage: "lock.fill")
        if model.isLoading || model.isSyncingFeedback {
          ProgressView()
            .tint(AppPalette.signal)
            .accessibilityLabel(model.isSyncingFeedback ? "Syncing reviews" : "Refreshing events")
        }
      }

      if let lastRefreshAt = model.lastRefreshAt {
        Text("Updated \(lastRefreshAt, format: .relative(presentation: .named))")
          .font(.caption)
          .foregroundStyle(AppPalette.muted)
      }
    }
    .padding(.top, 18)
  }

  private var demoBanner: some View {
    VStack(alignment: .leading, spacing: 9) {
      Label(
        "Demo data only — these sample incidents are never a live review backlog and demo reviews are never sent to Edge Vision.",
        systemImage: "shippingbox.fill"
      )
      .font(.caption.weight(.medium))
      if !model.pendingFeedback.isEmpty {
        Button("Clear demo reviews from this phone", role: .destructive) {
          demoClearRequest += 1
        }
        .font(.caption.weight(.semibold))
      }
      if demoClearFailure {
        Text("Demo reviews could not be cleared. Keep the phone unlocked and try again.")
          .font(.caption)
          .foregroundStyle(AppPalette.danger)
      }
    }
    .foregroundStyle(AppPalette.warning)
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
    .overlay {
      RoundedRectangle(cornerRadius: 14)
        .stroke(AppPalette.warning.opacity(0.28))
    }
  }

  private var pendingBanner: some View {
    let attentionCount = model.locallyQueuedFeedback.count(where: \.requiresUserAttention)
    return HStack(spacing: 12) {
      Image(
        systemName: attentionCount > 0
          ? "exclamationmark.triangle.fill" : "arrow.up.circle.dotted"
      )
      .font(.title3)
      .foregroundStyle(attentionCount > 0 ? AppPalette.danger : AppPalette.warning)
      VStack(alignment: .leading, spacing: 2) {
        Text(
          attentionCount > 0
            ? "\(attentionCount) review\(attentionCount == 1 ? " needs" : "s need") attention"
            : "\(model.locallyQueuedFeedback.count) review\(model.locallyQueuedFeedback.count == 1 ? "" : "s") saved locally"
        )
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(AppPalette.ink)
        Text(
          attentionCount > 0
            ? "Nothing was discarded. Open the affected event to review the sync state."
            : model.supportsFeedbackSync
              ? "Retries use the same durable operation until the gateway acknowledges it"
              : "Pending until the typed gateway is available"
        )
        .font(.caption)
        .foregroundStyle(AppPalette.muted)
      }
      Spacer()
    }
    .padding(14)
    .background(
      (attentionCount > 0 ? AppPalette.danger : AppPalette.warning).opacity(0.09),
      in: RoundedRectangle(cornerRadius: 16)
    )
    .overlay {
      RoundedRectangle(cornerRadius: 16)
        .stroke((attentionCount > 0 ? AppPalette.danger : AppPalette.warning).opacity(0.24))
    }
  }

  private var staleBanner: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "wifi.exclamationmark")
        .foregroundStyle(AppPalette.warning)
      VStack(alignment: .leading, spacing: 5) {
        Text(model.eventLoadFailure?.title ?? "Showing the last available events")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(AppPalette.ink)
        Text(model.eventLoadFailure?.message ?? "Try refreshing again.")
          .font(.caption)
          .foregroundStyle(AppPalette.muted)
        Button("Try again", action: onRetry)
          .font(.caption.weight(.semibold))
      }
      Spacer()
    }
    .padding(14)
    .background(AppPalette.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
    .overlay { RoundedRectangle(cornerRadius: 16).stroke(AppPalette.warning.opacity(0.24)) }
  }

  private func failureBanner(_ failure: AppFailureNotice) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "externaldrive.badge.exclamationmark")
        .foregroundStyle(AppPalette.danger)
      VStack(alignment: .leading, spacing: 5) {
        Text(failure.title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(AppPalette.ink)
        Text(failure.message)
          .font(.caption)
          .foregroundStyle(AppPalette.muted)
        Button("Try again", action: onRetry)
          .font(.caption.weight(.semibold))
      }
      Spacer()
    }
    .padding(14)
    .background(AppPalette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    .overlay { RoundedRectangle(cornerRadius: 16).stroke(AppPalette.danger.opacity(0.22)) }
  }

  private var partialDetailsBanner: some View {
    Label(
      "\(model.unavailableDetailCount) event detail\(model.unavailableDetailCount == 1 ? " is" : "s are") incomplete. Base events remain available; retry to recover evidence and timeline data.",
      systemImage: "doc.badge.ellipsis"
    )
    .font(.caption)
    .foregroundStyle(AppPalette.warning)
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
  }
}

private struct EventInboxCard: View {
  let record: EventRecord
  let localFeedback: PendingFeedback?

  private var event: EventSummary { record.detail.event }

  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack(alignment: .top, spacing: 12) {
        ZStack {
          RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(event.category.tint.opacity(0.15))
          Image(systemName: event.category.symbol)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(event.category.tint)
        }
        .frame(width: 44, height: 44)

        VStack(alignment: .leading, spacing: 3) {
          Text(event.displayTitle)
            .font(.headline)
            .foregroundStyle(AppPalette.ink)
          Text("Occurred \(event.occurrenceText)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(AppPalette.muted)
        }
        Spacer()
        Image(systemName: "chevron.right")
          .font(.caption.bold())
          .foregroundStyle(AppPalette.muted)
          .padding(.top, 6)
      }

      if event.occurrenceQuality != .exact {
        Label(event.occurrenceQuality.displayName, systemImage: "clock.badge.questionmark")
          .font(.caption.weight(.semibold))
          .foregroundStyle(AppPalette.warning)
      }

      Text(event.description.text ?? event.description.status.displayName)
        .font(.subheadline)
        .foregroundStyle(
          event.description.text == nil ? AppPalette.muted : AppPalette.ink.opacity(0.88)
        )
        .lineLimit(2)

      HStack(spacing: 7) {
        StatusPill(
          text: event.clip.status.displayName,
          color: event.clip.status == .ready ? AppPalette.teal : AppPalette.warning,
          systemImage: event.clip.status.symbol
        )
        StatusPill(
          text: localFeedback?.statusDisplayName ?? event.feedback.status.displayName,
          color: localFeedback?.statusTint ?? AppPalette.signal,
          systemImage: localFeedback?.statusSymbol ?? "checklist"
        )
      }
    }
    .padding(16)
    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .stroke(AppPalette.line, lineWidth: 1)
    }
  }
}
