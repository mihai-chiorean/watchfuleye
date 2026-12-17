internal import Observation
internal import SwiftUI
internal import UIKit

struct NativeZonesView: View {
  let settings: GatewaySettings
  let isActive: Bool

  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @State private var settingsPresented = false

  private var usesLandscapeWorkspace: Bool {
    isActive && verticalSizeClass == .compact
  }

  var body: some View {
    NavigationStack {
      Group {
        if let endpoint = settings.endpoint {
          if isActive {
            NativeZonesSurface(
              endpoint: endpoint,
              usesLandscapeWorkspace: usesLandscapeWorkspace
            )
            .id(endpoint)
          } else {
            AppPalette.background
          }
        } else {
          ContentUnavailableView {
            Label("Private gateway required", systemImage: "point.3.connected.trianglepath.dotted")
          } description: {
            Text(
              "Add the dashboard backend address to inspect or safely revise authoritative camera zones."
            )
          } actions: {
            Button("Configure gateway") { settingsPresented = true }
              .buttonStyle(.borderedProminent)
          }
        }
      }
      .sevBackground()
      .navigationTitle("Zones")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(usesLandscapeWorkspace ? .hidden : .visible, for: .navigationBar)
      .toolbar(usesLandscapeWorkspace ? .hidden : .visible, for: .tabBar)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Gateway settings", systemImage: "gearshape") {
            settingsPresented = true
          }
        }
      }
      .sheet(isPresented: $settingsPresented) {
        GatewaySettingsView(settings: settings)
      }
    }
  }
}

private struct NativeZonesSurface: View {
  @State private var model: NativeZoneEditorModel
  let usesLandscapeWorkspace: Bool

  init(endpoint: GatewayEndpoint, usesLandscapeWorkspace: Bool) {
    self.usesLandscapeWorkspace = usesLandscapeWorkspace
    _model = State(initialValue: NativeZoneEditorModel(endpoint: endpoint))
  }

  var body: some View {
    Group {
      if usesLandscapeWorkspace, let document = model.document {
        ZoneLandscapeWorkspace(model: model, document: document)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if let document = model.document {
              ZoneEditorCanvas(
                document: document,
                image: model.baselineImage,
                repinMode: model.repinMode,
                repinMoves: model.repinMoves,
                registration: model.registration,
                displayTransform: model.displayTransform,
                moveVertex: model.moveVertex,
                moveLandmark: model.moveLandmark,
                moveZone: model.moveZone,
                moveRepinLandmark: model.moveRepinLandmark
              )

              ZoneEditorControls(model: model)
              if let registration = model.registration {
                ZoneAlignmentCard(
                  report: registration,
                  isCurrent: model.registrationMatchesCurrentZoneSpec,
                  isChecking: model.isCheckingAlignment
                )
              }
              ZoneLegend(
                document: document,
                repinMoves: model.repinMoves,
                registration: model.registration
              )
              if let runtimeStatus = model.runtimeStatus {
                ZoneRuntimeCard(status: runtimeStatus)
              }
            } else if model.isLoading {
              ProgressView("Loading authoritative zones…")
                .tint(AppPalette.signal)
                .frame(maxWidth: .infinity, minHeight: 260)
            } else {
              ContentUnavailableView {
                Label("Zones unavailable", systemImage: "point.3.connected.trianglepath.dotted")
              } description: {
                Text(model.message ?? "The gateway did not provide a verified ZoneSpec.")
              } actions: {
                Button("Try again") { model.requestReload() }
                  .buttonStyle(.borderedProminent)
              }
              .frame(maxWidth: .infinity, minHeight: 260)
            }
          }
          .padding(16)
        }
      }
    }
    .sevBackground()
    .task(id: model.loadGeneration) {
      await model.load()
    }
    .task(id: model.draftGeneration) {
      guard model.draftGeneration > 0 else { return }
      await model.persistDraft()
    }
    .task(id: model.saveGeneration) {
      guard model.saveGeneration > 0 else { return }
      await model.save()
    }
    .task(id: model.alignmentGeneration) {
      guard model.alignmentGeneration > 0 else { return }
      await model.checkAlignment()
    }
  }
}

private struct ZoneLandscapeWorkspace: View {
  @Bindable var model: NativeZoneEditorModel
  let document: ZoneSpecDocument

  var body: some View {
    GeometryReader { proxy in
      let canvasSize = fittedCanvasSize(
        frame: document.frameSize,
        in: proxy.size
      )
      ZStack {
        Color.black.ignoresSafeArea()
        ZoneEditorCanvas(
          document: document,
          image: model.baselineImage,
          repinMode: model.repinMode,
          repinMoves: model.repinMoves,
          registration: model.registration,
          displayTransform: model.displayTransform,
          moveVertex: model.moveVertex,
          moveLandmark: model.moveLandmark,
          moveZone: model.moveZone,
          moveRepinLandmark: model.moveRepinLandmark
        )
        .frame(width: canvasSize.width, height: canvasSize.height)

        HStack {
          VStack(spacing: 12) {
            Button {
              model.requestReload()
            }
            label: {
              Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Reload authoritative zones")
            .disabled(model.isLoading || model.isSaving)
            Button {
              model.requestAlignmentCheck()
            }
            label: {
              Image(systemName: "scope")
            }
            .buttonStyle(.bordered)
            .tint(AppPalette.teal)
            .accessibilityLabel("Check camera alignment")
            .disabled(model.isLoading || model.isSaving || model.isCheckingAlignment)
          }
          Spacer()

          VStack(spacing: 12) {
            Button {
              model.toggleRepin()
            }
            label: {
              Image(systemName: "camera.metering.center.weighted")
            }
            .buttonStyle(.bordered)
            .tint(AppPalette.warning)
            .accessibilityLabel(model.repinMode ? "Cancel camera shift review" : "Review camera shift")
            .disabled(model.isLoading || model.isSaving)
            Button {
              model.requestSave()
            }
            label: {
              Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .tint(AppPalette.signal)
            .accessibilityLabel("Save zones")
            .disabled(!model.isDirty || model.isLoading || model.isSaving)
          }
        }
        .padding(12)

        VStack {
          HStack(spacing: 8) {
            Text("Zones · r\(document.revision)")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.white)
              .padding(.horizontal, 10)
              .padding(.vertical, 7)
              .background(.black.opacity(0.62), in: Capsule())
            if model.repinMode {
              Text("Reviewing camera shift")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.warning)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.black.opacity(0.62), in: Capsule())
            }
          }
          .padding(12)
          Spacer()
          if let message = model.message {
            Text(message)
              .font(.caption)
              .foregroundStyle(model.messageIsError ? AppPalette.warning : .white)
              .lineLimit(2)
              .padding(.horizontal, 10)
              .padding(.vertical, 7)
              .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
              .padding(12)
          }
        }
      }
    }
    .ignoresSafeArea()
  }

  private func fittedCanvasSize(
    frame: SourceFrameSize,
    in available: CGSize
  ) -> CGSize {
    let width = min(available.width, available.height * frame.aspectRatio)
    return CGSize(width: width, height: width / frame.aspectRatio)
  }
}

private struct ZoneEditorControls: View {
  @Bindable var model: NativeZoneEditorModel

  var body: some View {
    SectionCard("Authoritative ZoneSpec", eyebrow: "Native editor") {
      if let document = model.document {
        Text("Revision \(document.revision) · \(document.cameraID)")
          .font(.subheadline.monospacedDigit())
          .foregroundStyle(AppPalette.ink)
      }
      if model.isDirty {
        Label(
          "Unsaved changes are stored on this phone until the gateway acknowledges Save.",
          systemImage: "square.and.pencil"
        )
        .font(.footnote)
        .foregroundStyle(AppPalette.warning)
      }
      if let message = model.message {
        Text(message)
          .font(.footnote)
          .foregroundStyle(model.messageIsError ? AppPalette.warning : AppPalette.teal)
      }
      HStack(spacing: 10) {
        Button("Reload", systemImage: "arrow.clockwise") {
          model.requestReload()
        }
        .buttonStyle(.bordered)
        .disabled(model.isLoading || model.isSaving)
        .frame(maxWidth: .infinity)

        Button("Check alignment", systemImage: "scope") {
          model.requestAlignmentCheck()
        }
        .buttonStyle(.bordered)
        .tint(AppPalette.teal)
        .disabled(model.isLoading || model.isSaving || model.isCheckingAlignment)
        .frame(maxWidth: .infinity)
      }

      HStack(spacing: 10) {
        Button(
          model.repinMode ? "Cancel shift" : "Review shift",
          systemImage: "camera.metering.center.weighted"
        ) {
          model.toggleRepin()
        }
        .buttonStyle(.bordered)
        .tint(AppPalette.warning)
        .disabled(model.isLoading || model.isSaving)
        .frame(maxWidth: .infinity)

        Button("Save", systemImage: "square.and.arrow.down") {
          model.requestSave()
        }
        .buttonStyle(.borderedProminent)
        .tint(AppPalette.signal)
        .disabled(!model.isDirty || model.isLoading || model.isSaving)
        .frame(maxWidth: .infinity)
      }
      if model.repinMode {
        Text(
          "This is a manual fallback. Detector matches are only suggestions; Save applies one reviewed similarity transform to zones and landmarks atomically."
        )
        .font(.caption)
        .foregroundStyle(AppPalette.warning)
      } else if model.registrationMatchesCurrentZoneSpec {
        Text(
          "Automatic recovery is runtime-only. It aligns this observed frame without changing the authoritative ZoneSpec."
        )
        .font(.caption)
        .foregroundStyle(AppPalette.muted)
      }
    }
  }
}

private struct ZoneAlignmentCard: View {
  let report: ZoneRegistrationReport
  let isCurrent: Bool
  let isChecking: Bool

  var body: some View {
    let scene = report.sceneValidity
    let level = scene?.level ?? "unknown"
    let valid = level == "valid" && isCurrent
    let inliers = report.landmarks.filter { $0.inlier == true }.count
    SectionCard("Camera alignment", eyebrow: "Detector runtime") {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: valid ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(valid ? AppPalette.teal : AppPalette.warning)
        VStack(alignment: .leading, spacing: 4) {
          Text(alignmentTitle(valid: valid, level: level))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppPalette.ink)
          Text(
            scene?.reason?.replacingOccurrences(of: "_", with: " ")
              ?? "No detector registration report is available."
          )
          .font(.footnote)
          .foregroundStyle(AppPalette.muted)
        }
        Spacer(minLength: 0)
        if isChecking {
          ProgressView()
            .controlSize(.small)
            .tint(AppPalette.teal)
        }
      }

      if !isCurrent, scene?.zoneSpec != nil {
        Text("This report belongs to a different ZoneSpec revision, so it is not drawn over this editor.")
          .font(.caption)
          .foregroundStyle(AppPalette.warning)
      }

      if let scene {
        let summary = [
          scene.translationXPx.map { "x \(format($0)) px" },
          scene.translationYPx.map { "y \(format($0)) px" },
          scene.rotationDegrees.map { "θ \(format($0))°" },
          scene.scale.map { "scale \(format($0, digits: 3))" },
          scene.residualPx.map { "residual \(format($0)) px" },
        ]
        .compactMap { $0 }
        if !summary.isEmpty {
          Text(summary.joined(separator: " · "))
            .font(.caption.monospacedDigit())
            .foregroundStyle(AppPalette.muted)
        }
      }

      Text(
        "\(inliers)/\(report.landmarks.count) inliers"
          + (scene?.recoveryStreak.map { " · stable \($0) samples" } ?? "")
      )
      .font(.caption.monospacedDigit())
      .foregroundStyle(valid ? AppPalette.teal : AppPalette.warning)
    }
  }

  private func alignmentTitle(valid: Bool, level: String) -> String {
    guard valid else {
      return level == "valid" ? "Registration does not match this editor" : "Automatic registration unavailable"
    }
    return report.automaticRecoveryEnabled == true
      ? "Automatic runtime correction applied"
      : "Scene registration valid"
  }

  private func format(_ value: Double, digits: Int = 1) -> String {
    value.formatted(.number.precision(.fractionLength(digits)))
  }
}

@Observable
@MainActor
private final class NativeZoneEditorModel {
  let endpoint: GatewayEndpoint
  private let gateway: any ZoneGatewayServing
  private let draftStore: any ZoneDraftStoring

  private(set) var document: ZoneSpecDocument?
  private(set) var baselineImage: UIImage?
  private(set) var runtimeStatus: ZoneRuntimeStatus?
  private(set) var registration: ZoneRegistrationReport?
  private(set) var eTag: String?
  private(set) var isLoading = false
  private(set) var isSaving = false
  private(set) var isCheckingAlignment = false
  private(set) var isDirty = false
  private(set) var repinMode = false
  private(set) var repinMoves: [Int: SourcePoint] = [:]
  private var wasDirtyBeforeRepin = false
  private(set) var message: String?
  private(set) var messageIsError = false
  private(set) var loadGeneration = 0
  private(set) var draftGeneration = 0
  private(set) var saveGeneration = 0
  private(set) var alignmentGeneration = 0

  var registrationMatchesCurrentZoneSpec: Bool {
    guard
      let document,
      let eTag,
      let zoneSpec = registration?.sceneValidity?.zoneSpec,
      registration?.sceneValidity?.level == "valid",
      zoneSpec.schema == "swift-edge-vision.zone-spec/v1",
      zoneSpec.revision == document.revision,
      zoneSpec.cameraId == document.cameraID,
      let reportedHash = zoneSpec.contentSha256
    else {
      return false
    }
    return reportedHash.caseInsensitiveCompare(Self.unquotedETag(eTag)) == .orderedSame
  }

  var displayTransform: ZoneRegistrationTransform? {
    guard !repinMode, registrationMatchesCurrentZoneSpec,
      let scene = registration?.sceneValidity
    else {
      return nil
    }
    return ZoneRegistrationTransform(sceneValidity: scene)
  }

  init(
    endpoint: GatewayEndpoint,
    gateway: (any ZoneGatewayServing)? = nil,
    draftStore: (any ZoneDraftStoring)? = nil
  ) {
    self.endpoint = endpoint
    self.gateway = gateway ?? GatewayOperationsClient(endpoint: endpoint)
    self.draftStore = draftStore ?? UserDefaultsZoneDraftStore()
  }

  func requestReload() {
    guard !isSaving else { return }
    loadGeneration += 1
  }

  func requestSave() {
    guard isDirty, !isLoading, !isSaving else { return }
    saveGeneration += 1
  }

  func requestAlignmentCheck() {
    guard !isLoading, !isSaving, !isCheckingAlignment else { return }
    alignmentGeneration += 1
  }

  func load() async {
    guard !isSaving else { return }
    let generation = loadGeneration
    isLoading = true
    defer {
      if generation == loadGeneration { isLoading = false }
    }

    async let specTask = gateway.loadZoneSpec()
    async let baselineTask = gateway.loadZoneBaseline(fresh: false)
    async let runtimeTask = gateway.loadZoneRuntimeStatus()
    async let registrationTask = gateway.loadZoneRegistration()
    async let draftTask = draftStore.loadDraft(for: endpoint)

    do {
      let loaded = try await specTask
      guard !Task.isCancelled, generation == loadGeneration else { return }
      let localDraft = try? await draftTask
      document = localDraft?.eTag == loaded.eTag ? localDraft?.document : loaded.document
      repinMoves = localDraft?.eTag == loaded.eTag ? localDraft?.repinMoves ?? [:] : [:]
      repinMode = localDraft?.eTag == loaded.eTag
        && (localDraft?.repinMode == true || !(localDraft?.repinMoves.isEmpty ?? true))
      wasDirtyBeforeRepin = localDraft?.eTag == loaded.eTag
        ? localDraft?.wasDirtyBeforeRepin ?? repinMode
        : false
      eTag = loaded.eTag
      isDirty = localDraft?.eTag == loaded.eTag
      if localDraft != nil, localDraft?.eTag != loaded.eTag {
        await draftStore.removeDraft(for: endpoint)
      }
      message = isDirty ? "Recovered unsaved native draft." : nil
      messageIsError = false
    } catch is CancellationError {
      return
    } catch {
      guard generation == loadGeneration else { return }
      if (error as? GatewayOperationsError)?.isUnauthorized == true {
        message =
          "Token missing or wrong. The backend answered 401; enter its token in the backend settings."
      } else if document == nil {
        message =
          "The gateway did not provide a verified ZoneSpec. Check the private connection and try again."
      } else if isDirty {
        message = "Refresh failed; the unsaved native draft is preserved."
      } else {
        message = "Refresh failed; showing the last verified ZoneSpec."
      }
      messageIsError = true
    }

    do {
      let data = try await baselineTask
      guard !Task.isCancelled, generation == loadGeneration else { return }
      baselineImage = UIImage(data: data)
    } catch {
      if generation == loadGeneration, baselineImage == nil {
        message =
          "The zone snapshot is unavailable. Geometry remains protected until a baseline can be loaded."
        messageIsError = true
      }
    }

    do {
      let status = try await runtimeTask
      guard !Task.isCancelled, generation == loadGeneration else { return }
      runtimeStatus = status
    } catch {
      if generation == loadGeneration { runtimeStatus = nil }
    }

    do {
      let loadedRegistration = try await registrationTask
      guard !Task.isCancelled, generation == loadGeneration else { return }
      registration = loadedRegistration
    } catch {
      // Keep the last coherent snapshot visible when a flaky gateway fails.
    }
  }

  func checkAlignment() async {
    guard !isCheckingAlignment else { return }
    isCheckingAlignment = true
    defer { isCheckingAlignment = false }

    do {
      let request = try await gateway.requestZoneRegistrationSample()
      let previous = request.previousSampledAtMonotonicSeconds
      var latest: ZoneRegistrationReport?
      var receivedFreshSample = previous == nil
      for attempt in 0..<8 {
        try Task.checkCancellation()
        let candidate = try await gateway.loadZoneRegistration()
        latest = candidate
        let sampled = candidate.sceneValidity?.sampledAtMonotonicSeconds
        let isFresh: Bool
        if let previous {
          isFresh = (sampled ?? previous) > previous
        } else {
          isFresh = true
        }
        if isFresh {
          receivedFreshSample = true
          break
        }
        if attempt < 7 {
          try await Task.sleep(for: .milliseconds(500))
        }
      }
      guard !Task.isCancelled else { return }
      guard receivedFreshSample else {
        throw GatewayOperationsError.staleRegistrationSample
      }
      if let latest { registration = latest }
      baselineImage = try await freshBaselineOrKeepExisting()
      message = registrationMatchesCurrentZoneSpec
        ? "Alignment checked against a fresh camera sample. Runtime recovery remains non-persistent."
        : "Alignment was sampled, but no matching valid runtime correction is active. Review the landmark evidence."
      messageIsError = false
    } catch is CancellationError {
      return
    } catch {
      message = Self.alignmentFailureMessage(for: error)
      messageIsError = true
    }
  }

  func persistDraft() async {
    guard isDirty else {
      await draftStore.removeDraft(for: endpoint)
      return
    }
    guard let document, let eTag else { return }
    let draft = ZoneDraft(
      eTag: eTag,
      document: document,
      repinMoves: repinMoves,
      repinMode: repinMode,
      wasDirtyBeforeRepin: wasDirtyBeforeRepin
    )
    do {
      try await draftStore.saveDraft(draft, for: endpoint)
    } catch {
      message =
        "This phone could not save the zone draft. Keep the app open until the gateway acknowledges Save."
      messageIsError = true
    }
  }

  func moveVertex(zoneName: String, index: Int, to point: SourcePoint) {
    guard !isSaving else { return }
    do {
      try document?.moveVertex(zoneName: zoneName, index: index, to: point)
      markDirty()
    } catch {
      setInvalidGeometryMessage()
    }
  }

  func moveLandmark(index: Int, to point: SourcePoint) {
    guard !isSaving else { return }
    do {
      try document?.moveLandmark(index: index, to: point)
      markDirty()
    } catch {
      setInvalidGeometryMessage()
    }
  }

  func moveZone(named name: String, by delta: SourcePoint) {
    guard !isSaving else { return }
    do {
      try document?.translateZone(named: name, by: delta)
      markDirty()
    } catch {
      setInvalidGeometryMessage()
    }
  }

  func moveRepinLandmark(index: Int, to point: SourcePoint) {
    guard repinMode, let frameSize = document?.frameSize else { return }
    repinMoves[index] = point.clamped(to: frameSize)
    markDirty()
  }

  func toggleRepin() {
    guard !isSaving else { return }
    if repinMode {
      repinMode = false
      repinMoves = [:]
      isDirty = wasDirtyBeforeRepin
      draftGeneration += 1
    } else {
      wasDirtyBeforeRepin = isDirty
      repinMode = true
      prefillManualRepinFromRegistration()
    }
  }

  func save() async {
    guard let document, let eTag, isDirty, !isSaving else { return }
    isSaving = true
    defer { isSaving = false }

    do {
      var candidate = document
      if repinMode {
        try candidate.applyCameraRepin(movedLandmarks: repinMoves)
      }
      // Save the exact outbound revision locally before the network operation.
      // If SwiftUI cancels this task or the gateway reply is lost, relaunching
      // recovers the candidate rather than the pre-repin geometry.
      try await draftStore.saveDraft(
        ZoneDraft(
          eTag: eTag,
          document: candidate,
          repinMoves: [:],
          repinMode: false,
          wasDirtyBeforeRepin: false
        ),
        for: endpoint
      )
      try Task.checkCancellation()
      let response = try await gateway.saveZoneSpec(candidate, ifMatch: eTag)
      guard !Task.isCancelled else { return }
      self.document = candidate
      repinMoves = [:]
      repinMode = false
      wasDirtyBeforeRepin = false
      self.eTag = response.eTag
      isDirty = false
      await draftStore.removeDraft(for: endpoint)
      message =
        response.deviceUpdate == "ok"
        ? "Saved. Detector and notifier acknowledged the new revision."
        : "Saved persistently; runtime acknowledgement is incomplete. Spatial alerts may remain paused."
      messageIsError = response.deviceUpdate != "ok"
      requestReload()
    } catch is CancellationError {
      message =
        "Save was interrupted before acknowledgement. The local draft remains, and retrying is safe with the revision token."
      messageIsError = true
    } catch {
      message = Self.saveFailureMessage(for: error)
      messageIsError = true
    }
  }

  private func markDirty() {
    isDirty = true
    message = nil
    messageIsError = false
    draftGeneration += 1
  }

  private func prefillManualRepinFromRegistration() {
    guard let document, registrationMatchesCurrentZoneSpec else { return }
    let evidence = registration?.landmarks ?? []
    let matches: [String: SourcePoint] = Dictionary(
      uniqueKeysWithValues: evidence.compactMap { evidence in
        guard evidence.inlier == true, let point = evidence.matchedPoint else { return nil }
        return (evidence.name, point.clamped(to: document.frameSize))
      }
    )
    let suggestedMoves: [Int: SourcePoint] = Dictionary(uniqueKeysWithValues: document.landmarks.compactMap { landmark in
      matches[landmark.name].map { (landmark.index, $0) }
    })
    guard suggestedMoves.count >= 2 else { return }
    repinMoves = suggestedMoves
    markDirty()
    message = "Detector matches are prefilled as a manual proposal. Review them, then Save to make any change permanent."
    messageIsError = false
  }

  private func freshBaselineOrKeepExisting() async throws -> UIImage? {
    let data = try await gateway.loadZoneBaseline(fresh: true)
    return UIImage(data: data) ?? baselineImage
  }

  private static func unquotedETag(_ eTag: String) -> String {
    eTag.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
  }

  private static func alignmentFailureMessage(for error: any Error) -> String {
    if let error = error as? GatewayOperationsError {
      switch error {
      case .httpStatus(502), .httpStatus(503), .httpStatus(504):
        return "A fresh camera sample is unavailable. The last verified alignment remains visible; try again when the camera reconnects."
      case .httpStatus(401), .httpStatus(403):
        return error == .httpStatus(401)
          ? "Token missing or wrong. Enter the backend token in settings; alignment was not changed."
          : "Gateway authorization failed. Alignment was not changed."
      case .staleRegistrationSample:
        return "The detector did not return a newer alignment sample. The last verified alignment remains visible; retrying is safe."
      default:
        break
      }
    }
    if let error = error as? URLError, error.code == .timedOut {
      return "Alignment check timed out. The last verified alignment remains visible; retrying is safe."
    }
    return "The connection ended before alignment could be checked. The authoritative ZoneSpec was not changed."
  }

  private func setInvalidGeometryMessage() {
    message = "This edit could not be applied to the loaded ZoneSpec. Reload before trying again."
    messageIsError = true
  }

  private static func saveFailureMessage(for error: any Error) -> String {
    guard let error = error as? GatewayOperationsError else {
      if let urlError = error as? URLError, urlError.code == .timedOut {
        return
          "Save timed out before acknowledgement. The local draft remains; reload before deciding whether to retry."
      }
      return
        "The connection ended before acknowledgement. The local draft remains and retrying is safe with the revision token."
    }
    switch error {
    case .httpStatus(401), .httpStatus(403):
      return error == .httpStatus(401)
        ? "Token missing or wrong. Enter the backend token in settings; the local draft remains on this phone."
        : "Gateway authorization failed. The local draft remains on this phone."
    case .httpStatus(409):
      return "Save conflict: another editor or revision won. Reload, review, then reapply changes."
    case .httpStatus(428), .missingETag:
      return "Save requires a fresh revision token. Reload before trying again."
    case .httpStatus(400), .httpStatus(422), .invalidZoneSpec:
      return "The gateway rejected this zone geometry. The local draft remains for review."
    case .httpStatus(502), .httpStatus(503), .httpStatus(504):
      return
        "The persistent device is unavailable. The local draft remains; try again when it reconnects."
    default:
      return
        "Save was not acknowledged. The local draft remains; reload before deciding whether to retry."
    }
  }
}

private enum ZoneDrag {
  case vertex(zone: String, index: Int)
  case landmark(index: Int)
  case repin(index: Int)
  case zone(name: String, previous: SourcePoint)
}

private struct ZoneEditorCanvas: View {
  let document: ZoneSpecDocument
  let image: UIImage?
  let repinMode: Bool
  let repinMoves: [Int: SourcePoint]
  let registration: ZoneRegistrationReport?
  let displayTransform: ZoneRegistrationTransform?
  let moveVertex: (String, Int, SourcePoint) -> Void
  let moveLandmark: (Int, SourcePoint) -> Void
  let moveZone: (String, SourcePoint) -> Void
  let moveRepinLandmark: (Int, SourcePoint) -> Void
  @State private var drag: ZoneDrag?

  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      ZStack {
        if let image {
          Image(uiImage: image)
            .resizable()
            .scaledToFit()
        } else {
          Rectangle()
            .fill(AppPalette.raised)
            .overlay {
              ProgressView("Loading baseline…")
                .tint(AppPalette.signal)
            }
        }
        ZoneCanvasDrawing(
          document: document,
          repinMode: repinMode,
          repinMoves: repinMoves,
          registration: registration,
          displayTransform: displayTransform
        )
      }
      .contentShape(Rectangle())
      .gesture(dragGesture(in: size))
    }
    .aspectRatio(document.frameSize.aspectRatio, contentMode: .fit)
    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .stroke(AppPalette.line, lineWidth: 1)
    }
  }

  private func dragGesture(in size: CGSize) -> some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { value in
        let point = sourcePoint(for: value.location, size: size)
        if let drag {
          switch drag {
          case .vertex(let zone, let index):
            moveVertex(zone, index, point)
          case .landmark(let index):
            moveLandmark(index, point)
          case .repin(let index):
            moveRepinLandmark(index, point)
          case .zone(let name, let previous):
            moveZone(name, SourcePoint(x: point.x - previous.x, y: point.y - previous.y))
            self.drag = .zone(name: name, previous: point)
          }
        } else {
          drag = selection(near: point, displaySize: size)
        }
      }
      .onEnded { _ in
        drag = nil
      }
  }

  private func selection(near point: SourcePoint, displaySize: CGSize) -> ZoneDrag? {
    let hitRadius = 22.0 * document.frameSize.width / max(displaySize.width, 1)
    if repinMode {
      return document.landmarks.compactMap { landmark in
        let current = repinMoves[landmark.index] ?? landmark.point
        return distance(current, point) < hitRadius ? ZoneDrag.repin(index: landmark.index) : nil
      }
      .first
    }
    for zone in document.zones {
      for (index, vertex) in zone.points.enumerated() where distance(vertex, point) < hitRadius {
        return .vertex(zone: zone.name, index: index)
      }
    }
    for landmark in document.landmarks where distance(landmark.point, point) < hitRadius {
      return .landmark(index: landmark.index)
    }
    for zone in document.zones where contains(point, polygon: zone.points) {
      return .zone(name: zone.name, previous: point)
    }
    return nil
  }

  private func sourcePoint(for location: CGPoint, size: CGSize) -> SourcePoint {
    let observed = SourcePoint(
      x: location.x * document.frameSize.width / max(size.width, 1),
      y: location.y * document.frameSize.height / max(size.height, 1)
    )
    return (displayTransform?.inverted(observed) ?? observed).clamped(to: document.frameSize)
  }

  private func distance(_ first: SourcePoint, _ second: SourcePoint) -> Double {
    hypot(first.x - second.x, first.y - second.y)
  }

  private func contains(_ point: SourcePoint, polygon: [SourcePoint]) -> Bool {
    guard polygon.count >= 3 else { return false }
    var contains = false
    for index in polygon.indices {
      let next =
        polygon.index(after: index) == polygon.endIndex
        ? polygon.startIndex : polygon.index(after: index)
      let first = polygon[index]
      let second = polygon[next]
      let intersects =
        (first.y > point.y) != (second.y > point.y)
        && point.x < (second.x - first.x) * (point.y - first.y)
          / ((second.y - first.y) == 0 ? 0.000_001 : (second.y - first.y)) + first.x
      if intersects { contains.toggle() }
    }
    return contains
  }
}

private struct ZoneCanvasDrawing: View {
  let document: ZoneSpecDocument
  let repinMode: Bool
  let repinMoves: [Int: SourcePoint]
  let registration: ZoneRegistrationReport?
  let displayTransform: ZoneRegistrationTransform?

  var body: some View {
    Canvas { context, size in
      let scaleX = size.width / document.frameSize.width
      let scaleY = size.height / document.frameSize.height
      for (offset, zone) in document.zones.enumerated() {
        guard let first = zone.points.first else { continue }
        let color = zoneColor(offset)
        var path = Path()
        let firstDisplayed = displayPoint(first)
        path.move(to: CGPoint(x: firstDisplayed.x * scaleX, y: firstDisplayed.y * scaleY))
        for point in zone.points.dropFirst() {
          let displayed = displayPoint(point)
          path.addLine(to: CGPoint(x: displayed.x * scaleX, y: displayed.y * scaleY))
        }
        path.closeSubpath()
        context.fill(path, with: .color(color.opacity(0.18)))
        context.stroke(path, with: .color(color), lineWidth: 2)
        for point in zone.points {
          let displayed = displayPoint(point)
          let handle = CGRect(
            x: displayed.x * scaleX - 5, y: displayed.y * scaleY - 5, width: 10, height: 10)
          context.fill(
            Path(roundedRect: handle, cornerRadius: 2), with: .color(color.opacity(0.78)))
          context.stroke(
            Path(roundedRect: handle, cornerRadius: 2), with: .color(color), lineWidth: 1)
        }
        let center = displayPoint(centroid(of: zone.points))
        context.draw(
          Text(zone.name.replacingOccurrences(of: "_", with: " "))
            .font(.caption2.weight(.bold))
            .foregroundColor(color),
          at: CGPoint(x: center.x * scaleX, y: center.y * scaleY)
        )
      }
      for landmark in document.landmarks {
        let original = landmark.point
        let proposed = repinMoves[landmark.index]
        if let proposed, repinMode {
          var connector = Path()
          connector.move(to: CGPoint(x: original.x * scaleX, y: original.y * scaleY))
          connector.addLine(to: CGPoint(x: proposed.x * scaleX, y: proposed.y * scaleY))
          context.stroke(
            connector, with: .color(.pink.opacity(0.7)),
            style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        let point = repinMode ? (proposed ?? original) : displayPoint(original)
        let center = CGPoint(x: point.x * scaleX, y: point.y * scaleY)
        var cross = Path()
        cross.move(to: CGPoint(x: center.x - 8, y: center.y))
        cross.addLine(to: CGPoint(x: center.x + 8, y: center.y))
        cross.move(to: CGPoint(x: center.x, y: center.y - 8))
        cross.addLine(to: CGPoint(x: center.x, y: center.y + 8))
        context.stroke(cross, with: .color(proposed == nil ? .yellow : .pink), lineWidth: 2)
      }
      if displayTransform != nil {
        for evidence in registration?.landmarks ?? [] {
          guard let reference = evidence.referencePoint, let matched = evidence.matchedPoint else { continue }
          let predicted = displayPoint(reference)
          let color = landmarkEvidenceColor(evidence)
          var connector = Path()
          connector.move(to: CGPoint(x: predicted.x * scaleX, y: predicted.y * scaleY))
          connector.addLine(to: CGPoint(x: matched.x * scaleX, y: matched.y * scaleY))
          context.stroke(
            connector,
            with: .color(color.opacity(0.7)),
            style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
          )
          let center = CGPoint(x: matched.x * scaleX, y: matched.y * scaleY)
          context.fill(Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)), with: .color(color))
        }
      }
    }
  }

  private func zoneColor(_ index: Int) -> Color {
    [AppPalette.signal, AppPalette.teal, .purple, .blue, .green][index % 5]
  }

  private func centroid(of points: [SourcePoint]) -> SourcePoint {
    SourcePoint(
      x: points.reduce(0) { $0 + $1.x } / Double(points.count),
      y: points.reduce(0) { $0 + $1.y } / Double(points.count)
    )
  }

  private func displayPoint(_ point: SourcePoint) -> SourcePoint {
    guard !repinMode else { return point }
    return displayTransform?.apply(point) ?? point
  }

  private func landmarkEvidenceColor(_ evidence: ZoneRegistrationLandmark) -> Color {
    if evidence.inlier == true { return AppPalette.teal }
    if evidence.confident == true { return AppPalette.warning }
    return .red
  }
}

private struct ZoneLegend: View {
  let document: ZoneSpecDocument
  let repinMoves: [Int: SourcePoint]
  let registration: ZoneRegistrationReport?

  var body: some View {
    SectionCard(
      "Geometry",
      eyebrow: "Source frame \(Int(document.frameSize.width)) × \(Int(document.frameSize.height))"
    ) {
      ForEach(document.zones) { zone in
        HStack {
          Text(zone.name.replacingOccurrences(of: "_", with: " ").capitalized)
            .foregroundStyle(AppPalette.ink)
          Spacer()
          Text("\(zone.points.count) points")
            .font(.caption.monospacedDigit())
            .foregroundStyle(AppPalette.muted)
        }
      }
      Divider().overlay(AppPalette.line)
      ForEach(document.landmarks) { landmark in
        HStack {
          Text(landmark.name.replacingOccurrences(of: "_", with: " ").capitalized)
            .font(.footnote)
            .foregroundStyle(AppPalette.ink)
          Spacer()
          let point = repinMoves[landmark.index] ?? landmark.point
          Text("\(Int(point.x)), \(Int(point.y))")
            .font(.caption.monospacedDigit())
            .foregroundStyle(repinMoves[landmark.index] == nil ? AppPalette.muted : .pink)
        }
      }
      if let registration {
        Divider().overlay(AppPalette.line)
        ForEach(registration.landmarks) { evidence in
          HStack(alignment: .firstTextBaseline) {
            Circle()
              .fill(landmarkEvidenceColor(evidence))
              .frame(width: 8, height: 8)
            Text(evidence.name.replacingOccurrences(of: "_", with: " ").capitalized)
              .font(.caption)
              .foregroundStyle(AppPalette.ink)
            Spacer()
            Text(evidenceLabel(evidence))
              .font(.caption.monospacedDigit())
              .foregroundStyle(landmarkEvidenceColor(evidence))
          }
        }
      }
    }
  }

  private func evidenceLabel(_ evidence: ZoneRegistrationLandmark) -> String {
    guard let score = evidence.score else {
      return evidence.confident == true ? "not fit" : "unavailable"
    }
    return (evidence.inlier == true ? "inlier" : "outlier")
      + " · " + String(Int((score * 100).rounded())) + "%"
  }

  private func landmarkEvidenceColor(_ evidence: ZoneRegistrationLandmark) -> Color {
    if evidence.inlier == true { return AppPalette.teal }
    if evidence.confident == true { return AppPalette.warning }
    return .red
  }
}

private struct ZoneRuntimeCard: View {
  let status: ZoneRuntimeStatus

  var body: some View {
    let consumersReady = status.consumers.allSatisfy {
      $0.loaded == true && $0.sceneLevel == "valid"
    }
    SectionCard("Runtime acknowledgement", eyebrow: "Gateway") {
      Label(
        consumersReady
          ? "Exact revision acknowledged; scene valid"
          : "Spatial alerts paused or acknowledgement incomplete",
        systemImage: consumersReady ? "checkmark.shield.fill" : "exclamationmark.triangle.fill"
      )
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(consumersReady ? AppPalette.teal : AppPalette.warning)
      ForEach(status.consumers) { consumer in
        HStack(alignment: .top) {
          Text(consumer.name.capitalized)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AppPalette.ink)
          Spacer()
          Text(consumer.sceneLevel ?? (consumer.loaded == true ? "unknown" : "not acknowledged"))
            .font(.caption.monospaced())
            .foregroundStyle(consumer.sceneLevel == "valid" ? AppPalette.teal : AppPalette.warning)
        }
        if let reason = consumer.sceneReason, consumer.sceneLevel != "valid" {
          Text(reason.replacingOccurrences(of: "_", with: " "))
            .font(.caption)
            .foregroundStyle(AppPalette.muted)
        }
      }
    }
  }
}
