'use strict';

// zone-repin-fit.js — camera-shift recovery decision logic.
//
// Pure, DOM-free helpers shared by monitor.html (loaded as a plain script
// exposing window.SevZoneRepin) and zone-repin-fit.test.mjs (loaded as
// CommonJS).
//
// Two different computations live here and must not be confused:
//
//  1. The dashboard SAVE GATE (evaluateRepinFit): decides whether the pose
//     change the operator is about to bake into the ZoneSpec is coherent.
//     It runs over the operator's proposed handle positions in frame pixels
//     with the detector's ordinary residual limit
//     (small_translation_max_px / 2) as the save limit.
//
//  2. The DETECTOR PREDICTION (predictDetectorAfterSave): emulates the first
//     SceneValidityChecker.evaluateFrame after the saved revision is hot
//     reloaded, using the detector's own inputs and rules: only confident
//     landmarks (NCC >= ncc_min) count, the robust fit runs in tap_size pixels
//     with the detector's consensus limits (automatic_recovery.max_residual_px
//     when recovery is enabled), and the result uses the detector's
//     reason-code vocabulary. The dashboard labels it as a prediction.
//
// fitSimilarity / fitRobustSimilarity / trimmedRobustSimilarity are line-by-
// line transcriptions of the same-named SceneValidityChecker.swift functions
// (pair hypotheses, hypothesis vote, worst-first trim, count-then-residual
// tie-break, nil on degenerate spread). The Swift parity is asserted by
// zone-repin-fit.test.mjs.

(function (root, factory) {
    const api = factory();
    if (typeof module === 'object' && module.exports) module.exports = api;
    if (root) root.SevZoneRepin = api;
}(typeof globalThis === 'object' && globalThis
    ? globalThis
    : (typeof window === 'object' && window ? window : this),
function () {

    // ---- Similarity fit (SceneValidityChecker.fitSimilarity) ----
    //
    // pairs: [[[sx, sy], [mx, my], name?], ...] reference → observed.
    // Returns null for fewer than two pairs or a degenerate spread, exactly
    // like the Swift function returns nil.

    function fitSimilarity(pairs) {
        if (!pairs || pairs.length < 2) return null;
        const n = pairs.length;
        let sx = 0, sy = 0, dx = 0, dy = 0;
        for (const p of pairs) {
            sx += p[0][0]; sy += p[0][1];
            dx += p[1][0]; dy += p[1][1];
        }
        sx /= n; sy /= n; dx /= n; dy /= n;
        let real = 0, imag = 0, denominator = 0;
        for (const p of pairs) {
            const ux = p[0][0] - sx, uy = p[0][1] - sy;
            const vx = p[1][0] - dx, vy = p[1][1] - dy;
            real += ux * vx + uy * vy;
            imag += ux * vy - uy * vx;
            denominator += ux * ux + uy * uy;
        }
        if (!(denominator > 1e-9)) return null;
        const a = real / denominator;
        const b = imag / denominator;
        const tf = { a: a, b: b, tx: dx - a * sx + b * sy, ty: dy - b * sx - a * sy };
        tf.maxResidual = similarityMaxResidual(tf, pairs);
        return tf;
    }

    function applySimilarityExact(tf, x, y) {
        return [tf.a * x - tf.b * y + tf.tx, tf.b * x + tf.a * y + tf.ty];
    }

    // Rounded application — matches the legacy dashboard save path exactly.
    function applySimilarity(tf, x, y) {
        const p = applySimilarityExact(tf, x, y);
        return [Math.round(p[0]), Math.round(p[1])];
    }

    function similarityResidual(tf, pair) {
        const p = applySimilarityExact(tf, pair[0][0], pair[0][1]);
        return Math.hypot(p[0] - pair[1][0], p[1] - pair[1][1]);
    }

    function similarityMaxResidual(tf, pairs) {
        return pairs.reduce(function (maxResidual, pair) {
            return Math.max(maxResidual, similarityResidual(tf, pair));
        }, 0);
    }

    function decomposeSimilarity(tf) {
        const scale = Math.hypot(tf.a, tf.b);
        const rotationDegrees = Math.atan2(tf.b, tf.a) * 180 / Math.PI;
        return {
            scale: scale,
            rotationDegrees: rotationDegrees,
            translation: { x: tf.tx, y: tf.ty, magnitude: Math.hypot(tf.tx, tf.ty) },
        };
    }

    // ---- Robust fit (SceneValidityChecker.fitRobustSimilarity) ----

    function trimmedRobustSimilarity(pairs, residualLimit) {
        let retained = pairs.slice();
        while (retained.length >= 2) {
            const tf = fitSimilarity(retained);
            if (!tf) return null;
            if (tf.maxResidual <= residualLimit) {
                return { pairs: retained, transform: tf };
            }
            // Swift's indices.max(by:) keeps the FIRST maximal index.
            let worstIndex = 0, worst = -Infinity;
            for (let i = 0; i < retained.length; i++) {
                const r = similarityResidual(tf, retained[i]);
                if (r > worst) { worst = r; worstIndex = i; }
            }
            retained.splice(worstIndex, 1);
        }
        return null;
    }

    function fitRobustSimilarity(pairs, hypothesisResidualLimit, finalResidualLimit) {
        if (!pairs || pairs.length < 2) return null;
        let best = null;
        for (let first = 0; first < pairs.length - 1; first++) {
            for (let second = first + 1; second < pairs.length; second++) {
                const hypothesis = fitSimilarity([pairs[first], pairs[second]]);
                if (!hypothesis) continue;
                const votes = pairs.filter(function (pair) {
                    return similarityResidual(hypothesis, pair) <= hypothesisResidualLimit;
                });
                const candidate = trimmedRobustSimilarity(votes, finalResidualLimit);
                if (!candidate) continue;
                if (!best || candidate.pairs.length > best.pairs.length ||
                    (candidate.pairs.length === best.pairs.length &&
                     candidate.transform.maxResidual < best.transform.maxResidual)) {
                    best = candidate;
                }
            }
        }
        return best;
    }

    // ---- Detector policy (SceneValidityChecker.evaluateFrame limits) ----

    function detectorPolicy(spec) {
        const cal = (spec && spec.calibration) || {};
        const frameSize = (spec && spec.frame_size) || [1920, 1080];
        const tapSize = cal.tap_size || frameSize;
        const xScale = tapSize[0] / frameSize[0];
        const yScale = tapSize[1] / frameSize[1];
        const minScale = Math.min(xScale, yScale);
        const small = Number(cal.small_translation_max_px || 6);
        const ordinaryResidualLimitPx = small / 2;
        const rec = cal.automatic_recovery && cal.automatic_recovery.enabled === true
            ? cal.automatic_recovery : null;
        const admittedResidualLimitPx = rec ? Number(rec.max_residual_px) : ordinaryResidualLimitPx;
        const finalTap = Math.max(0.75, admittedResidualLimitPx * minScale);
        const hypothesisTap = Math.max(1.5, finalTap * 1.5);
        return {
            frameSize: [frameSize[0], frameSize[1]],
            tapSize: [tapSize[0], tapSize[1]],
            xScale: xScale,
            yScale: yScale,
            minScale: minScale,
            minConfidentLandmarks: Number(cal.min_confident_landmarks || 3),
            smallTranslationMaxPx: small,
            largeTranslationPx: Number(cal.large_translation_px || Infinity),
            sustainSamples: Number(cal.sustain_samples || 3),
            maxRotationDegrees: Number.isFinite(Number(cal.max_rotation_degrees)) ? Number(cal.max_rotation_degrees) : Infinity,
            maxScaleDelta: Number.isFinite(Number(cal.max_scale_delta)) ? Number(cal.max_scale_delta) : Infinity,
            ordinaryResidualLimitPx: ordinaryResidualLimitPx,
            admittedResidualLimitPx: admittedResidualLimitPx,
            consensusFinalLimitTap: finalTap,
            consensusHypothesisLimitTap: hypothesisTap,
            recovery: rec ? {
                minConfidentLandmarks: Number(rec.min_confident_landmarks),
                sustainSamples: Number(rec.sustain_samples),
                maxDisplacementPx: Number(rec.max_displacement_px),
                maxRotationDegrees: Number(rec.max_rotation_degrees),
                maxScaleDelta: Number(rec.max_scale_delta),
                maxResidualPx: Number(rec.max_residual_px),
            } : null,
        };
    }

    // Save-gate options derived from the saved spec. The save limit is the
    // detector's ordinary registration ceiling (small_translation_max_px / 2);
    // the hypothesis vote uses the detector's formula (max(1.5 tap px,
    // 1.5 x final)) expressed in frame pixels.
    function repinGateOptions(spec) {
        const policy = detectorPolicy(spec);
        const cal = (spec && spec.calibration) || {};
        const rotation = Number(cal.max_rotation_degrees);
        const scale = Number(cal.max_scale_delta);
        return {
            minInliers: Math.max(3, policy.minConfidentLandmarks),
            saveResidualLimitPx: policy.ordinaryResidualLimitPx,
            hypothesisResidualLimitPx: Math.max(1.5 / policy.minScale, 1.5 * policy.ordinaryResidualLimitPx),
            maxRotationDegrees: Number.isFinite(rotation) ? rotation : null,
            maxScaleDelta: Number.isFinite(scale) ? scale : null,
            frameSize: policy.frameSize,
            detector: policy,
        };
    }

    function maximumCornerDisplacement(tf, frameSize) {
        const w = frameSize[0], h = frameSize[1];
        return [[0, 0], [w, 0], [0, h], [w, h], [w / 2, h / 2]].reduce(function (m, p) {
            const q = applySimilarityExact(tf, p[0], p[1]);
            return Math.max(m, Math.hypot(q[0] - p[0], q[1] - p[1]));
        }, 0);
    }

    function translationEvidence(magnitude, residual, threshold) {
        const lower = Math.max(0, magnitude - residual);
        const upper = magnitude + residual;
        if (upper < threshold) return 'belowThreshold';
        if (lower >= threshold) return 'aboveThreshold';
        return magnitude < threshold ? 'boundaryBelowThreshold' : 'boundaryAboveThreshold';
    }

    // ---- Detector prediction after save ----
    //
    // entries: [{name, savedPx:[x,y], evidence:{confident, matched}|null,
    //            recaptured:bool}] — one per ZoneSpec landmark.
    // Emulates the first evaluateFrame after updateZoneSpec (level suspect,
    // every streak zero, no recovery candidate, no invalid latch) on the
    // same frame the evidence came from. Evidence positions are frame pixels
    // (the registration report divides the tap match by the tap scale); a
    // recaptured template is assumed to match itself at its saved position.
    function predictDetectorAfterSave(entries, policy) {
        const xs = policy.xScale, ys = policy.yScale;
        const confident = [];
        (entries || []).forEach(function (e) {
            if (!e.savedPx) return;
            let matched = null;
            if (e.recaptured) matched = e.savedPx;
            else if (e.evidence && e.evidence.confident && e.evidence.matched) matched = e.evidence.matched;
            if (!matched) return;
            confident.push([[e.savedPx[0] * xs, e.savedPx[1] * ys], [matched[0] * xs, matched[1] * ys], e.name]);
        });
        // confidentLandmarks mirrors the detector snapshot field: the confident
        // count before a fit, the consensus (inlier) count after one.
        const out = {
            level: 'suspect',
            reason: 'landmark_evidence_unavailable',
            confidentLandmarks: confident.length,
            confidentMatches: confident.length,
            confidentNames: confident.map(function (p) { return p[2]; }),
            inlierNames: [],
            requiredConfident: policy.minConfidentLandmarks,
            translationX: 0, translationY: 0, rotationDegrees: 0, scale: 1, residualPx: 0,
            samplesToValid: null,
        };
        if (confident.length < policy.minConfidentLandmarks) return out;
        const robust = fitRobustSimilarity(confident, policy.consensusHypothesisLimitTap, policy.consensusFinalLimitTap);
        if (!robust || robust.pairs.length < policy.minConfidentLandmarks) {
            out.reason = 'landmark_consensus_failed';
            out.inlierNames = robust ? robust.pairs.map(function (p) { return p[2]; }) : [];
            out.confidentLandmarks = out.inlierNames.length;
            return out;
        }
        const tf = robust.transform;
        const d = decomposeSimilarity(tf);
        const tx = tf.tx / xs, ty = tf.ty / ys;
        const residual = tf.maxResidual / policy.minScale;
        const magnitude = Math.hypot(tx, ty);
        const rotation = d.rotationDegrees, scale = d.scale;
        const inliers = robust.pairs.length;
        Object.assign(out, {
            confidentLandmarks: inliers,
            inlierNames: robust.pairs.map(function (p) { return p[2]; }),
            translationX: tx, translationY: ty, rotationDegrees: rotation, scale: scale, residualPx: residual,
        });
        const set = function (level, reason, samplesToValid) {
            out.level = level; out.reason = reason;
            out.samplesToValid = samplesToValid === undefined ? null : samplesToValid;
            return out;
        };
        const small = policy.smallTranslationMaxPx;
        const ordinary = policy.ordinaryResidualLimitPx;
        const confirmedMagnitude = Math.max(0, magnitude - residual);
        const rotationOrScale = Math.abs(rotation) > policy.maxRotationDegrees ||
            Math.abs(scale - 1) > policy.maxScaleDelta;
        const outside = rotationOrScale || confirmedMagnitude >= small || residual > ordinary;
        const rec = policy.recovery;
        const recoveryAdmitsResidual = !!rec && outside && residual <= policy.admittedResidualLimitPx;
        if (residual > ordinary && !recoveryAdmitsResidual) return set('suspect', 'registration_residual_too_high');
        if (rec && outside) {
            const sourceTf = {
                a: scale * Math.cos(rotation * Math.PI / 180),
                b: scale * Math.sin(rotation * Math.PI / 180),
                tx: tx, ty: ty,
            };
            const within = inliers >= rec.minConfidentLandmarks &&
                maximumCornerDisplacement(sourceTf, policy.frameSize) <= rec.maxDisplacementPx &&
                Math.abs(rotation) <= rec.maxRotationDegrees &&
                Math.abs(scale - 1) <= rec.maxScaleDelta;
            if (within) {
                // First recovery sample: streak 1.
                if (1 >= rec.sustainSamples) return set('valid', 'automatic_registration_applied', 1);
                return set('suspect', 'automatic_registration_requires_confirmation', rec.sustainSamples);
            }
        }
        if (residual > ordinary && !rotationOrScale && confirmedMagnitude < small) {
            return set('suspect', 'registration_residual_too_high');
        }
        if (rotationOrScale || confirmedMagnitude > policy.largeTranslationPx) {
            return set('invalid', rotationOrScale ? 'rotation_or_scale_detected' : 'large_translation_detected');
        }
        switch (translationEvidence(magnitude, residual, small)) {
            case 'belowThreshold':
            case 'boundaryBelowThreshold':
                return set('valid', magnitude > 0.5 ? 'small_translation_auto_applied' : 'registered', 1);
            case 'aboveThreshold':
                return 1 >= policy.sustainSamples
                    ? set('invalid', 'sustained_translation_detected')
                    : set('suspect', 'translation_requires_confirmation');
            default: // boundaryAboveThreshold with the post-reload level suspect, streak 0
                return 1 >= policy.sustainSamples
                    ? set('invalid', 'sustained_translation_boundary_detected')
                    : set('suspect', 'translation_boundary_uncertain');
        }
    }

    function expectedSummary(expected) {
        if (!expected) return 'expected detector result: unavailable';
        const px = function (v) { return formatPx(v); };
        if (expected.reason === 'landmark_evidence_unavailable') {
            return 'expected suspect: ' + expected.confidentMatches + ' confident (landmark_evidence_unavailable; the detector needs ' +
                expected.requiredConfident + ' landmarks at or above their NCC threshold)';
        }
        if (expected.reason === 'landmark_consensus_failed') {
            return 'expected suspect: ' + expected.confidentMatches + ' confident, ' + expected.inlierNames.length +
                ' coherent (landmark_consensus_failed; needs ' + expected.requiredConfident + ')';
        }
        return 'expected ' + expected.level + ' (' + expected.reason + '): ' + expected.confidentMatches + ' confident, ' +
            expected.inlierNames.length + ' in consensus [' + expected.inlierNames.join(', ') + '] · shift (' +
            expected.translationX.toFixed(2) + ', ' + expected.translationY.toFixed(2) + ') px · rotation ' +
            expected.rotationDegrees.toFixed(3) + '° · residual ' + px(expected.residualPx) + ' px' +
            ' (the detector\'s sub-pixel matcher adds up to ~1 px, which can turn registered into small_translation_auto_applied)';
    }

    // ---- Visual roles: shapes + words, never color alone ----

    function roleLegend() {
        return [
            { role: 'reference', glyph: '+', shape: 'cross', text: 'reference — the position stored in the ZoneSpec; drag this handle' },
            { role: 'match-inlier', glyph: '●', shape: 'filled disc', text: 'observed template match adopted by the fit' },
            { role: 'match-geometric-outlier', glyph: '■', shape: 'square', text: 'observed match rejected: geometric disagreement with the other landmarks' },
            { role: 'match-weak-appearance', glyph: '▼', shape: 'down triangle', text: 'observed match rejected: weak appearance (NCC below this landmark\'s threshold)' },
            { role: 'prediction', glyph: '◆', shape: 'hollow diamond', text: 'predicted position of the current fit for this reference' },
            { role: 'stale', glyph: '○', shape: 'hollow ring', text: 'stale match evidence — it reflects the saved reference, not your unsaved move; save, then Check alignment to re-evaluate' },
        ];
    }

    function evidenceRole(landmark, adoption) {
        const evidence = landmark.evidence;
        if (!evidence || !evidence.matched) return 'unmatched';
        if (!evidence.confident) return 'match-weak-appearance';
        if (adoption === 'rejected') return 'match-geometric-outlier';
        return 'match-inlier';
    }

    // ---- Candidate mapping from dashboard state ----

    // recapturedPx: lmIdx → [x, y] position a template was recaptured at.
    function buildRepinCandidates(landmarks, repinNew, repinExcluded, registrationByName, registrationValid, recapturedPx) {
        return (landmarks || []).map(function (lm, li) {
            const diagnostic = registrationValid ? (registrationByName || {})[lm.name] : null;
            let evidence = null;
            if (diagnostic) {
                evidence = {
                    confident: !!diagnostic.confident,
                    inlier: !!diagnostic.inlier,
                    score: Number.isFinite(diagnostic.score) ? diagnostic.score : null,
                    nccMinimum: Number.isFinite(diagnostic.ncc_minimum) ? diagnostic.ncc_minimum : null,
                    matched: Number.isFinite(diagnostic.matched_x_px) && Number.isFinite(diagnostic.matched_y_px)
                        ? [diagnostic.matched_x_px, diagnostic.matched_y_px]
                        : null,
                };
            }
            const proposed = repinNew && repinNew[li] ? [repinNew[li][0], repinNew[li][1]] : null;
            const recaptured = recapturedPx && recapturedPx[li] ? [recapturedPx[li][0], recapturedPx[li][1]] : null;
            return {
                name: lm.name,
                reference: [lm.px[0], lm.px[1]],
                proposed: proposed,
                include: !(repinExcluded && repinExcluded[li]),
                evidence: evidence,
                recapturedAt: recaptured,
            };
        });
    }

    // Reference positions the save will write, in landmark order: a
    // recaptured landmark keeps the position its template was cut at;
    // included handles keep their proposed position; excluded or unmoved
    // landmarks are reprojected by the fit (rounded), then clamped to the frame.
    function plannedSavedReferences(landmarks, tf, frameSize) {
        const w = frameSize[0], h = frameSize[1];
        const clamp = function (v, hi) { return Math.max(0, Math.min(hi, v)); };
        return landmarks.map(function (lm) {
            let p;
            if (lm.recapturedAt) p = lm.recapturedAt;
            else if (lm.proposed && lm.include !== false) p = lm.proposed;
            else p = applySimilarity(tf, lm.reference[0], lm.reference[1]);
            return [clamp(p[0], w), clamp(p[1], h)];
        });
    }

    // ---- Save gate over the operator's proposed positions ----
    //
    // landmarks: buildRepinCandidates() output.
    // options:   repinGateOptions(spec) — {minInliers, saveResidualLimitPx,
    //            hypothesisResidualLimitPx, maxRotationDegrees, maxScaleDelta,
    //            frameSize, detector}.
    // result.gate is a DASHBOARD code (save_allowed | not_enough_landmarks |
    // no_coherent_subset | outlier_included | transform_out_of_bounds); it is
    // never presented as a detector reason. result.expected carries the
    // detector-vocabulary prediction and is set only when the save is allowed.

    function evaluateRepinFit(landmarks, options) {
        const minInliers = Math.max(2, Number(options.minInliers) || 3);
        const saveLimit = Number(options.saveResidualLimitPx);
        if (!Number.isFinite(saveLimit) || saveLimit <= 0) {
            throw new TypeError('evaluateRepinFit requires a positive saveResidualLimitPx');
        }
        const hypothesisLimit = Number.isFinite(options.hypothesisResidualLimitPx)
            ? Number(options.hypothesisResidualLimitPx)
            : 1.5 * saveLimit;
        const frameSize = options.frameSize || (options.detector && options.detector.frameSize) || [1920, 1080];
        const all = (landmarks || []).slice();
        const candidates = all.filter(function (lm) {
            return lm.proposed && lm.proposed.length === 2 &&
                Number.isFinite(lm.proposed[0]) && Number.isFinite(lm.proposed[1]) &&
                lm.reference && Number.isFinite(lm.reference[0]) && Number.isFinite(lm.reference[1]);
        });
        const included = candidates.filter(function (lm) { return lm.include !== false; });
        const operatorExcludedNames = candidates
            .filter(function (lm) { return lm.include === false; })
            .map(function (lm) { return lm.name; });

        // Landmarks with evidence but no proposed position — appearance-only
        // witnesses. They are displayed but never blamed by the geometry fit.
        const unmatched = all
            .filter(function (lm) { return !candidates.includes(lm); })
            .map(function (lm) {
                const reason = lm.evidence && lm.evidence.matched
                    ? (!lm.evidence.confident ? 'low-ncc' : 'not-snapped')
                    : (lm.evidence ? 'no-match' : 'not-sampled');
                return {
                    name: lm.name,
                    reason: reason,
                    score: lm.evidence ? lm.evidence.score : null,
                    nccMinimum: lm.evidence ? lm.evidence.nccMinimum : null,
                };
            });

        const result = {
            ok: false,
            gate: 'not_enough_landmarks',
            message: '',
            preview: '',
            suggestion: null,
            candidates: candidates.map(function (lm) { return lm.name; }),
            includedNames: included.map(function (lm) { return lm.name; }),
            operatorExcludedNames: operatorExcludedNames,
            autoExcludedNames: [],
            inlierNames: [],
            unmatched: unmatched,
            transform: null,
            scale: null,
            rotationDegrees: null,
            translation: null,
            residuals: [],
            maxResidualPx: 0,
            worst: null,
            saveResidualLimitPx: saveLimit,
            savedReferences: null,
            expected: null,
        };

        if (included.length < minInliers || included.length < 2) {
            result.message = 'Need at least ' + minInliers +
                ' coherent landmarks before applying a camera shift. Currently ' +
                included.length + ' are in the fit' +
                (operatorExcludedNames.length
                    ? ' (' + operatorExcludedNames.join(', ') + ' excluded by you)'
                    : '') + '.';
            return result;
        }

        const includedPairs = included.map(function (lm) { return [lm.reference, lm.proposed, lm.name]; });
        // The all-points fit is for attribution only (it is what the legacy
        // gate reported); selection is the Swift-structured robust search.
        const fullFit = fitSimilarity(includedPairs);
        let selected = fitRobustSimilarity(includedPairs, hypothesisLimit, saveLimit);
        if (selected && selected.pairs.length < minInliers) selected = null;

        const residualRow = function (lm, tf, adopted) {
            const pair = [lm.reference, lm.proposed];
            return {
                name: lm.name,
                residualPx: tf ? similarityResidual(tf, pair) : 0,
                allPointsResidualPx: fullFit ? similarityResidual(fullFit, pair) : null,
                adopted: adopted,
                appearanceStrong: !!(lm.evidence && lm.evidence.confident),
            };
        };
        const worstOf = function (rows) {
            return rows.reduce(function (w, r) { return !w || r.residualPx > w.residualPx ? r : w; }, null);
        };
        const setTransform = function (tf) {
            result.transform = tf ? { a: tf.a, b: tf.b, tx: tf.tx, ty: tf.ty } : null;
            if (tf) {
                const d = decomposeSimilarity(tf);
                result.scale = d.scale;
                result.rotationDegrees = d.rotationDegrees;
                result.translation = d.translation;
            }
        };

        if (!selected) {
            // No subset meets the save limit; attribute the disagreement under
            // the all-points fit so the UI can name the point.
            const residuals = included.map(function (lm) { return residualRow(lm, fullFit, false); });
            const worst = worstOf(residuals);
            result.residuals = residuals;
            result.worst = worst;
            setTransform(fullFit);
            result.maxResidualPx = worst ? worst.residualPx : 0;
            result.gate = 'no_coherent_subset';
            result.message = fullFit
                ? noCoherentSubsetMessage(worst, saveLimit, minInliers)
                : 'Could not fit a transform from the landmark pairs (they are too close together).';
            result.suggestion = fullFit && worst
                ? { action: 'recapture-or-move', names: [worst.name], label: labelForWorst(worst) }
                : null;
            return result;
        }

        const tf = selected.transform;
        const adoptedSet = new Set(selected.pairs.map(function (pair) { return pair[2]; }));
        const residuals = included.map(function (lm) { return residualRow(lm, tf, adoptedSet.has(lm.name)); });
        const notAdopted = residuals.filter(function (r) { return !r.adopted; });

        setTransform(tf);
        result.inlierNames = residuals.filter(function (r) { return r.adopted; }).map(function (r) { return r.name; });
        result.autoExcludedNames = notAdopted.map(function (r) { return r.name; });
        result.residuals = residuals;
        result.maxResidualPx = tf.maxResidual;
        result.worst = notAdopted.length ? worstOf(notAdopted) : worstOf(residuals);

        const bounds = boundsBreached(tf, options);
        if (bounds) {
            result.gate = 'transform_out_of_bounds';
            result.message = bounds.text + ' Cancel the re-pin or physically re-aim the camera; the save must not bake in this pose.';
            return result;
        }

        if (notAdopted.length > 0) {
            result.gate = 'outlier_included';
            result.message = disagreementMessage(result.worst, saveLimit, result.inlierNames.length);
            result.suggestion = {
                action: 'exclude',
                names: notAdopted.map(function (r) { return r.name; }),
                label: excludeLabel(notAdopted),
            };
            return result;
        }

        result.ok = true;
        result.gate = 'save_allowed';
        result.savedReferences = plannedSavedReferences(all, tf, frameSize);
        if (options.detector) {
            result.expected = predictDetectorAfterSave(all.map(function (lm, i) {
                return {
                    name: lm.name,
                    savedPx: result.savedReferences[i],
                    evidence: lm.evidence,
                    recaptured: !!lm.recapturedAt,
                };
            }), options.detector);
        }
        result.preview = previewText(result, options, minInliers);
        return result;
    }

    function boundsBreached(tf, options) {
        const d = decomposeSimilarity(tf);
        if (Number.isFinite(options.maxRotationDegrees) &&
            Math.abs(d.rotationDegrees) > Number(options.maxRotationDegrees)) {
            return {
                kind: 'rotation',
                text: 'Fitted rotation ' + d.rotationDegrees.toFixed(3) + '° exceeds the ' +
                    Number(options.maxRotationDegrees).toFixed(3) + '° limit (max_rotation_degrees).',
            };
        }
        if (Number.isFinite(options.maxScaleDelta) &&
            Math.abs(d.scale - 1) > Number(options.maxScaleDelta)) {
            return {
                kind: 'scale',
                text: 'Fitted scale ' + d.scale.toFixed(5) + ' differs from 1 by more than the ' +
                    Number(options.maxScaleDelta).toFixed(4) + ' limit (max_scale_delta).',
            };
        }
        return null;
    }

    function formatPx(value) { return (Math.round(value * 10) / 10).toFixed(1); }

    function appearanceNote(residual) {
        return residual.appearanceStrong
            ? ' Its template still scores above threshold, which is the signature of a repeated-feature false match — Recapture template after adopting the fit.'
            : ' Its appearance score is below threshold, so the stored template, not the camera, is the weaker witness.';
    }

    function saveLimitText(limit) {
        return 'save limit is ' + formatPx(limit) + ' px (small_translation_max_px / 2, the detector\'s ordinary registration limit)';
    }

    function disagreementMessage(worst, saveLimit, inlierCount) {
        if (!worst) return 'Landmark fit is not coherent.';
        const allPoints = Number.isFinite(worst.allPointsResidualPx) ? worst.allPointsResidualPx : worst.residualPx;
        return worst.name + ' disagrees by ' + formatPx(allPoints) + ' px in the all-points fit (' +
            formatPx(worst.residualPx) + ' px from the fit of the other ' + inlierCount + ' landmarks); ' +
            saveLimitText(saveLimit) + '.' + appearanceNote(worst) +
            ' Exclude it from the fit (or move its handle to the predicted diamond) — do not save while it is included.';
    }

    function noCoherentSubsetMessage(worst, saveLimit, minInliers) {
        if (!worst) return 'No coherent landmark subset found.';
        return 'No subset of ' + minInliers + ' or more landmarks fits within the ' + formatPx(saveLimit) +
            ' px save limit; the largest disagreement is ' + worst.name + ' at ' +
            formatPx(worst.residualPx) + ' px in the all-points fit.' + appearanceNote(worst);
    }

    function excludeLabel(notAdopted) {
        const names = notAdopted.map(function (r) { return r.name + ' (' + formatPx(r.residualPx) + ' px)'; });
        return 'Exclude from fit: ' + names.join(', ');
    }

    function labelForWorst(worst) {
        return 'Review ' + worst.name + ' at ' + formatPx(worst.residualPx) +
            ' px — too few coherent landmarks remain, so check the camera pose before saving';
    }

    function alertsText(expected) {
        if (!expected) return 'spatial alerts resume only after the detector reports valid for the new revision';
        if (expected.level === 'valid') {
            return 'spatial alerts resume on the first post-save sample if the detector agrees';
        }
        if (expected.reason === 'automatic_registration_requires_confirmation') {
            return 'spatial alerts stay paused until ' + expected.samplesToValid +
                ' consistent samples confirm it (automatic_registration_applied); recapturing the geometric outlier avoids the wait';
        }
        return 'spatial alerts stay paused (fail-closed) until the detector reports valid';
    }

    function previewText(result, options, minInliers) {
        const policy = options.detector || null;
        const rotLimit = Number.isFinite(options.maxRotationDegrees) ? Number(options.maxRotationDegrees) : null;
        const scaleLimit = Number.isFinite(options.maxScaleDelta) ? Number(options.maxScaleDelta) : null;
        const parts = [];
        parts.push('Post-save preview: ' + result.inlierNames.length + ' landmarks in the dashboard fit (minimum ' +
            minInliers + ') [' + result.inlierNames.join(', ') + ']');
        if (result.operatorExcludedNames.length) {
            parts.push('excluded by you (reprojected by the fit on save): ' + result.operatorExcludedNames.join(', '));
        }
        parts.push('max residual ' + formatPx(result.maxResidualPx) + ' px; ' + saveLimitText(result.saveResidualLimitPx));
        parts.push('pose change: translation (' + result.translation.x.toFixed(2) + ', ' + result.translation.y.toFixed(2) + ') px · rotation ' +
            result.rotationDegrees.toFixed(3) + '°' + (rotLimit === null ? '' : ' (limit ' + rotLimit.toFixed(3) + '°)') +
            ' · scale ' + result.scale.toFixed(5) + (scaleLimit === null ? '' : ' (limit ±' + scaleLimit.toFixed(4) + ')'));
        if (policy) {
            parts.push('Detector prediction for the first sample after save, relative to the NEW reference (so expect ~0 shift): ' +
                expectedSummary(result.expected));
            parts.push('detector residual limits: ' + formatPx(policy.ordinaryResidualLimitPx) + ' px for immediate valid' +
                (policy.recovery
                    ? '; up to ' + formatPx(policy.admittedResidualLimitPx) + ' px admitted by automatic_recovery.max_residual_px after ' +
                      policy.recovery.sustainSamples + ' consistent samples'
                    : ''));
        }
        parts.push(alertsText(result.expected));
        parts.push('Save moves reference coordinates only — template bytes/hash/anchor change only via Recapture template');
        return parts.join(' · ');
    }

    // Per-landmark screen-reader text for the legend row (no color reliance).
    function landmarkRowText(candidate, residual) {
        const bits = [];
        bits.push(candidate.name);
        bits.push('reference at ' + Math.round(candidate.reference[0]) + ' ' + Math.round(candidate.reference[1]));
        if (candidate.proposed) {
            bits.push('proposed at ' + Math.round(candidate.proposed[0]) + ' ' + Math.round(candidate.proposed[1]));
        } else {
            bits.push('no proposed position');
        }
        if (candidate.include === false) {
            bits.push('excluded from the fit by the operator');
        } else if (residual) {
            bits.push(residual.adopted
                ? 'in the fit, residual ' + formatPx(residual.residualPx) + ' px'
                : 'rejected from the fit by geometry, residual ' + formatPx(residual.residualPx) + ' px');
        }
        if (candidate.evidence) {
            const e = candidate.evidence;
            const score = e.score === null ? 'n/a' : e.score.toFixed(2);
            const threshold = e.nccMinimum === null ? 'n/a' : e.nccMinimum.toFixed(2);
            bits.push(e.confident
                ? 'appearance score ' + score + ' above threshold ' + threshold
                : 'weak appearance: score ' + score + ' below threshold ' + threshold + ' (does not count toward the detector minimum)');
            if (e.confident && residual && !residual.adopted) {
                bits.push('appearance is strong but the position disagrees geometrically — likely a repeated feature');
            }
            if (e.matched) {
                bits.push('observed match at ' + Math.round(e.matched[0]) + ' ' + Math.round(e.matched[1]));
            } else {
                bits.push('no usable observed match');
            }
        } else {
            bits.push('not sampled');
        }
        if (candidate.recapturedAt) bits.push('template recaptured at ' + Math.round(candidate.recapturedAt[0]) + ' ' + Math.round(candidate.recapturedAt[1]));
        return bits.join(' · ');
    }

    // ---- SHA-256 (FIPS 180-4) and base64 over bytes — no WebCrypto needed ----
    // The dashboard is often served over plain HTTP on a LAN, where
    // crypto.subtle is unavailable, and the proxy validates
    // template_sha256 === hex(sha256(decoded template_gray_b64 bytes)).
    //
    // K and the initial hash words are DERIVED from the specification (first
    // 64 primes' cube-root fractions; first 8 primes' square-root fractions)
    // with exact BigInt integer roots, so no constant can be mistyped.

    function firstPrimes(count) {
        const primes = [];
        for (let n = 2; primes.length < count; n++) {
            let prime = true;
            for (let d = 2; d * d <= n; d++) {
                if (n % d === 0) { prime = false; break; }
            }
            if (prime) primes.push(n);
        }
        return primes;
    }

    function bigIntegerRoot(value, degree) {
        if (value === 0n) return 0n;
        const degreeBig = BigInt(degree);
        let x = 1n << BigInt(Math.ceil(value.toString(2).length / degree));
        for (;;) {
            const y = ((degreeBig - 1n) * x + value / x ** (degreeBig - 1n)) / degreeBig;
            if (y >= x) break;
            x = y;
        }
        while (x ** degreeBig > value) x -= 1n;
        while ((x + 1n) ** degreeBig <= value) x += 1n;
        return x;
    }

    const SHA256_K = firstPrimes(64).map(function (prime) {
        return Number(bigIntegerRoot(BigInt(prime) << 96n, 3) & 0xffffffffn);
    });

    const SHA256_H0 = firstPrimes(8).map(function (prime) {
        return Number(bigIntegerRoot(BigInt(prime) << 64n, 2) & 0xffffffffn);
    });

    function toUtf8Bytes(input) {
        if (input instanceof Uint8Array) return input;
        if (Array.isArray(input)) return Uint8Array.from(input);
        if (typeof input === 'string') {
            if (typeof TextEncoder !== 'undefined') return new TextEncoder().encode(input);
            const bytes = [];
            for (let i = 0; i < input.length; i++) {
                let code = input.charCodeAt(i);
                if (code < 0x80) bytes.push(code);
                else if (code < 0x800) bytes.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
                else bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
            }
            return Uint8Array.from(bytes);
        }
        throw new TypeError('sha256Hex expects bytes or a string');
    }

    function sha256Hex(input) {
        const message = toUtf8Bytes(input);
        const bitLength = message.length * 8;
        const withOne = message.length + 1;
        const totalLen = withOne % 64 <= 56 ? withOne + (56 - (withOne % 64)) : withOne + (120 - (withOne % 64));
        const padded = new Uint8Array(totalLen + 8);
        padded.set(message);
        padded[message.length] = 0x80;
        const view = new DataView(padded.buffer);
        // 64-bit big-endian length; messages here are far below 2^32 bytes.
        view.setUint32(totalLen + 4, bitLength >>> 0);

        let h0 = SHA256_H0[0], h1 = SHA256_H0[1], h2 = SHA256_H0[2], h3 = SHA256_H0[3];
        let h4 = SHA256_H0[4], h5 = SHA256_H0[5], h6 = SHA256_H0[6], h7 = SHA256_H0[7];
        const w = new Uint32Array(64);
        const rotr = function (x, n) { return (x >>> n) | (x << (32 - n)); };

        for (let chunk = 0; chunk < padded.length; chunk += 64) {
            for (let t = 0; t < 16; t++) w[t] = view.getUint32(chunk + t * 4);
            for (let t = 16; t < 64; t++) {
                const w15 = w[t - 15], w2 = w[t - 2];
                const s0 = rotr(w15, 7) ^ rotr(w15, 18) ^ (w15 >>> 3);
                const s1 = rotr(w2, 17) ^ rotr(w2, 19) ^ (w2 >>> 10);
                w[t] = (w[t - 16] + s0 + w[t - 7] + s1) >>> 0;
            }
            let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
            for (let t = 0; t < 64; t++) {
                const s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
                const ch = (e & f) ^ (~e & g);
                const temp1 = (h + s1 + ch + SHA256_K[t] + w[t]) >>> 0;
                const s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
                const maj = (a & b) ^ (a & c) ^ (b & c);
                const temp2 = (s0 + maj) >>> 0;
                h = g; g = f; f = e;
                e = (d + temp1) >>> 0;
                d = c; c = b; b = a;
                a = (temp1 + temp2) >>> 0;
            }
            h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0; h3 = (h3 + d) >>> 0;
            h4 = (h4 + e) >>> 0; h5 = (h5 + f) >>> 0; h6 = (h6 + g) >>> 0; h7 = (h7 + h) >>> 0;
        }
        return [h0, h1, h2, h3, h4, h5, h6, h7]
            .map(function (word) { return ('00000000' + (word >>> 0).toString(16)).slice(-8); })
            .join('');
    }

    const BASE64_TABLE = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

    function base64FromBytes(input) {
        const bytes = toUtf8Bytes(input);
        let out = '';
        for (let i = 0; i < bytes.length; i += 3) {
            const b0 = bytes[i];
            const b1 = i + 1 < bytes.length ? bytes[i + 1] : -1;
            const b2 = i + 2 < bytes.length ? bytes[i + 2] : -1;
            out += BASE64_TABLE[b0 >> 2];
            out += BASE64_TABLE[((b0 & 0x3) << 4) | (b1 < 0 ? 0 : (b1 >> 4))];
            out += b1 < 0 ? '=' : BASE64_TABLE[((b1 & 0xf) << 2) | (b2 < 0 ? 0 : (b2 >> 6))];
            out += b2 < 0 ? '=' : BASE64_TABLE[b2 & 0x3f];
        }
        return out;
    }

    // ---- Fresh-baseline gate for template recapture ----
    //
    // The dashboard server (serveZonesBaseline) answers /zones/baseline.jpg?fresh=1
    // with 503 when go2rtc cannot supply a new frame, and otherwise serves
    // baseline-current.jpg with X-Snapshot-Source / X-Snapshot-Mtime (unix
    // seconds). Without ?fresh=1 it may silently serve the 60 s cache, so a recapture must refuse
    // anything but a just-refreshed baseline-current.jpg.
    //
    // meta: {status, source, mtimeSeconds, serverDateMs|null, receivedAtMs}

    const FRESH_BASELINE_SOURCE = 'baseline-current.jpg';
    const FRESH_BASELINE_MAX_AGE_SECONDS = 30;

    function assessFreshBaseline(meta, maxAgeSeconds) {
        const maxAge = Number.isFinite(maxAgeSeconds) ? maxAgeSeconds : FRESH_BASELINE_MAX_AGE_SECONDS;
        const refuse = function (why) {
            return { ok: false, error: 'Recapture refused: ' + why + ' Template bytes were not changed.' };
        };
        if (!meta || meta.status !== 200) {
            return refuse('the proxy could not fetch a fresh camera frame (HTTP ' + (meta ? meta.status : 'n/a') +
                '); check go2rtc and retry.');
        }
        if (meta.source !== FRESH_BASELINE_SOURCE) {
            return refuse('the proxy served "' + (meta.source || 'an unlabelled snapshot') + '" instead of a fresh ' +
                FRESH_BASELINE_SOURCE + ' (a static fallback is never a valid template source).');
        }
        const mtime = Number(meta.mtimeSeconds);
        if (!Number.isFinite(mtime) || mtime <= 0) {
            return refuse('the snapshot has no X-Snapshot-Mtime, so its age cannot be proven.');
        }
        // Prefer the server's own Date header so browser clock skew cannot
        // make an old frame look fresh (or a fresh one look old).
        const nowMs = Number.isFinite(meta.serverDateMs) ? meta.serverDateMs : meta.receivedAtMs;
        const ageSeconds = nowMs / 1000 - mtime;
        // Date has one-second resolution; allow that much negative age.
        if (!Number.isFinite(ageSeconds) || ageSeconds > maxAge || ageSeconds < -2) {
            return refuse('the snapshot is ' + (Number.isFinite(ageSeconds) ? Math.round(ageSeconds) + ' s' : 'of unknown age') +
                ' old (limit ' + maxAge + ' s).');
        }
        return { ok: true, ageSeconds: Math.max(0, ageSeconds) };
    }

    // ---- Detector-equivalent tap luma ----
    //
    // The detector matches templates on the calibration.tap_size frame: the
    // Y plane of the motion branch's `nvvideoconvert ! video/x-raw,format=NV12,
    // width=320,height=180` output (detector/Sources/Detector/GStreamerFrameReader.swift). No interpolation-method is set on
    // that element, so it uses the DeepStream default (6, "Default"), which is
    // nearest-neighbour on both VIC and GPU. This helper reproduces that:
    // nearest-neighbour sampling at pixel centres (src = floor((dst + 0.5) *
    // src_w / dst_w)) of the whole decoded image, then JFIF luma
    // Y = 0.299 R + 0.587 G + 0.114 B, which inverts the browser's JPEG
    // YCbCr→RGB decode back to the stored Y channel. The remaining
    // differences from the device (JPEG re-encode of go2rtc's frame; JPEG
    // full-range vs NV12 video-range Y) are an affine intensity change or
    // compression noise, to which zero-normalised cross-correlation is
    // invariant or insensitive.
    //
    // image: {width, height, data: Uint8ClampedArray RGBA (canvas ImageData shape)}

    function lumaAt(data, offset) {
        return Math.round(0.299 * data[offset] + 0.587 * data[offset + 1] + 0.114 * data[offset + 2]);
    }

    function downsampleToTapLuma(image, tapWidth, tapHeight) {
        const out = new Uint8Array(tapWidth * tapHeight);
        for (let y = 0; y < tapHeight; y++) {
            const sy = Math.min(image.height - 1, Math.floor((y + 0.5) * image.height / tapHeight));
            for (let x = 0; x < tapWidth; x++) {
                const sx = Math.min(image.width - 1, Math.floor((x + 0.5) * image.width / tapWidth));
                out[y * tapWidth + x] = lumaAt(image.data, (sy * image.width + sx) * 4);
            }
        }
        return out;
    }

    // ---- Template recapture ----
    //
    // framePoint: [x, y] landmark position in frame_size pixels (the ZoneSpec
    //             px the detector will be given for this landmark).
    // geometry:   {frameSize: spec.frame_size, tapSize: spec.calibration.tap_size}
    //
    // Mirrors SceneValidityChecker.makeTemplates/match: the detector scales px
    // by tap/frame, searches with the template's top-left at (source - anchor)
    // and reports matched = left + anchor. So the crop is cut from the tap
    // frame with an integer top-left nearest to (tapPoint - size/2), and the
    // anchor is the fractional tap-pixel offset tapPoint - topLeft; on the
    // same frame the detector then matches this template exactly at the
    // landmark. Produces the fields the proxy validates:
    //   template_sha256 === hex(sha256(decoded template_gray_b64)).

    function captureTemplatePatch(image, framePoint, templateSize, geometry) {
        if (!image || !Number.isFinite(image.width) || !Number.isFinite(image.height) || !image.data) {
            return { ok: false, error: 'the fresh baseline image is not readable (it must be drawn to a same-origin canvas)' };
        }
        if (image.data.length < image.width * image.height * 4) {
            return { ok: false, error: 'the baseline pixel buffer is truncated' };
        }
        const frameSize = geometry && geometry.frameSize;
        const tapSize = geometry && geometry.tapSize;
        if (!frameSize || !tapSize || !(frameSize[0] > 0 && frameSize[1] > 0 && tapSize[0] > 0 && tapSize[1] > 0)) {
            return { ok: false, error: 'the ZoneSpec has no frame_size / calibration.tap_size, so the detector geometry is unknown' };
        }
        // The tap is the whole frame scaled; an image of another aspect ratio
        // cannot be the same view.
        const imageAspect = image.width / image.height;
        const frameAspect = frameSize[0] / frameSize[1];
        if (Math.abs(imageAspect / frameAspect - 1) > 0.01) {
            return { ok: false, error: 'the baseline is ' + image.width + '×' + image.height + ' but the ZoneSpec frame is ' +
                frameSize[0] + '×' + frameSize[1] + ' — refusing to cut a template from a different view' };
        }
        const w = Math.round(templateSize[0]);
        const h = Math.round(templateSize[1]);
        if (!(w > 2 && h > 2)) {
            return { ok: false, error: 'template_size must be larger than 2×2 to recapture' };
        }
        const tapW = Math.round(tapSize[0]), tapH = Math.round(tapSize[1]);
        const tapX = framePoint[0] * tapW / frameSize[0];
        const tapY = framePoint[1] * tapH / frameSize[1];
        const left = Math.round(tapX - w / 2);
        const top = Math.round(tapY - h / 2);
        if (left < 0 || top < 0 || left + w > tapW || top + h > tapH) {
            return { ok: false, error: 'the ' + w + '×' + h + ' tap-pixel template would leave the ' + tapW + '×' + tapH +
                ' detector frame — nudge the point inward before recapturing' };
        }
        const tap = downsampleToTapLuma(image, tapW, tapH);
        const gray = new Uint8Array(w * h);
        let sum = 0;
        for (let v = 0; v < h; v++) {
            for (let u = 0; u < w; u++) {
                const value = tap[(top + v) * tapW + (left + u)];
                gray[v * w + u] = value;
                sum += value;
            }
        }
        const mean = sum / gray.length;
        let centeredEnergy = 0;
        for (let i = 0; i < gray.length; i++) {
            const centered = gray[i] - mean;
            centeredEnergy += centered * centered;
        }
        // Same floor as SceneValidityChecker.makeTemplate (energy > 1).
        if (centeredEnergy <= 1) {
            return { ok: false, error: 'the patch has no texture (flat) — the detector would drop it; pick a distinct landmark' };
        }
        return {
            ok: true,
            templateSize: [w, h],
            templateAnchor: [tapX - left, tapY - top],
            tapPoint: [tapX, tapY],
            tapTopLeft: [left, top],
            grayBytes: gray,
            templateGrayBase64: base64FromBytes(gray),
            templateSha256: sha256Hex(gray),
            centeredEnergy: centeredEnergy,
        };
    }

    return {
        fitSimilarity: fitSimilarity,
        applySimilarity: applySimilarity,
        applySimilarityExact: applySimilarityExact,
        similarityResidual: similarityResidual,
        similarityMaxResidual: similarityMaxResidual,
        decomposeSimilarity: decomposeSimilarity,
        trimmedRobustSimilarity: trimmedRobustSimilarity,
        fitRobustSimilarity: fitRobustSimilarity,
        detectorPolicy: detectorPolicy,
        repinGateOptions: repinGateOptions,
        predictDetectorAfterSave: predictDetectorAfterSave,
        expectedSummary: expectedSummary,
        plannedSavedReferences: plannedSavedReferences,
        roleLegend: roleLegend,
        evidenceRole: evidenceRole,
        buildRepinCandidates: buildRepinCandidates,
        evaluateRepinFit: evaluateRepinFit,
        landmarkRowText: landmarkRowText,
        previewText: previewText,
        formatPx: formatPx,
        sha256Hex: sha256Hex,
        base64FromBytes: base64FromBytes,
        FRESH_BASELINE_SOURCE: FRESH_BASELINE_SOURCE,
        FRESH_BASELINE_MAX_AGE_SECONDS: FRESH_BASELINE_MAX_AGE_SECONDS,
        assessFreshBaseline: assessFreshBaseline,
        downsampleToTapLuma: downsampleToTapLuma,
        captureTemplatePatch: captureTemplatePatch,
    };
}));
