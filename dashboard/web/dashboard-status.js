'use strict';

// Pure dashboard status rules shared by monitor.html and Node tests. The
// browser gets window.dashboardStatus; CommonJS gets module.exports.
(function install(root, factory) {
    const api = factory();
    if (typeof module === 'object' && module.exports) module.exports = api;
    if (root) root.dashboardStatus = api;
})(typeof globalThis !== 'undefined' ? globalThis : this, function build() {
    const detectorStates = {
        ready: {
            code: 'ready',
            label: 'Detector ready',
            visual: 'online',
            metricClass: 'status-ok',
            logLevel: 'success',
        },
        sceneCheck: {
            code: 'scene_check_needed',
            label: 'Scene check needed',
            visual: 'checking',
            metricClass: 'status-warning',
            logLevel: 'warning',
        },
        notProcessing: {
            code: 'not_processing',
            label: 'Detector not processing',
            visual: 'offline',
            metricClass: 'status-error',
            logLevel: 'error',
        },
        unknown: {
            code: 'unknown',
            label: 'Detector status unknown',
            visual: 'checking',
            metricClass: 'status-warning',
            logLevel: 'warning',
        },
    };

    function detectorHealth(result) {
        if (!result || result.reachable !== true) return detectorStates.notProcessing;

        if (!Number.isInteger(result.httpStatus)) return detectorStates.unknown;

        const health = result.payload;
        if (!health || typeof health !== 'object' || Array.isArray(health)) {
            return detectorStates.unknown;
        }

        const expected = health.expected_streams;
        const recent = health.recent_streams;
        const stale = health.stale_streams;
        const healthStatus = health.status;
        const sceneLevel = health.scene_validity && health.scene_validity.level;
        const hasFrameShape = Number.isInteger(expected) && expected > 0
            && Number.isInteger(recent) && recent >= 0
            && Array.isArray(stale);

        if (!hasFrameShape || typeof healthStatus !== 'string' || typeof sceneLevel !== 'string') {
            return detectorStates.unknown;
        }

        const framesCurrent = recent === expected && stale.length === 0;
        if (result.httpStatus === 503 || !framesCurrent) return detectorStates.notProcessing;
        if (result.httpStatus < 200 || result.httpStatus >= 300) return detectorStates.unknown;

        if (sceneLevel === 'suspect' || sceneLevel === 'invalid') {
            return detectorStates.sceneCheck;
        }
        if (healthStatus === 'ready' && sceneLevel === 'valid') return detectorStates.ready;
        return detectorStates.unknown;
    }

    function createRefreshCoordinator(options = {}) {
        const deadlineMs = options.deadlineMs ?? 4000;
        const setTimer = options.setTimer ?? setTimeout;
        const clearTimer = options.clearTimer ?? clearTimeout;
        const makeAbortController = options.makeAbortController ?? (() => new AbortController());
        let generation = 0;
        let active = null;

        function start(onDeadline) {
            if (active) {
                clearTimer(active.timer);
                active.controller.abort('superseded');
            }

            generation += 1;
            const ownGeneration = generation;
            const controller = makeAbortController();
            const cycle = {
                generation: ownGeneration,
                signal: controller.signal,
                isCurrent() {
                    return active !== null
                        && active.generation === ownGeneration
                        && !controller.signal.aborted;
                },
                finish() {
                    if (active && active.generation === ownGeneration) {
                        clearTimer(active.timer);
                        active = null;
                    }
                },
            };
            const timer = setTimer(() => {
                if (active && active.generation === ownGeneration) {
                    controller.abort('deadline');
                    if (typeof onDeadline === 'function') onDeadline();
                }
            }, deadlineMs);
            active = { generation: ownGeneration, controller, timer };
            return cycle;
        }

        function cancel() {
            if (!active) return;
            clearTimer(active.timer);
            active.controller.abort('cancelled');
            active = null;
        }

        return { start, cancel };
    }

    function runRefresh(coordinator, handlers) {
        const settled = { health: false, metrics: false };
        const cycle = coordinator.start(() => {
            if (typeof handlers.renderDeadline === 'function') {
                handlers.renderDeadline({
                    health: !settled.health,
                    metrics: !settled.metrics,
                });
            }
        });
        function observe(name, load, render) {
            return Promise.resolve()
                .then(() => load(cycle.signal))
                .then((value) => {
                    if (!cycle.isCurrent()) return false;
                    render(value);
                    return true;
                })
                .catch(() => false)
                .finally(() => { settled[name] = true; });
        }

        const health = observe('health', handlers.loadHealth, handlers.renderHealth);
        const metrics = observe('metrics', handlers.loadMetrics, handlers.renderMetrics);
        const completion = Promise.allSettled([health, metrics]).then(() => cycle.finish());
        return { cycle, health, metrics, completion };
    }

    // The detector does not report its model over /healthz or /metrics, so the
    // dashboard carries one description of the shipped detector config. A Node
    // test checks it against detector/nvinfer_config.txt so it cannot drift
    // silently. The model itself is yours (any YOLO26-style ONNX export).
    const detectorStack = Object.freeze({
        model: 'YOLO26',
        classCount: 11,
        inputPixels: 1280,
        tracker: 'NvDCF',
    });

    function detectorStackLabel() {
        const d = detectorStack;
        return `${d.model} · ${d.classCount} classes @ ${d.inputPixels} · ${d.tracker} tracking`;
    }

    return {
        detectorHealth, createRefreshCoordinator, runRefresh,
        detectorStack, detectorStackLabel,
    };
});
