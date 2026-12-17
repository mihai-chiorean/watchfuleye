// native_live.go — the iPhone app's native WebRTC routes.
//
// Native live video goes through a TURN relay, whose credentials and relay
// policy come from GET /api/v1/live/turn-credentials. This build ships no
// TURN server, so both routes answer a typed 503 (native_live_unavailable,
// Cache-Control: no-store) and the bootstrap reports native_live as
// "disabled". The browser dashboard's live view (MSE over /webrtc/api/ws) does
// not use these routes.
package main

import "net/http"

func serveNativeLiveUnavailable(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	writeMobileError(w, http.StatusServiceUnavailable, "native_live_unavailable", false,
		"native live video needs a TURN relay, which this backend does not provide")
}
