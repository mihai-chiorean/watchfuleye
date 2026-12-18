// ZoneSpec.swift — the on-disk `swift-edge-vision.zone-spec/v1` schema types,
// taken from detector/Sources/DetectorCore/SceneZones.swift so the iPhone app
// decodes the same JSON as the Jetson detector. Foundation only: no Crypto, no
// GStreamer.
//
// Anything that needs Crypto or holds runtime state (SceneZones, the SHA-256
// canonical hash, ZoneSpecAcknowledgement, the loader) stays in DetectorCore.

import Foundation

// MARK: - Zone

/// The set of named scene zones the detector supports. Exhaustive — adding
/// a zone is a deliberate v2 schema bump (`ZoneSpec.version`).
public enum Zone: String, Sendable, Codable, CaseIterable {
    case motorcycle = "motorcycle_zone"
    case motorcycleBuffer = "motorcycle_buffer_zone"
    case sidewalk = "sidewalk_zone"
    case streetIgnore = "street_ignore_zone"
    case driveway = "driveway_zone"
    case garageThreshold = "garage_threshold_zone"
    case binStorage = "bin_storage_zone"
    case curbBin = "curb_bin_zone"
    case packageDrop = "package_drop_zone"
}

// MARK: - PixelPoint

/// A point in source-frame pixel space. Doubles for sub-pixel precision (matters
/// when computing footpoints from float-valued bbox centers).
public struct PixelPoint: Sendable, Equatable, Hashable {
    public let x: Double
    public let y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }

    /// Footpoint of an axis-aligned bbox: bottom-center. **Not** whole-bbox
    /// overlap — using the footpoint avoids tall-object zone misassignment (a person
    /// straddling sidewalk + buffer zones lands on sidewalk by their feet).
    public static func footpoint(x: Float, y: Float, width: Float, height: Float) -> PixelPoint {
        PixelPoint(x: Double(x) + Double(width) / 2.0, y: Double(y) + Double(height))
    }
}

// MARK: - ZoneSpec (the on-disk schema)

/// The on-disk JSON schema. One ZoneSpec per camera. Version monotonically increases;
/// breaking schema changes bump major number.
public struct ZoneSpec: Sendable, Codable, Equatable {
    public static let supportedSchema = "swift-edge-vision.zone-spec/v1"

    /// Stable schema identifier. `revision` changes for every accepted edit;
    /// this value changes only for a breaking contract change.
    public let schema: String
    public let revision: Int
    public let version: Int
    public let cameraId: String
    /// `[width, height]` in pixels — the source-frame coordinate system.
    public let frameSize: [Int]
    public let calibration: Calibration
    public let calibrationLandmarks: [Landmark]
    /// Keyed by `Zone.rawValue`. Validated on load; unknown keys reject.
    public let zones: [String: PolygonSpec]
    public let author: String?
    public let created: String?

    public init(
        schema: String,
        revision: Int,
        version: Int,
        cameraId: String,
        frameSize: [Int],
        calibration: Calibration,
        calibrationLandmarks: [Landmark],
        zones: [String: PolygonSpec],
        author: String?,
        created: String?
    ) {
        self.schema = schema
        self.revision = revision
        self.version = version
        self.cameraId = cameraId
        self.frameSize = frameSize
        self.calibration = calibration
        self.calibrationLandmarks = calibrationLandmarks
        self.zones = zones
        self.author = author
        self.created = created
    }

    public struct Calibration: Sendable, Codable, Equatable {
        public let referenceCapturedAt: String
        public let referenceImageSha256: String
        public let tapSize: [Int]
        public let minConfidentLandmarks: Int
        public let smallTranslationMaxPx: Double
        public let largeTranslationPx: Double
        public let sustainSamples: Int
        public let maxRotationDegrees: Double
        public let maxScaleDelta: Double
        /// Optional guarded recovery policy. When absent, camera movement keeps
        /// the historical fail-closed/manual-recalibration behavior.
        public let automaticRecovery: AutomaticRecovery?

        public init(
            referenceCapturedAt: String,
            referenceImageSha256: String,
            tapSize: [Int],
            minConfidentLandmarks: Int,
            smallTranslationMaxPx: Double,
            largeTranslationPx: Double,
            sustainSamples: Int,
            maxRotationDegrees: Double,
            maxScaleDelta: Double,
            automaticRecovery: AutomaticRecovery?
        ) {
            self.referenceCapturedAt = referenceCapturedAt
            self.referenceImageSha256 = referenceImageSha256
            self.tapSize = tapSize
            self.minConfidentLandmarks = minConfidentLandmarks
            self.smallTranslationMaxPx = smallTranslationMaxPx
            self.largeTranslationPx = largeTranslationPx
            self.sustainSamples = sustainSamples
            self.maxRotationDegrees = maxRotationDegrees
            self.maxScaleDelta = maxScaleDelta
            self.automaticRecovery = automaticRecovery
        }

        public struct AutomaticRecovery: Sendable, Codable, Equatable {
            public let enabled: Bool
            public let minConfidentLandmarks: Int
            public let sustainSamples: Int
            /// Maximum displacement of any source-frame corner under the fitted
            /// similarity transform. This is more meaningful than origin
            /// translation when rotation or scale is present.
            public let maxDisplacementPx: Double
            public let maxRotationDegrees: Double
            public let maxScaleDelta: Double
            /// Maximum source-frame landmark fit residual admitted only by
            /// bounded recovery. Ordinary small registration keeps its tighter
            /// historical residual ceiling.
            public let maxResidualPx: Double

            public init(
                enabled: Bool,
                minConfidentLandmarks: Int,
                sustainSamples: Int,
                maxDisplacementPx: Double,
                maxRotationDegrees: Double,
                maxScaleDelta: Double,
                maxResidualPx: Double
            ) {
                self.enabled = enabled
                self.minConfidentLandmarks = minConfidentLandmarks
                self.sustainSamples = sustainSamples
                self.maxDisplacementPx = maxDisplacementPx
                self.maxRotationDegrees = maxRotationDegrees
                self.maxScaleDelta = maxScaleDelta
                self.maxResidualPx = maxResidualPx
            }

            enum CodingKeys: String, CodingKey {
                case enabled
                case minConfidentLandmarks = "min_confident_landmarks"
                case sustainSamples = "sustain_samples"
                case maxDisplacementPx = "max_displacement_px"
                case maxRotationDegrees = "max_rotation_degrees"
                case maxScaleDelta = "max_scale_delta"
                case maxResidualPx = "max_residual_px"
            }
        }

        enum CodingKeys: String, CodingKey {
            case referenceCapturedAt = "reference_captured_at"
            case referenceImageSha256 = "reference_image_sha256"
            case tapSize = "tap_size"
            case minConfidentLandmarks = "min_confident_landmarks"
            case smallTranslationMaxPx = "small_translation_max_px"
            case largeTranslationPx = "large_translation_px"
            case sustainSamples = "sustain_samples"
            case maxRotationDegrees = "max_rotation_degrees"
            case maxScaleDelta = "max_scale_delta"
            case automaticRecovery = "automatic_recovery"
        }
    }

    public struct Landmark: Sendable, Codable, Equatable {
        public struct TemplateVariant: Sendable, Codable, Equatable {
            public let id: String
            public let templateSize: [Int]
            public let templateAnchor: [Double]
            public let templateGrayBase64: String
            public let templateSha256: String
            public let nccMin: Double

            public init(
                id: String,
                templateSize: [Int],
                templateAnchor: [Double],
                templateGrayBase64: String,
                templateSha256: String,
                nccMin: Double
            ) {
                self.id = id
                self.templateSize = templateSize
                self.templateAnchor = templateAnchor
                self.templateGrayBase64 = templateGrayBase64
                self.templateSha256 = templateSha256
                self.nccMin = nccMin
            }

            enum CodingKeys: String, CodingKey {
                case id
                case templateSize = "template_size"
                case templateAnchor = "template_anchor"
                case templateGrayBase64 = "template_gray_b64"
                case templateSha256 = "template_sha256"
                case nccMin = "ncc_min"
            }
        }

        public let name: String
        /// `[x, y]` pixels.
        public let px: [Int]
        public let templateSize: [Int]
        public let templateAnchor: [Double]
        public let templateGrayBase64: String
        public let templateSha256: String
        public let nccMin: Double
        public let searchRadiusPx: Double
        /// Alternative appearances of this same physical point (for example,
        /// daylight and nighttime/IR). A landmark still contributes at most
        /// one match to registration consensus.
        public let templateVariants: [TemplateVariant]?

        public init(
            name: String,
            px: [Int],
            templateSize: [Int],
            templateAnchor: [Double],
            templateGrayBase64: String,
            templateSha256: String,
            nccMin: Double,
            searchRadiusPx: Double,
            templateVariants: [TemplateVariant]? = nil
        ) {
            self.name = name
            self.px = px
            self.templateSize = templateSize
            self.templateAnchor = templateAnchor
            self.templateGrayBase64 = templateGrayBase64
            self.templateSha256 = templateSha256
            self.nccMin = nccMin
            self.searchRadiusPx = searchRadiusPx
            self.templateVariants = templateVariants
        }

        enum CodingKeys: String, CodingKey {
            case name, px
            case templateSize = "template_size"
            case templateAnchor = "template_anchor"
            case templateGrayBase64 = "template_gray_b64"
            case templateSha256 = "template_sha256"
            case nccMin = "ncc_min"
            case searchRadiusPx = "search_radius_px"
            case templateVariants = "template_variants"
        }
    }

    public struct PolygonSpec: Sendable, Codable, Equatable {
        /// `[[x, y], ...]` in source-frame pixels. Closing edge is implicit (poly[N-1] -> poly[0]).
        public let polygon: [[Double]]

        public init(polygon: [[Double]]) {
            self.polygon = polygon
        }
    }

    enum CodingKeys: String, CodingKey {
        case schema, revision, version, calibration, zones, author, created
        case cameraId = "camera_id"
        case frameSize = "frame_size"
        case calibrationLandmarks = "calibration_landmarks"
    }
}
