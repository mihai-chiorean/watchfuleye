(function (root, factory) {
    'use strict';

    const policy = factory();
    if (typeof module === 'object' && module.exports) {
        module.exports = policy;
    } else {
        root.LiveOverlayPolicy = policy;
    }
}(typeof globalThis !== 'undefined' ? globalThis : this, function () {
    'use strict';

    const MSE_TARGET_LAG_SECONDS = 0.10;
    const MSE_ENTER_CATCH_UP_SECONDS = 0.25;
    const MSE_HARD_SEEK_LAG_SECONDS = 5.0;
    const MSE_BACK_BUFFER_SECONDS = 5.0;
    const MSE_MIN_TRIM_PROGRESS_SECONDS = 0.25;
    const MSE_MIN_PLAYBACK_RATE = 1.0;
    const MSE_MAX_PLAYBACK_RATE = 1.5;
    const V1_CANARY_BUDGET_NS = 100_000_000;

    const V1_CANARY_SUPPRESSION = Object.freeze({
        NONE: 'none',
        NO_RVFC: 'no_rvfc',
        BEFORE_CALIBRATION: 'before_calibration',
        INVALID_TIMING: 'invalid_timing',
        NO_CANDIDATE: 'no_candidate',
        AMBIGUOUS_CANDIDATE: 'ambiguous_candidate',
        CONFLICTING_SAME_PTS: 'conflicting_same_pts',
        INVALID_METADATA: 'invalid_metadata',
        OVER_BUDGET: 'over_budget',
        RESET: 'reset',
    });

    function clamp(value, minimum, maximum) {
        return Math.max(minimum, Math.min(maximum, value));
    }

    function validRanges(ranges) {
        if (!Array.isArray(ranges)) return [];
        return ranges.filter((range) => range &&
            Number.isFinite(range.start) &&
            Number.isFinite(range.end) &&
            range.end >= range.start);
    }

    function deepEqualJson(left, right) {
        if (Object.is(left, right)) return true;
        if (typeof left !== typeof right || left === null || right === null) return false;
        if (Array.isArray(left) || Array.isArray(right)) {
            if (!Array.isArray(left) || !Array.isArray(right) || left.length !== right.length) {
                return false;
            }
            return left.every((value, index) => deepEqualJson(value, right[index]));
        }
        if (typeof left !== 'object') return false;

        const leftKeys = Object.keys(left).sort();
        const rightKeys = Object.keys(right).sort();
        if (leftKeys.length !== rightKeys.length) return false;
        for (let index = 0; index < leftKeys.length; index++) {
            if (leftKeys[index] !== rightKeys[index]) return false;
            const key = leftKeys[index];
            if (!deepEqualJson(left[key], right[key])) return false;
        }
        return true;
    }

    /**
     * Decide one MSE maintenance cycle without touching a video element or a
     * SourceBuffer. The caller applies seek/rate immediately, then starts at
     * most one asynchronous remove before attempting another append.
     */
    function decideMsePlayback(input) {
        const options = input || {};
        const ranges = validRanges(options.ranges);
        const currentTime = options.currentTime;

        if (ranges.length === 0 || !Number.isFinite(currentTime)) {
            return {
                kind: 'noop',
                reason: ranges.length === 0 ? 'no_buffered_range' : 'invalid_current_time',
                lagSeconds: null,
                catchingUp: false,
                playbackRate: null,
                seekTo: null,
                remove: null,
            };
        }

        const targetLag = options.targetLagSeconds ?? MSE_TARGET_LAG_SECONDS;
        const enterCatchUp = options.enterCatchUpSeconds ?? MSE_ENTER_CATCH_UP_SECONDS;
        const hardSeekLag = options.hardSeekLagSeconds ?? MSE_HARD_SEEK_LAG_SECONDS;
        const backBuffer = options.backBufferSeconds ?? MSE_BACK_BUFFER_SECONDS;
        const minTrimProgress = options.minTrimProgressSeconds ?? MSE_MIN_TRIM_PROGRESS_SECONDS;
        const finalRange = ranges[ranges.length - 1];
        const lagSeconds = finalRange.end - currentTime;
        const outsideFinalRange = currentTime < finalRange.start || currentTime > finalRange.end;
        const mustSeek = outsideFinalRange || lagSeconds >= hardSeekLag;
        const seekTo = mustSeek
            ? Math.max(finalRange.start, finalRange.end - targetLag)
            : null;

        let catchingUp = Boolean(options.catchingUp);
        if (mustSeek || lagSeconds <= targetLag) {
            catchingUp = false;
        } else if (lagSeconds >= enterCatchUp) {
            catchingUp = true;
        }

        const playbackRate = catchingUp
            ? clamp(
                1 + (lagSeconds - targetLag),
                MSE_MIN_PLAYBACK_RATE,
                MSE_MAX_PLAYBACK_RATE,
            )
            : MSE_MIN_PLAYBACK_RATE;

        const firstRange = ranges[0];
        const trimTo = finalRange.end - backBuffer;
        // MediaSource quantizes removals to coded-sample boundaries. Requiring
        // 250 ms of observable trim opportunity prevents updateend from looping
        // on a tiny floating/sub-sample remainder and lets the append queue run
        // until enough additional back buffer has accumulated.
        const remove = trimTo - firstRange.start >= minTrimProgress
            ? { start: firstRange.start, end: trimTo }
            : null;

        return {
            kind: 'maintain',
            reason: mustSeek ? (outsideFinalRange ? 'outside_final_range' : 'hard_seek') : 'steady',
            lagSeconds,
            catchingUp,
            playbackRate,
            seekTo,
            remove,
        };
    }

    function suppressed(reason, details) {
        return Object.assign({
            status: 'suppressed',
            matched: false,
            suppressionReason: reason,
            selected: null,
            estimatedPtsNs: null,
            signedResidualNs: null,
            absoluteResidualNs: null,
            budgetNs: V1_CANARY_BUDGET_NS,
        }, details || {});
    }

    /**
     * Choose the nearest v1 PTS heuristic candidate. A match is eligible only
     * after calibration and at an inclusive 100 ms error boundary. The entry
     * is returned intact so diagnostics retain frameNum, ptsNs, timestampMs,
     * identity extensions, and a valid empty detections array.
     */
    function selectV1CanaryFrame(input) {
        const options = input || {};
        const budgetNs = Number.isFinite(options.budgetNs) && options.budgetNs >= 0
            ? options.budgetNs
            : V1_CANARY_BUDGET_NS;

        if (!options.rvfcAvailable) {
            return suppressed(V1_CANARY_SUPPRESSION.NO_RVFC, { budgetNs });
        }
        if (options.calibrationOffsetNs === null || options.calibrationOffsetNs === undefined) {
            return suppressed(V1_CANARY_SUPPRESSION.BEFORE_CALIBRATION, { budgetNs });
        }
        if (!Number.isFinite(options.calibrationOffsetNs) || !Number.isFinite(options.mediaTimeNs)) {
            return suppressed(V1_CANARY_SUPPRESSION.INVALID_TIMING, { budgetNs });
        }
        if (!Array.isArray(options.ring)) {
            return suppressed(V1_CANARY_SUPPRESSION.INVALID_METADATA, { budgetNs });
        }

        const estimatedPtsNs = options.mediaTimeNs + options.calibrationOffsetNs;
        if (!Number.isFinite(estimatedPtsNs)) {
            return suppressed(V1_CANARY_SUPPRESSION.INVALID_TIMING, { budgetNs });
        }

        let selected = null;
        let signedResidualNs = null;
        let absoluteResidualNs = Infinity;
        let ambiguousCandidate = false;
        let conflictingSamePts = false;
        for (const entry of options.ring) {
            if (!entry || !Number.isFinite(entry.ptsNs) || entry.ptsNs < 0) continue;
            const signed = entry.ptsNs - estimatedPtsNs;
            const absolute = Math.abs(signed);
            if (absolute < absoluteResidualNs) {
                selected = entry;
                signedResidualNs = signed;
                absoluteResidualNs = absolute;
                ambiguousCandidate = false;
                conflictingSamePts = false;
            } else if (absolute === absoluteResidualNs && entry.ptsNs !== selected.ptsNs) {
                // Array order is not frame identity evidence. A midpoint between
                // distinct PTS values therefore draws neither. Same numeric PTS
                // duplicates are evaluated separately below.
                ambiguousCandidate = true;
            } else if (absolute === absoluteResidualNs && entry.ptsNs === selected.ptsNs &&
                       !deepEqualJson(entry, selected)) {
                // Same-PTS delivery duplicates coalesce only when the complete
                // identity/detection payload is deeply identical. A disagreement
                // is deterministic corruption evidence even in shadow mode.
                conflictingSamePts = true;
            }
        }

        if (!selected) {
            return suppressed(
                options.ring.length > 0
                    ? V1_CANARY_SUPPRESSION.INVALID_METADATA
                    : V1_CANARY_SUPPRESSION.NO_CANDIDATE,
                { estimatedPtsNs, budgetNs },
            );
        }

        if (conflictingSamePts) {
            return suppressed(V1_CANARY_SUPPRESSION.CONFLICTING_SAME_PTS, {
                estimatedPtsNs,
                absoluteResidualNs,
                budgetNs,
            });
        }

        if (ambiguousCandidate) {
            return suppressed(V1_CANARY_SUPPRESSION.AMBIGUOUS_CANDIDATE, {
                estimatedPtsNs,
                absoluteResidualNs,
                budgetNs,
            });
        }

        const details = {
            selected,
            estimatedPtsNs,
            signedResidualNs,
            absoluteResidualNs,
            budgetNs,
        };
        if (!Array.isArray(selected.detections)) {
            return suppressed(V1_CANARY_SUPPRESSION.INVALID_METADATA, details);
        }
        if (absoluteResidualNs > budgetNs) {
            return suppressed(V1_CANARY_SUPPRESSION.OVER_BUDGET, details);
        }

        return Object.assign({
            status: 'matched',
            matched: true,
            suppressionReason: V1_CANARY_SUPPRESSION.NONE,
        }, details);
    }

    function createV1CanaryState(ring) {
        return {
            ring: Array.isArray(ring) ? ring : [],
            calibrationOffsetNs: null,
            noMatchSince: null,
            lastDecision: suppressed(V1_CANARY_SUPPRESSION.BEFORE_CALIBRATION),
        };
    }

    function resetV1CanaryState(state) {
        if (!state || typeof state !== 'object') return state;
        if (Array.isArray(state.ring)) state.ring.length = 0;
        state.calibrationOffsetNs = null;
        state.noMatchSince = null;
        state.lastDecision = suppressed(V1_CANARY_SUPPRESSION.RESET);
        return state;
    }

    return Object.freeze({
        MSE_TARGET_LAG_SECONDS,
        MSE_ENTER_CATCH_UP_SECONDS,
        MSE_HARD_SEEK_LAG_SECONDS,
        MSE_BACK_BUFFER_SECONDS,
        MSE_MIN_TRIM_PROGRESS_SECONDS,
        V1_CANARY_BUDGET_NS,
        V1_CANARY_SUPPRESSION,
        decideMsePlayback,
        selectV1CanaryFrame,
        createV1CanaryState,
        resetV1CanaryState,
    });
}));
