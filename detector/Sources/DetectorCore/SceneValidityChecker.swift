import Foundation

/// Owned luma from the 320x180 motion tap. The C callback copies only the
/// sampled frames, not every frame.
public struct SceneLumaFrame: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    public let monotonicSeconds: Double
    /// Foreground fraction from the EWMA motion pass on the same frame.
    public let foregroundFraction: Double
    /// EWMA foreground mask for image-quality samples; nil for registration.
    /// Never serialized.
    public let foregroundMask: [UInt8]?

    public init(
        width: Int,
        height: Int,
        pixels: [UInt8],
        monotonicSeconds: Double,
        foregroundFraction: Double = 0,
        foregroundMask: [UInt8]? = nil
    ) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.monotonicSeconds = monotonicSeconds
        self.foregroundFraction = foregroundFraction
        self.foregroundMask = foregroundMask
    }
}

public enum SceneValidityLevel: String, Sendable, Codable, Equatable {
    case valid
    case suspect
    case invalid
}

/// Detector-owned scene registration state carried on every detection frame.
/// The similarity transform is in source-frame coordinates and may be applied
/// only while `level == .valid`.
public struct SceneValiditySnapshot: Sendable, Codable, Equatable {
    public let level: SceneValidityLevel
    public let reason: String
    public let zoneSpec: ZoneSpecAcknowledgement
    public let confidentLandmarks: Int
    public let totalLandmarks: Int
    public let translationX: Double
    public let translationY: Double
    public let rotationDegrees: Double
    public let scale: Double
    public let residualPx: Double
    public let displacementStreak: Int
    public let recoveryStreak: Int
    public let sampledAtMonotonicSeconds: Double?

    public init(
        level: SceneValidityLevel,
        reason: String,
        zoneSpec: ZoneSpecAcknowledgement,
        confidentLandmarks: Int,
        totalLandmarks: Int,
        translationX: Double = 0,
        translationY: Double = 0,
        rotationDegrees: Double = 0,
        scale: Double = 1,
        residualPx: Double = 0,
        displacementStreak: Int = 0,
        recoveryStreak: Int = 0,
        sampledAtMonotonicSeconds: Double? = nil
    ) {
        self.level = level
        self.reason = reason
        self.zoneSpec = zoneSpec
        self.confidentLandmarks = confidentLandmarks
        self.totalLandmarks = totalLandmarks
        self.translationX = translationX
        self.translationY = translationY
        self.rotationDegrees = rotationDegrees
        self.scale = scale
        self.residualPx = residualPx
        self.displacementStreak = displacementStreak
        self.recoveryStreak = recoveryStreak
        self.sampledAtMonotonicSeconds = sampledAtMonotonicSeconds
    }

    enum CodingKeys: String, CodingKey {
        case level, reason, scale
        case zoneSpec = "zone_spec"
        case confidentLandmarks = "confident_landmarks"
        case totalLandmarks = "total_landmarks"
        case translationX = "translation_x_px"
        case translationY = "translation_y_px"
        case rotationDegrees = "rotation_degrees"
        case residualPx = "residual_px"
        case displacementStreak = "displacement_streak"
        case recoveryStreak = "recovery_streak"
        case sampledAtMonotonicSeconds = "sampled_at_monotonic_seconds"
    }

    /// Map an observed source-frame point back into the immutable ZoneSpec
    /// reference coordinate system using the inverse fitted similarity.
    public func referencePoint(forObserved point: PixelPoint) -> PixelPoint? {
        guard level == .valid,
              translationX.isFinite, translationY.isFinite,
              rotationDegrees.isFinite, scale.isFinite,
              scale > 1e-9 else {
            return nil
        }
        let radians = rotationDegrees * .pi / 180
        let a = scale * cos(radians)
        let b = scale * sin(radians)
        let denominator = a * a + b * b
        guard denominator > 1e-12 else { return nil }
        let x = point.x - translationX
        let y = point.y - translationY
        return PixelPoint(
            x: (a * x + b * y) / denominator,
            y: (-b * x + a * y) / denominator
        )
    }
}

/// Per-landmark evidence, served only by the registration endpoint rather
/// than on every detection frame.
public struct SceneLandmarkDiagnostic: Sendable, Codable, Equatable {
    public let name: String
    public let templateVariantID: String?
    public let score: Double?
    public let nccMinimum: Double
    public let referenceX: Double
    public let referenceY: Double
    public let matchedX: Double?
    public let matchedY: Double?
    public let offsetX: Double?
    public let offsetY: Double?
    public let confident: Bool
    public let inlier: Bool

    enum CodingKeys: String, CodingKey {
        case name, score, confident, inlier
        case templateVariantID = "template_variant_id"
        case nccMinimum = "ncc_minimum"
        case referenceX = "reference_x_px"
        case referenceY = "reference_y_px"
        case matchedX = "matched_x_px"
        case matchedY = "matched_y_px"
        case offsetX = "offset_x_px"
        case offsetY = "offset_y_px"
    }
}

public struct SceneRegistrationReport: Sendable, Codable, Equatable {
    public let sceneValidity: SceneValiditySnapshot
    public let landmarks: [SceneLandmarkDiagnostic]
    public let automaticRecoveryEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case sceneValidity = "scene_validity"
        case landmarks
        case automaticRecoveryEnabled = "automatic_recovery_enabled"
    }
}

/// Periodic landmark registration by zero-normalized cross-correlation and a
/// single similarity fit. Small motion is applied immediately; with automatic
/// recovery enabled, a larger transform is accepted after several confident
/// samples. Weak evidence (IR, occlusion, exposure change) is `.suspect`,
/// never a camera move.
public actor SceneValidityChecker {
    enum TranslationEvidence: Equatable {
        case belowThreshold
        case boundaryBelowThreshold
        case boundaryAboveThreshold
        case aboveThreshold
    }

    struct TranslationProgress: Equatable {
        let level: SceneValidityLevel
        let reason: String?
        let streak: Int
        let latchesInvalid: Bool
    }

    typealias RecheckSleeper = @Sendable (Duration) async throws -> Void

    static let defaultRecheckDelay: Duration = .seconds(15)
    static let defaultMaximumRecheckAttempts = 2

    private typealias Template = LandmarkMatcher.Template
    private typealias Match = LandmarkMatcher.Match
    private typealias Similarity = LandmarkMatcher.Similarity

    private var zones: SceneZones
    private var templates: [Template]
    private var landmarkCount: Int { zones.spec.calibrationLandmarks.count }
    private var current: SceneValiditySnapshot
    private var displacementStreak = 0
    private var invalidRevision: Int?
    private var recoveryCandidate: Similarity?
    private var recoveryStreak = 0
    private var acceptedRecovery: Similarity?
    private var latestLandmarkDiagnostics: [SceneLandmarkDiagnostic] = []
    private var lastFrame: SceneLumaFrame?
    private var recheckDelay = SceneValidityChecker.defaultRecheckDelay
    private var maximumRecheckAttempts = SceneValidityChecker.defaultMaximumRecheckAttempts
    private var recheckSleeper: RecheckSleeper = { try await Task.sleep(for: $0) }
    private var requestSample: (@Sendable () -> Void)?
    private var recheckAttempts = 0
    private var nextRecheckToken = 0
    private var pendingRecheckToken: Int?
    private var pendingRecheckTask: Task<Void, Never>?

    public init(zones: SceneZones) {
        self.zones = zones
        self.templates = LandmarkMatcher.makeTemplates(zones.spec)
        self.current = SceneValiditySnapshot(
            level: .suspect,
            reason: "awaiting_landmark_sample",
            zoneSpec: ZoneSpecAcknowledgement(zones),
            confidentLandmarks: 0,
            totalLandmarks: zones.spec.calibrationLandmarks.count
        )
    }

    public func snapshot() -> SceneValiditySnapshot { current }

    public func registrationReport() -> SceneRegistrationReport {
        SceneRegistrationReport(
            sceneValidity: current,
            landmarks: latestLandmarkDiagnostics,
            automaticRecoveryEnabled: zones.spec.calibration.automaticRecovery?.enabled == true
        )
    }

    /// The caller polls registrationReport until the sample timestamp advances.
    @discardableResult
    public func requestImmediateSample() -> Bool {
        guard let requestSample else { return false }
        requestSample()
        return true
    }

    /// Called once the pipeline reader exists. Retry state lives in this actor
    /// so evaluation and ZoneSpec reload cannot race it.
    public func configureRapidRechecks(
        requestSample: @escaping @Sendable () -> Void
    ) {
        configureRapidRechecks(
            delay: Self.defaultRecheckDelay,
            maximumAttempts: Self.defaultMaximumRecheckAttempts,
            sleeper: { try await Task.sleep(for: $0) },
            requestSample: requestSample
        )
    }

    func configureRapidRechecks(
        delay: Duration,
        maximumAttempts: Int,
        sleeper: @escaping RecheckSleeper,
        requestSample: @escaping @Sendable () -> Void
    ) {
        resetRapidRecheckEpisode()
        recheckDelay = delay
        maximumRecheckAttempts = max(0, maximumAttempts)
        recheckSleeper = sleeper
        self.requestSample = requestSample
        if current.sampledAtMonotonicSeconds != nil {
            observeRapidRecheck(current)
        }
    }

    /// Callers cancel and await the luma consumer first, so no evaluation can
    /// start a new episode afterwards.
    public func cancelRapidRechecks() {
        resetRapidRecheckEpisode()
        requestSample = nil
    }

    /// A new revision is the manual recovery boundary: it clears any invalid
    /// latch and stays suspect until a confident sample validates it.
    @discardableResult
    public func updateZoneSpec(_ updated: SceneZones) -> SceneValiditySnapshot {
        resetRapidRecheckEpisode()
        zones = updated
        templates = LandmarkMatcher.makeTemplates(updated.spec)
        displacementStreak = 0
        recoveryCandidate = nil
        recoveryStreak = 0
        acceptedRecovery = nil
        latestLandmarkDiagnostics = []
        invalidRevision = nil
        current = SceneValiditySnapshot(
            level: .suspect,
            reason: "awaiting_landmark_sample",
            zoneSpec: ZoneSpecAcknowledgement(updated),
            confidentLandmarks: 0,
            totalLandmarks: landmarkCount
        )
        // Re-evaluate the last sample now rather than leaving alerts paused
        // until the next periodic sample.
        if let lastFrame {
            _ = evaluateFrame(lastFrame)
        }
        observeRapidRecheck(current)
        return current
    }

    @discardableResult
    public func evaluate(_ frame: SceneLumaFrame) -> SceneValiditySnapshot {
        let snapshot = evaluateFrame(frame)
        observeRapidRecheck(snapshot)
        return snapshot
    }

    private func evaluateFrame(_ frame: SceneLumaFrame) -> SceneValiditySnapshot {
        lastFrame = frame
        let c = zones.spec.calibration
        let expectedPixels = frame.width.multipliedReportingOverflow(by: frame.height)
        guard frame.width == c.tapSize[0], frame.height == c.tapSize[1],
              !expectedPixels.overflow,
              frame.pixels.count == expectedPixels.partialValue else {
            recoveryCandidate = nil
            recoveryStreak = 0
            return setSuspect(
                reason: "tap_shape_mismatch",
                confident: 0,
                sampledAt: frame.monotonicSeconds
            )
        }

        let xScale = Double(frame.width) / Double(zones.spec.frameSize[0])
        let yScale = Double(frame.height) / Double(zones.spec.frameSize[1])
        let variantMatches = templates.compactMap {
            LandmarkMatcher.match(template: $0, in: frame, xScale: xScale, yScale: yScale)
        }
        let rawMatches = zones.spec.calibrationLandmarks.compactMap { landmark in
            LandmarkMatcher.bestAppearanceMatch(variantMatches.filter { $0.match.name == landmark.name })
        }
        let confident = rawMatches
            .filter { $0.match.score >= $0.template.nccMin }
            .map(\.match)
        let confidentNames = Set(confident.map(\.name))
        updateLandmarkDiagnostics(
            rawMatches: rawMatches,
            confidentNames: confidentNames,
            inlierNames: [],
            xScale: xScale,
            yScale: yScale
        )

        guard confident.count >= c.minConfidentLandmarks else {
            // Low NCC is deliberately an observability failure, not evidence of
            // displacement. Lighting/IR and occlusion therefore cannot latch an
            // invalid-camera diagnosis.
            displacementStreak = 0
            recoveryCandidate = nil
            recoveryStreak = 0
            return setSuspect(
                reason: "landmark_evidence_unavailable",
                confident: confident.count,
                sampledAt: frame.monotonicSeconds
            )
        }

        let ordinaryResidualLimit = c.smallTranslationMaxPx / 2
        let admittedResidualLimit = c.automaticRecovery.flatMap { recovery in
            recovery.enabled ? recovery.maxResidualPx : nil
        } ?? ordinaryResidualLimit
        let finalResidualLimitTap = max(0.75, admittedResidualLimit * min(xScale, yScale))
        let hypothesisResidualLimitTap = max(1.5, finalResidualLimitTap * 1.5)
        guard let robust = LandmarkMatcher.fitRobustSimilarity(
            confident,
            hypothesisResidualLimit: hypothesisResidualLimitTap,
            finalResidualLimit: finalResidualLimitTap
        ) else {
            displacementStreak = 0
            recoveryCandidate = nil
            recoveryStreak = 0
            return setSuspect(
                reason: "landmark_consensus_failed",
                confident: 0,
                sampledAt: frame.monotonicSeconds
            )
        }
        let inliers = robust.matches
        let inlierNames = Set(inliers.map(\.name))
        updateLandmarkDiagnostics(
            rawMatches: rawMatches,
            confidentNames: confidentNames,
            inlierNames: inlierNames,
            xScale: xScale,
            yScale: yScale
        )
        guard inliers.count >= c.minConfidentLandmarks else {
            displacementStreak = 0
            recoveryCandidate = nil
            recoveryStreak = 0
            return setSuspect(
                reason: "landmark_consensus_failed",
                confident: inliers.count,
                sampledAt: frame.monotonicSeconds
            )
        }
        let transform = robust.transform

        let tx = transform.tx / xScale
        let ty = transform.ty / yScale
        let residual = transform.maxResidual / min(xScale, yScale)
        let magnitude = hypot(tx, ty)
        let rotation = transform.rotationDegrees
        let scale = transform.scale
        let ack = ZoneSpecAcknowledgement(zones)

        if invalidRevision == zones.spec.revision,
           c.automaticRecovery?.enabled != true {
            current = SceneValiditySnapshot(
                level: .invalid,
                reason: "manual_recalibration_required",
                zoneSpec: ack,
                confidentLandmarks: inliers.count,
                totalLandmarks: landmarkCount,
                translationX: tx,
                translationY: ty,
                rotationDegrees: rotation,
                scale: scale,
                residualPx: residual,
                displacementStreak: displacementStreak,
                sampledAtMonotonicSeconds: frame.monotonicSeconds
            )
            return current
        }

        // Treat magnitude ± residual as the evidence interval. When it
        // straddles the threshold, an estimate at or above it gets one valid
        // hysteresis sample before the sustain streak advances.
        let translationEvidence = Self.translationEvidence(
            magnitude: magnitude,
            residual: residual,
            threshold: c.smallTranslationMaxPx
        )
        let confirmedMagnitude = max(0, magnitude - residual)
        let rotationOrScale = abs(rotation) > c.maxRotationDegrees || abs(scale - 1) > c.maxScaleDelta
        let sourceTransform = Similarity(
            tx: tx,
            ty: ty,
            rotationDegrees: rotation,
            scale: scale,
            maxResidual: residual
        )
        // A small transform whose residual exceeds the ordinary ceiling is
        // still admitted through recovery; otherwise scale jitter near
        // maxScaleDelta would reset a recovery streak.
        let outsideSmallRegistration = rotationOrScale
            || confirmedMagnitude >= c.smallTranslationMaxPx
            || residual > ordinaryResidualLimit
        let recoveryAdmitsResidual = c.automaticRecovery?.enabled == true
            && outsideSmallRegistration
            && residual <= admittedResidualLimit

        // Recovery has its own, looser residual ceiling because a larger move
        // amplifies landmark error. Above it, fail closed.
        if residual > ordinaryResidualLimit && !recoveryAdmitsResidual {
            displacementStreak = 0
            recoveryCandidate = nil
            recoveryStreak = 0
            current = SceneValiditySnapshot(
                level: .suspect,
                reason: "registration_residual_too_high",
                zoneSpec: ack,
                confidentLandmarks: inliers.count,
                totalLandmarks: landmarkCount,
                translationX: tx,
                translationY: ty,
                rotationDegrees: rotation,
                scale: scale,
                residualPx: residual,
                displacementStreak: 0,
                sampledAtMonotonicSeconds: frame.monotonicSeconds
            )
            return current
        }

        if let recovery = c.automaticRecovery, recovery.enabled, outsideSmallRegistration {
            let frameSize = zones.spec.frameSize
            let displacement = Self.maximumCornerDisplacement(sourceTransform, frameSize: frameSize)
            let withinRecoveryBounds = inliers.count >= recovery.minConfidentLandmarks
                && displacement <= recovery.maxDisplacementPx
                && abs(rotation) <= recovery.maxRotationDegrees
                && abs(scale - 1) <= recovery.maxScaleDelta

            if withinRecoveryBounds {
                if let acceptedRecovery,
                   Self.maximumTransformDifference(
                       acceptedRecovery,
                       sourceTransform,
                       frameSize: frameSize
                   ) <= c.smallTranslationMaxPx {
                    recoveryCandidate = nil
                    recoveryStreak = 0
                    displacementStreak = 0
                    invalidRevision = nil
                    current = SceneValiditySnapshot(
                        level: .valid,
                        reason: "automatic_registration_applied",
                        zoneSpec: ack,
                        confidentLandmarks: inliers.count,
                        totalLandmarks: landmarkCount,
                        translationX: tx,
                        translationY: ty,
                        rotationDegrees: rotation,
                        scale: scale,
                        residualPx: residual,
                        displacementStreak: 0,
                        recoveryStreak: recovery.sustainSamples,
                        sampledAtMonotonicSeconds: frame.monotonicSeconds
                    )
                    return current
                }

                if let recoveryCandidate,
                   Self.maximumTransformDifference(
                       recoveryCandidate,
                       sourceTransform,
                       frameSize: frameSize
                   ) <= c.smallTranslationMaxPx {
                    recoveryStreak += 1
                } else {
                    recoveryCandidate = sourceTransform
                    recoveryStreak = 1
                }
                displacementStreak = 0
                if recoveryStreak >= recovery.sustainSamples {
                    acceptedRecovery = sourceTransform
                    invalidRevision = nil
                    current = SceneValiditySnapshot(
                        level: .valid,
                        reason: "automatic_registration_applied",
                        zoneSpec: ack,
                        confidentLandmarks: inliers.count,
                        totalLandmarks: landmarkCount,
                        translationX: tx,
                        translationY: ty,
                        rotationDegrees: rotation,
                        scale: scale,
                        residualPx: residual,
                        displacementStreak: 0,
                        recoveryStreak: recoveryStreak,
                        sampledAtMonotonicSeconds: frame.monotonicSeconds
                    )
                    return current
                }
                current = SceneValiditySnapshot(
                    level: .suspect,
                    reason: "automatic_registration_requires_confirmation",
                    zoneSpec: ack,
                    confidentLandmarks: inliers.count,
                    totalLandmarks: landmarkCount,
                    translationX: tx,
                    translationY: ty,
                    rotationDegrees: rotation,
                    scale: scale,
                    residualPx: residual,
                    displacementStreak: 0,
                    recoveryStreak: recoveryStreak,
                    sampledAtMonotonicSeconds: frame.monotonicSeconds
                )
                return current
            }
            recoveryCandidate = nil
            recoveryStreak = 0
        } else if !outsideSmallRegistration {
            recoveryCandidate = nil
            recoveryStreak = 0
            acceptedRecovery = nil
            // Ordinary registration clears the invalid latch, so later weak
            // evidence cannot become manual_recalibration_required.
            invalidRevision = nil
        }

        // A residual-only candidate that failed the recovery policy keeps the
        // spatial gate closed instead of falling through to the ordinary
        // translation state machine.
        if residual > ordinaryResidualLimit,
           !rotationOrScale,
           confirmedMagnitude < c.smallTranslationMaxPx {
            displacementStreak = 0
            current = SceneValiditySnapshot(
                level: .suspect,
                reason: "registration_residual_too_high",
                zoneSpec: ack,
                confidentLandmarks: inliers.count,
                totalLandmarks: landmarkCount,
                translationX: tx,
                translationY: ty,
                rotationDegrees: rotation,
                scale: scale,
                residualPx: residual,
                displacementStreak: 0,
                recoveryStreak: 0,
                sampledAtMonotonicSeconds: frame.monotonicSeconds
            )
            return current
        }

        if rotationOrScale || confirmedMagnitude > c.largeTranslationPx {
            invalidRevision = zones.spec.revision
            displacementStreak = max(displacementStreak, c.sustainSamples)
            current = SceneValiditySnapshot(
                level: .invalid,
                reason: rotationOrScale ? "rotation_or_scale_detected" : "large_translation_detected",
                zoneSpec: ack,
                confidentLandmarks: inliers.count,
                totalLandmarks: landmarkCount,
                translationX: tx,
                translationY: ty,
                rotationDegrees: rotation,
                scale: scale,
                residualPx: residual,
                displacementStreak: displacementStreak,
                sampledAtMonotonicSeconds: frame.monotonicSeconds
            )
            return current
        }

        let progress = Self.translationProgress(
            evidence: translationEvidence,
            currentLevel: current.level,
            currentStreak: displacementStreak,
            sustainSamples: c.sustainSamples
        )
        displacementStreak = progress.streak
        if progress.latchesInvalid {
            invalidRevision = zones.spec.revision
            current = SceneValiditySnapshot(
                level: .invalid,
                reason: progress.reason ?? "sustained_translation_detected",
                zoneSpec: ack,
                confidentLandmarks: inliers.count,
                totalLandmarks: landmarkCount,
                translationX: tx,
                translationY: ty,
                rotationDegrees: rotation,
                scale: scale,
                residualPx: residual,
                displacementStreak: displacementStreak,
                sampledAtMonotonicSeconds: frame.monotonicSeconds
            )
            return current
        }

        if let reason = progress.reason {
            current = SceneValiditySnapshot(
                level: progress.level,
                reason: reason,
                zoneSpec: ack,
                confidentLandmarks: inliers.count,
                totalLandmarks: landmarkCount,
                translationX: tx,
                translationY: ty,
                rotationDegrees: rotation,
                scale: scale,
                residualPx: residual,
                displacementStreak: displacementStreak,
                sampledAtMonotonicSeconds: frame.monotonicSeconds
            )
            return current
        }

        current = SceneValiditySnapshot(
            level: .valid,
            reason: magnitude > 0.5 ? "small_translation_auto_applied" : "registered",
            zoneSpec: ack,
            confidentLandmarks: inliers.count,
            totalLandmarks: landmarkCount,
            translationX: tx,
            translationY: ty,
            rotationDegrees: rotation,
            scale: scale,
            residualPx: residual,
            displacementStreak: 0,
            sampledAtMonotonicSeconds: frame.monotonicSeconds
        )
        return current
    }

    static func translationEvidence(
        magnitude: Double,
        residual: Double,
        threshold: Double
    ) -> TranslationEvidence {
        let lowerBound = max(0, magnitude - residual)
        let upperBound = magnitude + residual
        if upperBound < threshold {
            return .belowThreshold
        }
        if lowerBound >= threshold {
            return .aboveThreshold
        }
        return magnitude < threshold
            ? .boundaryBelowThreshold
            : .boundaryAboveThreshold
    }

    static func translationProgress(
        evidence: TranslationEvidence,
        currentLevel: SceneValidityLevel,
        currentStreak: Int,
        sustainSamples: Int
    ) -> TranslationProgress {
        switch evidence {
        case .belowThreshold, .boundaryBelowThreshold:
            return TranslationProgress(
                level: .valid,
                reason: nil,
                streak: 0,
                latchesInvalid: false
            )
        case .aboveThreshold:
            let streak = currentStreak + 1
            if streak >= sustainSamples {
                return TranslationProgress(
                    level: .invalid,
                    reason: "sustained_translation_detected",
                    streak: streak,
                    latchesInvalid: true
                )
            }
            return TranslationProgress(
                level: .suspect,
                reason: "translation_requires_confirmation",
                streak: streak,
                latchesInvalid: false
            )
        case .boundaryAboveThreshold:
            let streak = currentStreak + 1
            if streak >= sustainSamples {
                return TranslationProgress(
                    level: .invalid,
                    reason: "sustained_translation_boundary_detected",
                    streak: streak,
                    latchesInvalid: true
                )
            }
            if currentLevel == .valid && currentStreak == 0 {
                return TranslationProgress(
                    level: .valid,
                    reason: "translation_boundary_hysteresis",
                    streak: streak,
                    latchesInvalid: false
                )
            }
            return TranslationProgress(
                level: .suspect,
                reason: currentStreak == 0
                    ? "translation_boundary_uncertain"
                    : "translation_boundary_requires_confirmation",
                streak: streak,
                latchesInvalid: false
            )
        }
    }

    /// The one observation path for periodic, on-demand and reload samples.
    func observeRapidRecheck(_ snapshot: SceneValiditySnapshot) {
        let needsConfirmation = snapshot.level == .suspect
            || snapshot.reason == "translation_boundary_hysteresis"
        guard needsConfirmation else {
            resetRapidRecheckEpisode()
            return
        }
        guard requestSample != nil,
              recheckAttempts < maximumRecheckAttempts,
              pendingRecheckTask == nil else {
            return
        }

        recheckAttempts += 1
        nextRecheckToken += 1
        let token = nextRecheckToken
        pendingRecheckToken = token
        let delay = recheckDelay
        let sleeper = recheckSleeper
        // At most one pending task; the actor cancels it on a stable state,
        // reload, or shutdown.
        pendingRecheckTask = Task { [weak self] in
            do {
                try await sleeper(delay)
            } catch {
                await self?.discardRapidRecheck(token: token)
                return
            }
            guard !Task.isCancelled else {
                await self?.discardRapidRecheck(token: token)
                return
            }
            await self?.fireRapidRecheck(token: token)
        }
    }

    private func fireRapidRecheck(token: Int) {
        guard pendingRecheckToken == token else { return }
        pendingRecheckTask = nil
        pendingRecheckToken = nil
        requestSample?()
    }

    private func discardRapidRecheck(token: Int) {
        guard pendingRecheckToken == token else { return }
        pendingRecheckTask = nil
        pendingRecheckToken = nil
    }

    private func resetRapidRecheckEpisode() {
        pendingRecheckTask?.cancel()
        pendingRecheckTask = nil
        pendingRecheckToken = nil
        recheckAttempts = 0
    }

    private func setSuspect(reason: String, confident: Int, sampledAt: Double) -> SceneValiditySnapshot {
        if invalidRevision == zones.spec.revision {
            current = SceneValiditySnapshot(
                level: .invalid,
                reason: "manual_recalibration_required",
                zoneSpec: ZoneSpecAcknowledgement(zones),
                confidentLandmarks: confident,
                totalLandmarks: landmarkCount,
                displacementStreak: displacementStreak,
                sampledAtMonotonicSeconds: sampledAt
            )
            return current
        }
        current = SceneValiditySnapshot(
            level: .suspect,
            reason: reason,
            zoneSpec: ZoneSpecAcknowledgement(zones),
            confidentLandmarks: confident,
            totalLandmarks: landmarkCount,
            displacementStreak: displacementStreak,
            sampledAtMonotonicSeconds: sampledAt
        )
        return current
    }

    private func updateLandmarkDiagnostics(
        rawMatches: [(match: Match, template: Template)],
        confidentNames: Set<String>,
        inlierNames: Set<String>,
        xScale: Double,
        yScale: Double
    ) {
        let matchesByName = Dictionary(uniqueKeysWithValues: rawMatches.map { ($0.match.name, $0) })
        latestLandmarkDiagnostics = zones.spec.calibrationLandmarks.map { landmark in
            let raw = matchesByName[landmark.name]
            let template = raw?.template
            let match = raw?.match
            let referenceX = Double(landmark.px[0])
            let referenceY = Double(landmark.px[1])
            let matchedX = match.map { $0.matchedX / xScale }
            let matchedY = match.map { $0.matchedY / yScale }
            return SceneLandmarkDiagnostic(
                name: landmark.name,
                templateVariantID: template?.variantID,
                score: match?.score,
                nccMinimum: template?.nccMin ?? landmark.nccMin,
                referenceX: referenceX,
                referenceY: referenceY,
                matchedX: matchedX,
                matchedY: matchedY,
                offsetX: matchedX.map { $0 - referenceX },
                offsetY: matchedY.map { $0 - referenceY },
                confident: confidentNames.contains(landmark.name),
                inlier: inlierNames.contains(landmark.name)
            )
        }
    }

    private static func frameControlPoints(_ frameSize: [Int]) -> [(Double, Double)] {
        let width = Double(frameSize[0])
        let height = Double(frameSize[1])
        return [(0, 0), (width, 0), (0, height), (width, height), (width / 2, height / 2)]
    }

    private static func maximumCornerDisplacement(
        _ transform: Similarity,
        frameSize: [Int]
    ) -> Double {
        frameControlPoints(frameSize).map { point in
            let mapped = LandmarkMatcher.transformed(point, by: transform)
            return hypot(mapped.0 - point.0, mapped.1 - point.1)
        }.max() ?? .infinity
    }

    private static func maximumTransformDifference(
        _ lhs: Similarity,
        _ rhs: Similarity,
        frameSize: [Int]
    ) -> Double {
        frameControlPoints(frameSize).map { point in
            let left = LandmarkMatcher.transformed(point, by: lhs)
            let right = LandmarkMatcher.transformed(point, by: rhs)
            return hypot(left.0 - right.0, left.1 - right.1)
        }.max() ?? .infinity
    }
}
