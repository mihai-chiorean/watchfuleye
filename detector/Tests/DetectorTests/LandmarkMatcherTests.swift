import Testing
@testable import DetectorCore

/// Deterministic texture field: a pure function of (x, y) so a "camera shift"
/// is just the same field sampled at shifted coordinates.
private func textureValue(_ x: Int, _ y: Int) -> UInt8 {
    var h = UInt32(truncatingIfNeeded: x &* 73856093) ^ UInt32(truncatingIfNeeded: y &* 19349663)
    h = h &* 2654435761
    h ^= h >> 15
    h = h &* 2246822519
    h ^= h >> 13
    return UInt8(truncatingIfNeeded: h)
}

private func makeFrame(width: Int, height: Int, shiftX: Int, shiftY: Int) -> SceneLumaFrame {
    var pixels = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
        for x in 0..<width {
            pixels[y * width + x] = textureValue(x - shiftX, y - shiftY)
        }
    }
    return SceneLumaFrame(width: width, height: height, pixels: pixels, monotonicSeconds: 0)
}

/// 16x16 template cut from the unshifted field at (left, top), anchored at its
/// centre so `sourceX/Y` is the anchor position in the reference frame.
private func makeTemplate(
    name: String = "lm",
    variantID: String = "primary",
    left: Int,
    top: Int,
    nccMin: Double = 0.8,
    searchRadiusPx: Double = 6
) -> LandmarkMatcher.Template {
    var bytes: [UInt8] = []
    for y in 0..<16 {
        for x in 0..<16 {
            bytes.append(textureValue(left + x, top + y))
        }
    }
    return LandmarkMatcher.Template(
        name: name,
        variantID: variantID,
        sourceX: Double(left) + 8,
        sourceY: Double(top) + 8,
        width: 16,
        height: 16,
        anchorX: 8,
        anchorY: 8,
        pixels: bytes,
        nccMin: nccMin,
        searchRadiusPx: searchRadiusPx
    )!
}

private func landmarkMatch(
    _ name: String,
    source: (Double, Double),
    matched: (Double, Double),
    score: Double = 1
) -> LandmarkMatcher.Match {
    LandmarkMatcher.Match(
        name: name,
        sourceX: source.0,
        sourceY: source.1,
        matchedX: matched.0,
        matchedY: matched.1,
        score: score
    )
}

@Suite("LandmarkMatcher")
struct LandmarkMatcherTests {
    @Test("NCC of identical patches is 1 and of inverted patches is -1")
    func nccIdenticalAndInverted() {
        let template = makeTemplate(left: 20, top: 16)
        let frame = makeFrame(width: 80, height: 60, shiftX: 0, shiftY: 0)
        let same = LandmarkMatcher.ncc(template: template, frame: frame, left: 20, top: 16)
        #expect(abs(same - 1) < 1e-12)

        let inverted = SceneLumaFrame(
            width: frame.width,
            height: frame.height,
            pixels: frame.pixels.map { 255 - $0 },
            monotonicSeconds: 0
        )
        let opposite = LandmarkMatcher.ncc(template: template, frame: inverted, left: 20, top: 16)
        #expect(abs(opposite + 1) < 1e-12)

        let elsewhere = LandmarkMatcher.ncc(template: template, frame: frame, left: 40, top: 30)
        #expect(elsewhere < 0.5)
    }

    @Test("A flat window scores -1 instead of dividing by zero")
    func nccFlatWindow() {
        let template = makeTemplate(left: 20, top: 16)
        let flat = SceneLumaFrame(
            width: 80,
            height: 60,
            pixels: [UInt8](repeating: 128, count: 80 * 60),
            monotonicSeconds: 0
        )
        #expect(LandmarkMatcher.ncc(template: template, frame: flat, left: 10, top: 10) == -1)
    }

    @Test("Textureless template is rejected")
    func flatTemplateRejected() {
        let template = LandmarkMatcher.Template(
            name: "flat",
            variantID: "primary",
            sourceX: 8,
            sourceY: 8,
            width: 16,
            height: 16,
            anchorX: 8,
            anchorY: 8,
            pixels: [UInt8](repeating: 77, count: 256),
            nccMin: 0.8,
            searchRadiusPx: 4
        )
        #expect(template == nil)
    }

    @Test("Zero shift is recovered with score 1 and an integer position")
    func matchZeroShift() throws {
        let template = makeTemplate(left: 20, top: 16)
        let frame = makeFrame(width: 80, height: 60, shiftX: 0, shiftY: 0)
        let result = try #require(
            LandmarkMatcher.match(template: template, in: frame, xScale: 1, yScale: 1)
        )
        #expect(abs(result.match.score - 1) < 1e-12)
        #expect(abs(result.match.matchedX - 28) < 0.25)
        #expect(abs(result.match.matchedY - 24) < 0.25)
        #expect(result.match.sourceX == 28)
        #expect(result.match.sourceY == 24)
        #expect(result.match.name == "lm")
        #expect(result.template.variantID == "primary")
    }

    @Test("Known shift (+3, -2) is recovered")
    func matchKnownShift() throws {
        let template = makeTemplate(left: 20, top: 16)
        let frame = makeFrame(width: 80, height: 60, shiftX: 3, shiftY: -2)
        let result = try #require(
            LandmarkMatcher.match(template: template, in: frame, xScale: 1, yScale: 1)
        )
        #expect(abs(result.match.score - 1) < 1e-12)
        #expect(abs(result.match.matchedX - 31) < 0.25)
        #expect(abs(result.match.matchedY - 22) < 0.25)
    }

    @Test("Shift outside the search radius is not found")
    func matchOutsideSearchRadius() throws {
        let template = makeTemplate(left: 20, top: 16, searchRadiusPx: 2)
        let frame = makeFrame(width: 80, height: 60, shiftX: 9, shiftY: 0)
        let result = try #require(
            LandmarkMatcher.match(template: template, in: frame, xScale: 1, yScale: 1)
        )
        #expect(result.match.score < 0.5)
    }

    @Test("Invalid search radius yields no match")
    func matchInvalidRadius() {
        let frame = makeFrame(width: 80, height: 60, shiftX: 0, shiftY: 0)
        let negative = makeTemplate(left: 20, top: 16, searchRadiusPx: -1)
        let infinite = makeTemplate(left: 20, top: 16, searchRadiusPx: .infinity)
        #expect(LandmarkMatcher.match(template: negative, in: frame, xScale: 1, yScale: 1) == nil)
        #expect(LandmarkMatcher.match(template: infinite, in: frame, xScale: 1, yScale: 1) == nil)
    }

    @Test("A passing variant beats a higher-scoring failing one; ties break on variant id")
    func bestAppearanceSelection() throws {
        let failing = (
            match: landmarkMatch("lm", source: (28, 24), matched: (28, 24), score: 0.85),
            template: makeTemplate(variantID: "a", left: 20, top: 16, nccMin: 0.9)
        )
        let passing = (
            match: landmarkMatch("lm", source: (28, 24), matched: (28, 24), score: 0.6),
            template: makeTemplate(variantID: "b", left: 20, top: 16, nccMin: 0.5)
        )
        let first = try #require(LandmarkMatcher.bestAppearanceMatch([failing, passing]))
        let second = try #require(LandmarkMatcher.bestAppearanceMatch([passing, failing]))
        #expect(first.template.variantID == "b")
        #expect(second.template.variantID == "b")

        let tieA = (
            match: landmarkMatch("lm", source: (28, 24), matched: (28, 24), score: 0.7),
            template: makeTemplate(variantID: "a", left: 20, top: 16, nccMin: 0.5)
        )
        let tieB = (
            match: landmarkMatch("lm", source: (28, 24), matched: (28, 24), score: 0.7),
            template: makeTemplate(variantID: "b", left: 20, top: 16, nccMin: 0.5)
        )
        let tie = try #require(LandmarkMatcher.bestAppearanceMatch([tieB, tieA]))
        #expect(tie.template.variantID == "a")
        #expect(LandmarkMatcher.bestAppearanceMatch([]) == nil)
    }

    @Test("fitSimilarity recovers an exact translation")
    func fitTranslation() throws {
        let matches = [
            landmarkMatch("a", source: (10, 10), matched: (15, 7)),
            landmarkMatch("b", source: (100, 20), matched: (105, 17)),
            landmarkMatch("c", source: (50, 90), matched: (55, 87)),
        ]
        let fit = try #require(LandmarkMatcher.fitSimilarity(matches))
        #expect(abs(fit.tx - 5) < 1e-9)
        #expect(abs(fit.ty + 3) < 1e-9)
        #expect(abs(fit.rotationDegrees) < 1e-9)
        #expect(abs(fit.scale - 1) < 1e-9)
        #expect(fit.maxResidual < 1e-9)
    }

    @Test("fitSimilarity recovers rotation and scale")
    func fitRotationScale() throws {
        // Scale 2, rotation 90 degrees: (x, y) -> (-2y + 10, 2x - 4).
        let sources: [(Double, Double)] = [(0, 0), (10, 0), (0, 10), (7, 3)]
        let matches = sources.enumerated().map { index, p in
            landmarkMatch("p\(index)", source: p, matched: (-2 * p.1 + 10, 2 * p.0 - 4))
        }
        let fit = try #require(LandmarkMatcher.fitSimilarity(matches))
        #expect(abs(fit.scale - 2) < 1e-9)
        #expect(abs(fit.rotationDegrees - 90) < 1e-9)
        #expect(abs(fit.tx - 10) < 1e-9)
        #expect(abs(fit.ty + 4) < 1e-9)
        #expect(fit.maxResidual < 1e-9)
        let mapped = LandmarkMatcher.transformed((7, 3), by: fit)
        #expect(abs(mapped.0 - 4) < 1e-9)
        #expect(abs(mapped.1 - 10) < 1e-9)
    }

    @Test("fitSimilarity needs two distinct points")
    func fitDegenerate() {
        #expect(LandmarkMatcher.fitSimilarity([]) == nil)
        #expect(LandmarkMatcher.fitSimilarity([landmarkMatch("a", source: (1, 1), matched: (2, 2))]) == nil)
        let coincident = [
            landmarkMatch("a", source: (5, 5), matched: (6, 6)),
            landmarkMatch("b", source: (5, 5), matched: (7, 7)),
        ]
        #expect(LandmarkMatcher.fitSimilarity(coincident) == nil)
    }

    @Test("Robust fit rejects a gross outlier")
    func robustFitRejectsOutlier() throws {
        let sources: [(Double, Double)] = [(20, 20), (200, 30), (40, 150), (260, 160), (140, 90)]
        var matches = sources.enumerated().map { index, p in
            landmarkMatch("p\(index)", source: p, matched: (p.0 + 4, p.1 - 2))
        }
        // Repeated-texture style false match, 35 px away from the true spot.
        matches.append(landmarkMatch("outlier", source: (100, 60), matched: (139, 58)))

        let robust = try #require(
            LandmarkMatcher.fitRobustSimilarity(
                matches,
                hypothesisResidualLimit: 1.5,
                finalResidualLimit: 0.75
            )
        )
        #expect(robust.matches.count == 5)
        #expect(!robust.matches.contains { $0.name == "outlier" })
        #expect(abs(robust.transform.tx - 4) < 1e-9)
        #expect(abs(robust.transform.ty + 2) < 1e-9)
        #expect(abs(robust.transform.scale - 1) < 1e-9)
        #expect(robust.transform.maxResidual < 1e-9)
    }

    @Test("Robust fit needs two matches and drops the inconsistent one")
    func robustFitSmallSets() {
        #expect(
            LandmarkMatcher.fitRobustSimilarity(
                [landmarkMatch("a", source: (1, 1), matched: (2, 2))],
                hypothesisResidualLimit: 1.5,
                finalResidualLimit: 0.75
            ) == nil
        )
        let scattered = [
            landmarkMatch("a", source: (0, 0), matched: (0, 0)),
            landmarkMatch("b", source: (100, 0), matched: (100, 0)),
            landmarkMatch("c", source: (0, 100), matched: (0, 100)),
            landmarkMatch("d", source: (100, 100), matched: (140, 90)),
        ]
        let robust = LandmarkMatcher.fitRobustSimilarity(
            scattered,
            hypothesisResidualLimit: 1.5,
            finalResidualLimit: 0.75
        )
        #expect(robust?.matches.count == 3)
        #expect(robust?.matches.contains { $0.name == "d" } == false)
    }
}
