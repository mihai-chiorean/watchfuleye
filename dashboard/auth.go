// auth.go — shared-token authentication for the protected routes.
//
// AUTH_MODE=none: no credential is checked. config.Validate only allows this
// on a loopback bind or behind a TRUSTED_CLIENT_CIDRS source allowlist.
//
// AUTH_MODE=token: every protected route requires the DASHBOARD_TOKEN value,
// either as `Authorization: Bearer <token>` or, for GET requests and WebSocket
// upgrades only, as an `access_token` query parameter (browsers cannot set
// headers on EventSource or WebSocket). Mutating requests must use the header,
// which keeps the token out of URLs that change state.
//
// This is one shared secret for a single household, not user accounts. It is
// sent in clear text unless something in front of the dashboard adds TLS.
package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"log/slog"
	"net/http"
	"strings"
)

// authMiddleware enforces the shared token on the wrapped handler. In
// AUTH_MODE=none it is a pass-through.
type authMiddleware struct {
	enabled     bool
	digest      [sha256.Size]byte
	corsOrigins map[string]struct{}
}

// newAuthMiddleware builds the middleware from config. It assumes
// config.Validate has already passed (so token mode implies a valid token).
func newAuthMiddleware(cfg config) *authMiddleware {
	m := &authMiddleware{corsOrigins: corsOriginSet(cfg.corsOrigins)}
	if cfg.authMode == authModeToken && cfg.authToken != "" {
		m.enabled = true
		m.digest = sha256.Sum256([]byte(cfg.authToken))
	}
	return m
}

// mode is what /whoami reports.
func (m *authMiddleware) mode() string {
	if m.enabled {
		return string(authModeToken)
	}
	return string(authModeNone)
}

// valid compares in constant time. Hashing first makes the comparison length
// independent.
func (m *authMiddleware) valid(token string) bool {
	got := sha256.Sum256([]byte(token))
	return subtle.ConstantTimeCompare(got[:], m.digest[:]) == 1
}

// Wrap returns next guarded by the middleware.
func (m *authMiddleware) Wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// OPTIONS never reaches a handler. A real CORS preflight (it carries
		// Access-Control-Request-Method and no credentials) is answered here;
		// any other OPTIONS request is refused. Handlers and upstream
		// forwarders therefore never see an unauthenticated OPTIONS request.
		if r.Method == http.MethodOptions {
			if r.Header.Get("Access-Control-Request-Method") == "" {
				w.Header().Set("Allow", "GET, HEAD, POST, PUT")
				http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
				return
			}
			writeCORSHeaders(w.Header(), r.Header.Get("Origin"), m.corsOrigins)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if !m.enabled {
			next.ServeHTTP(w, r)
			return
		}

		token, ok := bearerToken(r.Header.Get("Authorization"))
		if !ok {
			// EventSource and WebSocket cannot set an Authorization header, so
			// safe requests (GET and HEAD; a WebSocket upgrade is always a GET)
			// may carry the token as ?access_token=. Mutating methods go through
			// fetch, which can set the header, and are not allowed to put the
			// token in the URL, whatever Upgrade headers they carry. The
			// upstream forwarders strip access_token before proxying (proxy.go,
			// ws.go) so it never reaches the device services.
			// isWSUpgrade is deliberately not consulted: it would admit a POST
			// or PUT that merely carries Upgrade headers.
			if r.Method == http.MethodGet || r.Method == http.MethodHead {
				if qt := r.URL.Query().Get("access_token"); qt != "" {
					token, ok = qt, true
				}
			}
		}
		if !ok {
			unauthorized(w, "missing or malformed Authorization header")
			return
		}
		if !m.valid(token) {
			slog.Warn("auth: invalid token", "path", r.URL.Path)
			unauthorized(w, "invalid token")
			return
		}
		next.ServeHTTP(w, r)
	})
}

// bearerToken extracts the token from an "Authorization: Bearer <token>" header.
func bearerToken(header string) (string, bool) {
	const prefix = "Bearer "
	if len(header) <= len(prefix) || !strings.EqualFold(header[:len(prefix)], prefix) {
		return "", false
	}
	token := strings.TrimSpace(header[len(prefix):])
	if token == "" {
		return "", false
	}
	return token, true
}

func unauthorized(w http.ResponseWriter, msg string) {
	w.Header().Set("WWW-Authenticate", `Bearer realm="dashboard"`)
	http.Error(w, msg, http.StatusUnauthorized)
}
