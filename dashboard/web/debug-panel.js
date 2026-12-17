'use strict';

// Open/close behaviour of the floating debug panel in monitor.html. Kept as a
// small DOM-light module so Node tests can drive it with fakes. The browser
// gets window.debugPanel; CommonJS gets module.exports.
//
// State model (persisted per browser in localStorage, never required):
//   '1'    the user closed the panel; it stays closed across reloads
//   '0'    the user opened it explicitly (also the only way to see it on a
//          phone, where it is hidden by default)
//   unset  default: shown on wide screens, hidden on narrow ones
// "#debug=show" in the URL always opens the panel and clears a stored close.
(function install(root, factory) {
    const api = factory();
    if (typeof module === 'object' && module.exports) module.exports = api;
    if (root) root.debugPanel = api;
})(typeof globalThis !== 'undefined' ? globalThis : this, function build() {
    const STORAGE_KEY = 'swift-edge-vision.debugPanel';
    const HIDDEN_CLASS = 'dp-hidden';
    const FORCE_SHOW_CLASS = 'dp-force-show';

    function readStored(storage) {
        try {
            const value = storage && storage.getItem(STORAGE_KEY);
            return value === '1' || value === '0' ? value : null;
        } catch (_) {
            return null;
        }
    }

    function writeStored(storage, value) {
        try {
            if (!storage) return;
            if (value === null) storage.removeItem(STORAGE_KEY);
            else storage.setItem(STORAGE_KEY, value);
        } catch (_) {
            // Private mode or blocked storage: the panel still works, it just
            // forgets the choice on reload.
        }
    }

    function isEditable(target) {
        if (!target) return false;
        const tag = String(target.tagName || '').toUpperCase();
        return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || target.isContentEditable === true;
    }

    // hash is window.location.hash. Returns 'show' | 'full' | null.
    function hashMode(hash) {
        const params = new URLSearchParams(String(hash || '').replace(/^#/, ''));
        const mode = params.get('debug');
        return mode === 'show' || mode === 'full' ? mode : null;
    }

    // options: { panel, closeButton, toggleButton, storage, hash, isNarrow, document }
    function create(options) {
        const panel = options.panel;
        const doc = options.document;
        const storage = options.storage || null;
        const isNarrow = typeof options.isNarrow === 'function' ? options.isNarrow : () => false;
        const mode = hashMode(options.hash);

        // "#debug=show" and "#debug=full" both mean "I want to see it".
        if (mode !== null) writeStored(storage, '0');

        function state() {
            return readStored(storage);
        }

        function isOpen() {
            const stored = state();
            if (stored === '1') return false;
            if (stored === '0') return true;
            return !isNarrow();
        }

        function render() {
            const open = isOpen();
            const stored = state();
            panel.classList.toggle(HIDDEN_CLASS, stored === '1' || (stored === null && isNarrow()));
            panel.classList.toggle(FORCE_SHOW_CLASS, stored === '0');
            if (panel.setAttribute) panel.setAttribute('aria-hidden', open ? 'false' : 'true');
            const toggle = options.toggleButton;
            if (toggle && toggle.setAttribute) toggle.setAttribute('aria-pressed', open ? 'true' : 'false');
        }

        function open() {
            writeStored(storage, '0');
            render();
        }

        function close() {
            writeStored(storage, '1');
            render();
            // The close button just disappeared; keep keyboard users oriented.
            const toggle = options.toggleButton;
            if (toggle && typeof toggle.focus === 'function') toggle.focus();
        }

        function toggle() {
            if (isOpen()) close();
            else open();
        }

        if (options.closeButton) options.closeButton.addEventListener('click', close);
        if (options.toggleButton) options.toggleButton.addEventListener('click', toggle);
        if (doc && typeof doc.addEventListener === 'function') {
            doc.addEventListener('keydown', (event) => {
                if (event.key !== 'Escape' || event.defaultPrevented) return;
                if (!isOpen() || isEditable(event.target)) return;
                close();
                if (typeof event.preventDefault === 'function') event.preventDefault();
            });
        }

        render();
        return { open, close, toggle, isOpen, render };
    }

    return { create, hashMode, STORAGE_KEY };
});
