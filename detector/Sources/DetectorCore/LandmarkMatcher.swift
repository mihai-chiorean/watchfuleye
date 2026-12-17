import Foundation

/// Stateless landmark matcher and robust similarity fitter.
///
/// Separate from `SceneValidityChecker` so other tools can reuse the same
/// arithmetic. Everything here is a pure function
/// of its inputs: 16x16-style grayscale templates (with appearance variants) are
/// located by normalised cross-correlation (NCC) inside a bounded search window
/// of a luma buffer, and a 4-parameter similarity transform
/// (translation, rotation, uniform scale) is fitted to the matched points with a
/// tiny RANSAC. No validity policy, thresholds or reporting live here.
public struct LandmarkMatcher: Sendable {
    /// One landmark appearance (primary or variant) to search for.
    ///
    /// `pixels` must hold exactly `width * height` bytes; `LandmarkMatcher`
    /// does not re-check this (the NCC loops index it directly).
    public struct Template: Sendable {
        public let name: String
        public let variantID: String
        public let sourceX: Double
        public let sourceY: Double
        public let width: Int
        public let height: Int
        public let anchorX: Double
        public let anchorY: Double
        public let pixels: [UInt8]
        public let mean: Double
        public let centeredEnergy: Double
        public let nccMin: Double
        public let searchRadiusPx: Double

        /// Computes the pixel mean and centred energy. Returns nil for a
        /// textureless template (centred energy <= 1), which cannot be matched.
        public init?(
            name: String,
            variantID: String,
            sourceX: Double,
            sourceY: Double,
            width: Int,
            height: Int,
            anchorX: Double,
            anchorY: Double,
            pixels: [UInt8],
            nccMin: Double,
            searchRadiusPx: Double
        ) {
            let bytes = pixels
            let mean = bytes.reduce(0.0) { $0 + Double($1) } / Double(bytes.count)
            let energy = bytes.reduce(0.0) {
                let d = Double($1) - mean
                return $0 + d * d
            }
            guard energy > 1 else { return nil }
            self.name = name
            self.variantID = variantID
            self.sourceX = sourceX
            self.sourceY = sourceY
            self.width = width
            self.height = height
            self.anchorX = anchorX
            self.anchorY = anchorY
            self.pixels = bytes
            self.mean = mean
            self.centeredEnergy = energy
            self.nccMin = nccMin
            self.searchRadiusPx = searchRadiusPx
        }
    }

    /// Best NCC position of one template, in the frame's pixel space.
    public struct Match: Sendable {
        public let name: String
        public let sourceX: Double
        public let sourceY: Double
        public let matchedX: Double
        public let matchedY: Double
        public let score: Double

        public init(
            name: String,
            sourceX: Double,
            sourceY: Double,
            matchedX: Double,
            matchedY: Double,
            score: Double
        ) {
            self.name = name
            self.sourceX = sourceX
            self.sourceY = sourceY
            self.matchedX = matchedX
            self.matchedY = matchedY
            self.score = score
        }
    }

    public struct Similarity: Sendable {
        public let tx: Double
        public let ty: Double
        public let rotationDegrees: Double
        public let scale: Double
        public let maxResidual: Double

        public init(
            tx: Double,
            ty: Double,
            rotationDegrees: Double,
            scale: Double,
            maxResidual: Double
        ) {
            self.tx = tx
            self.ty = ty
            self.rotationDegrees = rotationDegrees
            self.scale = scale
            self.maxResidual = maxResidual
        }
    }

    public struct RobustSimilarity: Sendable {
        public let matches: [Match]
        public let transform: Similarity

        public init(matches: [Match], transform: Similarity) {
            self.matches = matches
            self.transform = transform
        }
    }

    public static func makeTemplates(_ spec: ZoneSpec) -> [Template] {
        func makeTemplate(
            landmark: ZoneSpec.Landmark,
            variantID: String,
            size: [Int],
            anchor: [Double],
            grayBase64: String,
            nccMin: Double
        ) -> Template? {
            guard let data = Data(base64Encoded: grayBase64) else { return nil }
            let bytes = [UInt8](data)
            return Template(
                name: landmark.name,
                variantID: variantID,
                sourceX: Double(landmark.px[0]) * Double(spec.calibration.tapSize[0]) / Double(spec.frameSize[0]),
                sourceY: Double(landmark.px[1]) * Double(spec.calibration.tapSize[1]) / Double(spec.frameSize[1]),
                width: size[0],
                height: size[1],
                anchorX: anchor[0],
                anchorY: anchor[1],
                pixels: bytes,
                nccMin: nccMin,
                searchRadiusPx: landmark.searchRadiusPx
            )
        }

        return spec.calibrationLandmarks.flatMap { landmark in
            var appearances: [Template] = []
            if let primary = makeTemplate(
                landmark: landmark,
                variantID: "primary",
                size: landmark.templateSize,
                anchor: landmark.templateAnchor,
                grayBase64: landmark.templateGrayBase64,
                nccMin: landmark.nccMin
            ) {
                appearances.append(primary)
            }
            for variant in landmark.templateVariants ?? [] {
                if let template = makeTemplate(
                    landmark: landmark,
                    variantID: variant.id,
                    size: variant.templateSize,
                    anchor: variant.templateAnchor,
                    grayBase64: variant.templateGrayBase64,
                    nccMin: variant.nccMin
                ) {
                    appearances.append(template)
                }
            }
            return appearances
        }
    }

    /// Choose one appearance per physical landmark. A passing variant always
    /// beats a non-passing variant; otherwise the higher NCC score wins. The
    /// variant id breaks exact ties so selection is deterministic.
    public static func bestAppearanceMatch(
        _ candidates: [(match: Match, template: Template)]
    ) -> (match: Match, template: Template)? {
        candidates.reduce(nil) { best, candidate in
            guard let best else { return candidate }
            let candidatePasses = candidate.match.score >= candidate.template.nccMin
            let bestPasses = best.match.score >= best.template.nccMin
            if candidatePasses != bestPasses {
                return candidatePasses ? candidate : best
            }
            if candidate.match.score != best.match.score {
                return candidate.match.score > best.match.score ? candidate : best
            }
            return candidate.template.variantID < best.template.variantID ? candidate : best
        }
    }

    public static func match(
        template: Template,
        in frame: SceneLumaFrame,
        xScale: Double,
        yScale: Double
    ) -> (match: Match, template: Template)? {
        let referenceLeft = template.sourceX - template.anchorX
        let referenceTop = template.sourceY - template.anchorY
        guard let radiusX = checkedSearchRadius(template.searchRadiusPx * xScale),
              let radiusY = checkedSearchRadius(template.searchRadiusPx * yScale) else {
            return nil
        }
        let minX = max(0, Int(floor(referenceLeft)) - radiusX)
        let maxX = min(frame.width - template.width, Int(ceil(referenceLeft)) + radiusX)
        let minY = max(0, Int(floor(referenceTop)) - radiusY)
        let maxY = min(frame.height - template.height, Int(ceil(referenceTop)) + radiusY)
        guard minX <= maxX, minY <= maxY else { return nil }

        var bestScore = -2.0
        var bestX = minX
        var bestY = minY
        for y in minY...maxY {
            for x in minX...maxX {
                let score = ncc(template: template, frame: frame, left: x, top: y)
                if score > bestScore {
                    bestScore = score
                    bestX = x
                    bestY = y
                }
            }
        }

        var subX = 0.0
        var subY = 0.0
        if bestX > minX, bestX < maxX {
            subX = parabolicOffset(
                left: ncc(template: template, frame: frame, left: bestX - 1, top: bestY),
                center: bestScore,
                right: ncc(template: template, frame: frame, left: bestX + 1, top: bestY)
            )
        }
        if bestY > minY, bestY < maxY {
            subY = parabolicOffset(
                left: ncc(template: template, frame: frame, left: bestX, top: bestY - 1),
                center: bestScore,
                right: ncc(template: template, frame: frame, left: bestX, top: bestY + 1)
            )
        }
        return (
            Match(
                name: template.name,
                sourceX: template.sourceX,
                sourceY: template.sourceY,
                matchedX: Double(bestX) + template.anchorX + subX,
                matchedY: Double(bestY) + template.anchorY + subY,
                score: bestScore
            ),
            template
        )
    }

    static func checkedSearchRadius(_ value: Double) -> Int? {
        guard value.isFinite, value >= 0, value <= SceneZones.maximumTapSearchRadius else {
            return nil
        }
        return Int(value.rounded(.up))
    }

    static func ncc(template: Template, frame: SceneLumaFrame, left: Int, top: Int) -> Double {
        let count = template.width * template.height
        var windowSum = 0.0
        for y in 0..<template.height {
            let row = (top + y) * frame.width + left
            for x in 0..<template.width {
                windowSum += Double(frame.pixels[row + x])
            }
        }
        let windowMean = windowSum / Double(count)
        var numerator = 0.0
        var windowEnergy = 0.0
        for y in 0..<template.height {
            let row = (top + y) * frame.width + left
            let templateRow = y * template.width
            for x in 0..<template.width {
                let a = Double(template.pixels[templateRow + x]) - template.mean
                let b = Double(frame.pixels[row + x]) - windowMean
                numerator += a * b
                windowEnergy += b * b
            }
        }
        let denominator = sqrt(template.centeredEnergy * windowEnergy)
        return denominator > 1e-9 ? numerator / denominator : -1
    }

    static func parabolicOffset(left: Double, center: Double, right: Double) -> Double {
        let denominator = left - 2 * center + right
        guard abs(denominator) > 1e-9 else { return 0 }
        return min(1, max(-1, 0.5 * (left - right) / denominator))
    }

    public static func transformed(
        _ point: (Double, Double),
        by transform: Similarity
    ) -> (Double, Double) {
        let radians = transform.rotationDegrees * .pi / 180
        let a = transform.scale * cos(radians)
        let b = transform.scale * sin(radians)
        return (
            a * point.0 - b * point.1 + transform.tx,
            b * point.0 + a * point.1 + transform.ty
        )
    }

    /// Tiny RANSAC for the bounded landmark set. Pair hypotheses let a coherent
    /// rotation/scale win even when per-landmark translations differ, while a
    /// repeated-texture false match is excluded before the final fit.
    public static func fitRobustSimilarity(
        _ matches: [Match],
        hypothesisResidualLimit: Double,
        finalResidualLimit: Double
    ) -> RobustSimilarity? {
        guard matches.count >= 2 else { return nil }
        var best: RobustSimilarity?
        for first in 0..<(matches.count - 1) {
            for second in (first + 1)..<matches.count {
                guard let hypothesis = fitSimilarity([matches[first], matches[second]]) else { continue }
                let a = hypothesis.scale * cos(hypothesis.rotationDegrees * .pi / 180)
                let b = hypothesis.scale * sin(hypothesis.rotationDegrees * .pi / 180)
                let inliers = matches.filter { match in
                    let px = a * match.sourceX - b * match.sourceY + hypothesis.tx
                    let py = b * match.sourceX + a * match.sourceY + hypothesis.ty
                    return hypot(px - match.matchedX, py - match.matchedY) <= hypothesisResidualLimit
                }
                guard let candidate = trimmedRobustSimilarity(
                    inliers,
                    residualLimit: finalResidualLimit
                ) else { continue }
                let replacesBest: Bool
                if let best {
                    replacesBest = candidate.matches.count > best.matches.count ||
                        (candidate.matches.count == best.matches.count &&
                         candidate.transform.maxResidual < best.transform.maxResidual)
                } else {
                    replacesBest = true
                }
                if replacesBest {
                    best = candidate
                }
            }
        }
        return best
    }

    static func trimmedRobustSimilarity(
        _ matches: [Match],
        residualLimit: Double
    ) -> RobustSimilarity? {
        var retained = matches
        while retained.count >= 2 {
            guard let transform = fitSimilarity(retained) else { return nil }
            if transform.maxResidual <= residualLimit {
                return RobustSimilarity(matches: retained, transform: transform)
            }
            guard let worstIndex = retained.indices.max(by: {
                residual(of: retained[$0], under: transform) <
                    residual(of: retained[$1], under: transform)
            }) else { return nil }
            retained.remove(at: worstIndex)
        }
        return nil
    }

    static func residual(of match: Match, under transform: Similarity) -> Double {
        let predicted = transformed((match.sourceX, match.sourceY), by: transform)
        return hypot(predicted.0 - match.matchedX, predicted.1 - match.matchedY)
    }

    public static func fitSimilarity(_ matches: [Match]) -> Similarity? {
        guard matches.count >= 2 else { return nil }
        let n = Double(matches.count)
        let sx = matches.reduce(0.0) { $0 + $1.sourceX } / n
        let sy = matches.reduce(0.0) { $0 + $1.sourceY } / n
        let dx = matches.reduce(0.0) { $0 + $1.matchedX } / n
        let dy = matches.reduce(0.0) { $0 + $1.matchedY } / n
        var real = 0.0
        var imag = 0.0
        var denominator = 0.0
        for m in matches {
            let ux = m.sourceX - sx
            let uy = m.sourceY - sy
            let vx = m.matchedX - dx
            let vy = m.matchedY - dy
            real += ux * vx + uy * vy
            imag += ux * vy - uy * vx
            denominator += ux * ux + uy * uy
        }
        guard denominator > 1e-9 else { return nil }
        let a = real / denominator
        let b = imag / denominator
        let tx = dx - a * sx + b * sy
        let ty = dy - b * sx - a * sy
        let scale = hypot(a, b)
        let rotation = atan2(b, a) * 180 / .pi
        let maxResidual = matches.map { m -> Double in
            let px = a * m.sourceX - b * m.sourceY + tx
            let py = b * m.sourceX + a * m.sourceY + ty
            return hypot(px - m.matchedX, py - m.matchedY)
        }.max() ?? 0
        return Similarity(
            tx: tx,
            ty: ty,
            rotationDegrees: rotation,
            scale: scale,
            maxResidual: maxResidual
        )
    }}
