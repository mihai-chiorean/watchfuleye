// request_guard.go — browser-facing checks for AUTH_MODE=none.
//
// Without a token, the network allowlist decides who may connect, but a
// browser on an allowed machine can still be steered by another site:
//
//   - DNS rebinding: a page on attacker.example resolves its own name to
//     127.0.0.1 and then reads the dashboard as same-origin. The Host header
//     then names the attacker's domain, so only Host values that are IP
//     literals, "localhost", or listed in ALLOWED_HOSTS are accepted.
//   - Cross-site requests: a form or fetch from another site can POST or PUT
//     (snooze, zone saves), and a cross-site WebSocket is not subject to CORS.
//     A request whose Origin is another site is refused, and every request
//     that changes state must show it is same-origin (Origin or
//     Sec-Fetch-Site).
//
// In AUTH_MODE=token the guard is off: a page from another site does not
// have the token, and the iPhone app sends neither Origin nor Sec-Fetch-Site.
package main

import (
	"net"
	"net/http"
	"net/url"
	"strings"
)

type requestGuard struct {
	enabled      bool
	allowedHosts map[string]struct{}
	corsOrigins  map[string]struct{}
}

func newRequestGuard(cfg config) *requestGuard {
	g := &requestGuard{
		enabled:      cfg.authMode == authModeNone,
		allowedHosts: map[string]struct{}{"localhost": {}},
		corsOrigins:  corsOriginSet(cfg.corsOrigins),
	}
	for _, h := range cfg.allowedHosts {
		g.allowedHosts[strings.ToLower(strings.TrimSuffix(h, "."))] = struct{}{}
	}
	return g
}

// guardExempt are routes that must work without a browser context: the
// one-tap snooze link (gated by its own signed ticket).
var guardExempt = map[string]bool{"/api/snooze/action": true}

func (g *requestGuard) Wrap(next http.Handler) http.Handler {
	if !g.enabled {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !g.hostAllowed(r.Host) {
			http.Error(w, "unknown host; add it to ALLOWED_HOSTS", http.StatusMisdirectedRequest)
			return
		}
		if guardExempt[r.URL.Path] {
			next.ServeHTTP(w, r)
			return
		}
		origin := r.Header.Get("Origin")
		if origin != "" && !g.originAllowed(origin, r.Host) {
			http.Error(w, "cross-origin request refused", http.StatusForbidden)
			return
		}
		safe := r.Method == http.MethodGet || r.Method == http.MethodHead
		if !safe && origin == "" {
			switch r.Header.Get("Sec-Fetch-Site") {
			case "same-origin", "none":
			default:
				http.Error(w, "state-changing request without a same-origin Origin", http.StatusForbidden)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (g *requestGuard) hostAllowed(hostport string) bool {
	host := hostport
	if h, _, err := net.SplitHostPort(hostport); err == nil {
		host = h
	}
	host = strings.ToLower(strings.TrimSuffix(strings.Trim(host, "[]"), "."))
	if host == "" {
		return false
	}
	if net.ParseIP(host) != nil {
		return true
	}
	_, ok := g.allowedHosts[host]
	return ok
}

func (g *requestGuard) originAllowed(origin, host string) bool {
	if _, ok := g.corsOrigins[origin]; ok {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
		return false
	}
	return strings.EqualFold(u.Host, host)
}
