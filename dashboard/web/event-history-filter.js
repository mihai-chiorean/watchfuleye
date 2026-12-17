'use strict';

// Pure event-history filter rules shared by monitor.html and Node tests. The
// browser gets window.eventHistoryFilter; CommonJS gets module.exports.
(function install(root, factory) {
    const api = factory();
    if (typeof module === 'object' && module.exports) module.exports = api;
    if (root) root.eventHistoryFilter = api;
})(typeof globalThis !== 'undefined' ? globalThis : this, function build() {
    function eventTypeKey(ev) {
        if (ev && ev.alert_category === 'interaction') return 'interaction';
        if (ev && ev.alert_category === 'tamper') return 'tamper';
        if (ev && ev.alert_category === 'person_at_bike') return 'person_at_bike';
        const objectClass = String((ev && ev.stream && ev.stream.object) || '').toLowerCase();
        const transition = String((ev && ev.dwell_kind) || '').toLowerCase();
        if (objectClass === 'motorcycle' && ['gone', 'present', 'absent'].includes(transition)) {
            return 'motorcycle_' + transition;
        }
        if (objectClass === 'person' && ['gone', 'present', 'absent'].includes(transition)) {
            return 'person_' + transition;
        }
        return 'other';
    }

    function matches(ev, typeFilter, reviewFilter) {
        const typeMatches = typeFilter === 'all' || eventTypeKey(ev) === typeFilter;
        const validity = ev && (ev.verifier_status || ev.vlm_alert_validity);
        const reviewMatches = reviewFilter === 'all'
            || (reviewFilter === 'unreviewed' ? !validity : validity === reviewFilter);
        return typeMatches && reviewMatches;
    }

    function shouldClearSelection(clearHiddenSelection, selectedEventId, visibleEvents) {
        return Boolean(
            clearHiddenSelection
            && selectedEventId
            && !visibleEvents.some(ev => ev.id === selectedEventId)
        );
    }

    return { eventTypeKey, matches, shouldClearSelection };
});
