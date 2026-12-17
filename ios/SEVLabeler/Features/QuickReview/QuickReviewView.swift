internal import SwiftUI

@MainActor
struct QuickReviewView: View {
  let record: EventRecord
  let model: AppModel

  @Environment(\.dismiss) private var dismiss
  @State private var draft: FeedbackDraft
  @State private var validationMessage: String?
  @State private var isSaving = false
  @State private var saveRequest = 0

  init(record: EventRecord, model: AppModel) {
    self.record = record
    self.model = model
    _draft = State(initialValue: model.feedbackDraft(for: record))
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          if model.isDemoMode {
            DemoDataDisclosure()
          }
          fixtureNotice
          if let local = model.localFeedback(for: record.id), local.state == .conflict,
            let server = local.serverResource ?? record.detail.feedback
          {
            conflictComparison(local: local.request.label, server: server.label)
          }
          shouldAlertSection
          observedEventsSection
          certaintySection
          correctnessSection
          motorcycleStateSection
          assessmentsSection
          notesSection

          if let validationMessage {
            Label(validationMessage, systemImage: "exclamationmark.circle.fill")
              .font(.footnote)
              .foregroundStyle(AppPalette.warning)
              .padding(12)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(AppPalette.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
          }
        }
        .padding(18)
        .padding(.bottom, 84)
      }
      .sevBackground()
      .navigationTitle("Quick review")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(AppPalette.background, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
      }
      .safeAreaInset(edge: .bottom) {
        saveButton
      }
    }
    .tint(AppPalette.signal)
    .onChange(of: draft.descriptionAssessment) { _, assessment in
      if assessment != .partlyAccurate && assessment != .wrong {
        draft.descriptionCorrection = ""
      }
    }
    .task(id: saveRequest) {
      guard saveRequest > 0 else { return }
      await performSave()
    }
  }

  private var fixtureNotice: some View {
    HStack(spacing: 12) {
      Image(systemName: reviewNoticeSymbol)
        .foregroundStyle(reviewNoticeColor)
      VStack(alignment: .leading, spacing: 2) {
        Text(record.detail.event.displayTitle)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(AppPalette.ink)
        Text(reviewNoticeMessage)
          .font(.caption)
          .foregroundStyle(AppPalette.muted)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 16))
    .overlay { RoundedRectangle(cornerRadius: 16).stroke(AppPalette.line) }
  }

  private var reviewNoticeSymbol: String {
    guard let local = model.localFeedback(for: record.id) else {
      return "tray.and.arrow.down.fill"
    }
    return local.statusSymbol
  }

  private var reviewNoticeColor: Color {
    model.localFeedback(for: record.id)?.statusTint ?? AppPalette.warning
  }

  private var reviewNoticeMessage: String {
    if model.isDemoMode {
      return "Demo data — this review is saved only on this phone and is never sent as live feedback."
    }
    guard let local = model.localFeedback(for: record.id) else {
      return model.supportsFeedbackSync
        ? "Saved locally first, then synced only after gateway acknowledgement"
        : "Saves locally as pending — no backend sync is claimed"
    }
    switch local.state {
    case .conflict:
      return (local.serverResource ?? record.detail.feedback) == nil
        ? "A conflict was detected, but its server revision is unavailable. Close and refresh; saving is disabled to prevent a blind overwrite."
        : "A server revision differs. Compare both versions below; saving explicitly revises it."
    case .failed:
      return local.failureDisplayMessage ?? "The review remains safely stored on this phone."
    case .pending:
      return "Saved on this phone. Editing replaces only the unsynced local operation."
    case .syncing:
      return "A gateway write is in progress. A new save remains durable and supersedes it safely."
    case .synced:
      return "Gateway acknowledged this review. Saving again creates an explicit revision."
    }
  }

  private func conflictComparison(local: FeedbackLabel, server: FeedbackLabel) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeading("Review conflict", required: false)
      Text(
        "Nothing was silently overwritten. Your local choices and the server revision are both preserved."
      )
      .font(.caption)
      .foregroundStyle(AppPalette.muted)
      conflictVersion("This phone", label: local, color: AppPalette.signal)
      conflictVersion("Server", label: server, color: AppPalette.teal)
    }
    .padding(14)
    .background(AppPalette.danger.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    .overlay { RoundedRectangle(cornerRadius: 16).stroke(AppPalette.danger.opacity(0.25)) }
  }

  private func conflictVersion(_ title: String, label: FeedbackLabel, color: Color) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title.uppercased())
        .font(.caption2.bold())
        .foregroundStyle(color)
      Text("Alert: \(label.shouldAlert.displayName)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(AppPalette.ink)
      Text(label.observedEventTypes.map(\.displayName).joined(separator: " · "))
        .font(.caption)
        .foregroundStyle(AppPalette.muted)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(10)
    .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 11))
  }

  private var shouldAlertSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeading("Should this have alerted you?", required: true)
      HStack(spacing: 9) {
        ForEach(ShouldAlert.allCases, id: \.self) { choice in
          Button {
            draft.shouldAlert = choice
          } label: {
            Text(choice.displayName)
              .font(.subheadline.weight(.semibold))
              .frame(maxWidth: .infinity, minHeight: 44)
              .foregroundStyle(draft.shouldAlert == choice ? Color.black : AppPalette.ink)
              .background(
                draft.shouldAlert == choice ? AppPalette.signal : AppPalette.raised,
                in: RoundedRectangle(cornerRadius: 12)
              )
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  private var observedEventsSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeading("What did you observe?", required: true)
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: 8)], spacing: 8) {
        ForEach(ObservedEventType.allCases, id: \.self) { eventType in
          eventChip(eventType)
        }
      }
      if draft.shouldAlert == .unsure, draft.observedEventTypes.isEmpty {
        Label("Saving now will encode the sole cannot_tell value.", systemImage: "info.circle")
          .font(.caption)
          .foregroundStyle(AppPalette.warning)
      }
    }
  }

  private var correctnessSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      sectionHeading("Was the system event correct?", required: false)
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: 8)], spacing: 8) {
        ForEach(SystemEventCorrectness.allCases, id: \.self) { value in
          let isSelected = draft.systemEventCorrectness == value
          Button {
            draft.systemEventCorrectness = value
          } label: {
            Text(value.displayName)
              .font(.caption.weight(.semibold))
              .foregroundStyle(isSelected ? AppPalette.signal : AppPalette.ink)
              .frame(maxWidth: .infinity, minHeight: 46)
              .background(
                isSelected ? AppPalette.signal.opacity(0.12) : AppPalette.surface,
                in: RoundedRectangle(cornerRadius: 12)
              )
              .overlay {
                RoundedRectangle(cornerRadius: 12)
                  .stroke(isSelected ? AppPalette.signal : AppPalette.line)
              }
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  private var certaintySection: some View {
    VStack(alignment: .leading, spacing: 10) {
      sectionHeading("How certain are you what happened?", required: false)
      HStack(spacing: 9) {
        ForEach(LabelCertainty.allCases, id: \.self) { certainty in
          let isSelected = draft.certainty == certainty
          Button {
            draft.certainty = isSelected ? nil : certainty
          } label: {
            Text(certainty.displayName)
              .font(.subheadline.weight(.semibold))
              .frame(maxWidth: .infinity, minHeight: 44)
              .foregroundStyle(isSelected ? AppPalette.signal : AppPalette.ink)
              .background(
                isSelected ? AppPalette.signal.opacity(0.12) : AppPalette.surface,
                in: RoundedRectangle(cornerRadius: 12)
              )
              .overlay {
                RoundedRectangle(cornerRadius: 12)
                  .stroke(isSelected ? AppPalette.signal : AppPalette.line)
              }
          }
          .buttonStyle(.plain)
        }
      }
      Text("If untouched, the review is conservatively stored as unsure.")
        .font(.caption)
        .foregroundStyle(AppPalette.muted)
    }
  }

  private var motorcycleStateSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeading("Motorcycle state", required: true)
      HStack(spacing: 10) {
        labeledMenu("Before", selection: $draft.motorcycleStateBefore)
        Image(systemName: "arrow.right")
          .foregroundStyle(AppPalette.muted)
        labeledMenu("After", selection: $draft.motorcycleStateAfter)
      }
    }
  }

  private var assessmentsSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeading("Evidence quality", required: false)
      Picker("Clip assessment", selection: $draft.clipAssessment) {
        Text("Not reviewed").tag(nil as ClipAssessment?)
        ForEach(ClipAssessment.allCases, id: \.self) { value in
          Text(value.displayName).tag(Optional(value))
        }
      }
      .pickerStyle(.menu)
      .padding(.horizontal, 12)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
      .overlay(alignment: .leading) {
        Text("Clip")
          .font(.caption)
          .foregroundStyle(AppPalette.muted)
          .offset(x: 12, y: -28)
      }
      .padding(.top, 9)

      Picker("Description assessment", selection: $draft.descriptionAssessment) {
        Text("Not reviewed").tag(nil as DescriptionAssessment?)
        ForEach(DescriptionAssessment.allCases, id: \.self) { value in
          Text(value.displayName).tag(Optional(value))
        }
      }
      .pickerStyle(.menu)
      .padding(.horizontal, 12)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))

      if draft.descriptionAssessment == .partlyAccurate || draft.descriptionAssessment == .wrong {
        TextField(
          "Optional description correction", text: $draft.descriptionCorrection, axis: .vertical
        )
        .lineLimit(2...5)
        .padding(12)
        .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(AppPalette.ink)
      }
    }
  }

  private var notesSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeading("Notes & corpus", required: false)
      TextField("Optional notes", text: $draft.notes, axis: .vertical)
        .lineLimit(2...5)
        .padding(12)
        .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(AppPalette.ink)
      Toggle(isOn: $draft.corpusCandidate) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Corpus candidate")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppPalette.ink)
          Text("Candidate only; not immutable golden truth")
            .font(.caption)
            .foregroundStyle(AppPalette.muted)
        }
      }
      .tint(AppPalette.signal)
      .padding(12)
      .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 14))
    }
  }

  private var saveButton: some View {
    Button {
      guard !isSaving else { return }
      isSaving = true
      validationMessage = nil
      saveRequest += 1
    } label: {
      HStack {
        if isSaving {
          ProgressView().tint(.black)
        } else {
          Image(systemName: "tray.and.arrow.down.fill")
        }
        Text("Save review")
        Spacer()
        Text("Local first")
          .font(.caption.weight(.bold))
      }
      .font(.headline)
      .padding(.vertical, 14)
      .padding(.horizontal, 18)
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(.borderedProminent)
    .tint(AppPalette.signal)
    .foregroundStyle(.black)
    .disabled(isSaving || hasUnresolvedConflict)
    .padding(.horizontal, 18)
    .padding(.vertical, 10)
    .background(.ultraThinMaterial)
  }

  private func sectionHeading(_ title: String, required: Bool) -> some View {
    HStack(spacing: 4) {
      Text(title)
        .font(.headline)
        .foregroundStyle(AppPalette.ink)
      if required {
        Text("•")
          .foregroundStyle(AppPalette.signal)
      }
    }
  }

  private func eventChip(_ eventType: ObservedEventType) -> some View {
    let isSelected = draft.observedEventTypes.contains(eventType)
    return Button {
      if eventType == .cannotTell {
        draft.observedEventTypes = isSelected ? [] : [.cannotTell]
      } else {
        draft.observedEventTypes.remove(.cannotTell)
        if isSelected {
          draft.observedEventTypes.remove(eventType)
        } else {
          draft.observedEventTypes.insert(eventType)
        }
      }
    } label: {
      HStack(spacing: 7) {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
        Text(eventType.displayName)
          .lineLimit(2)
          .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(isSelected ? AppPalette.signal : AppPalette.ink)
      .padding(.horizontal, 11)
      .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
      .background(
        isSelected ? AppPalette.signal.opacity(0.12) : AppPalette.surface,
        in: RoundedRectangle(cornerRadius: 12)
      )
      .overlay {
        RoundedRectangle(cornerRadius: 12)
          .stroke(isSelected ? AppPalette.signal.opacity(0.7) : AppPalette.line)
      }
    }
    .buttonStyle(.plain)
  }

  private func labeledMenu(_ label: String, selection: Binding<MotorcycleState>) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(label.uppercased())
        .font(.caption2.weight(.semibold))
        .tracking(0.7)
        .foregroundStyle(AppPalette.muted)
      Picker(label, selection: selection) {
        ForEach(MotorcycleState.allCases, id: \.self) { value in
          Text(value.displayName).tag(value)
        }
      }
      .pickerStyle(.menu)
      .tint(AppPalette.ink)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
  }

  private func performSave() async {
    defer { isSaving = false }
    do {
      try await model.submit(draft, for: record)
      dismiss()
    } catch is CancellationError {
      return
    } catch let error as FeedbackValidationError {
      validationMessage = validationText(for: error)
    } catch AppActionError.localReviewSaveFailed {
      validationMessage =
        "The review is still on screen, but it was not saved. Keep the phone unlocked and try again."
    } catch {
      validationMessage = "The review was not saved. Check the fields and try again."
    }
  }

  private var hasUnresolvedConflict: Bool {
    guard let local = model.localFeedback(for: record.id), local.state == .conflict else {
      return false
    }
    return local.serverResource == nil && record.detail.feedback == nil
  }

  private func validationText(for error: FeedbackValidationError) -> String {
    switch error {
    case .missingShouldAlert: "Choose Yes, No, or Unsure."
    case .missingObservedEvent: "Choose at least one observed event."
    case .cannotTellMustBeSoleValue: "Cannot tell must be the only observed event."
    case .otherRequiresNotes: "Add a note describing the other event."
    case .descriptionCorrectionNotAllowed: "A correction requires Partly accurate or Wrong."
    case .emptyDescriptionCorrection: "Remove the empty correction or enter text."
    case .duplicateObservedEvent: "Each observed event may appear only once."
    case .invalidTarget, .invalidSchema, .invalidTaxonomyVersion:
      "This fixture does not match taxonomy v1."
    }
  }
}
