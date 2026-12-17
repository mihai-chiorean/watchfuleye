package main

import (
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

// TestServeSnooze_ForwardsToNotifier proves the proxy forwards each snooze
// sub-path + method to the notifier upstream, preserves the query string (token
// + duration ride here), and 404s anything else — all WITHOUT dashboard auth.
func TestServeSnooze_ForwardsToNotifier(t *testing.T) {
	type upReq struct {
		method string
		path   string
		query  string
	}
	seen := make(chan upReq, 4)
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		seen <- upReq{r.Method, r.URL.Path, r.URL.RawQuery}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"snoozed":true}`))
	})

	cfg := newTestConfig(t, "", "")
	cfg.notifierSnoozeURL = upstream.URL + "/api/snooze"
	cfg.snoozeToken = "srvtok" // injected server-side
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveSnooze))
	defer proxySrv.Close()

	// The proxy strips any client token and injects cfg.snoozeToken. url.Values
	// encodes keys alphabetically, so duration precedes token.
	cases := []struct {
		name       string
		method     string
		path       string
		wantStatus int
		wantPath   string // upstream path expected ("" ⇒ no upstream hit)
		wantQuery  string
	}{
		{"arm keeps duration, injects token, drops client token", http.MethodPost, "/api/snooze?duration=2h&token=abc", http.StatusOK, "/api/snooze", "duration=2h&token=srvtok"},
		{"state GET injects token", http.MethodGet, "/api/snooze", http.StatusOK, "/api/snooze", "token=srvtok"},
		{"clear injects token, drops client token", http.MethodPost, "/api/snooze/clear?token=abc", http.StatusOK, "/api/snooze/clear", "token=srvtok"},
		{"GET on clear rejected", http.MethodGet, "/api/snooze/clear", http.StatusNotFound, "", ""},
		{"PUT on snooze rejected", http.MethodPut, "/api/snooze", http.StatusNotFound, "", ""},
		{"unknown subpath rejected", http.MethodPost, "/api/snooze/bogus", http.StatusNotFound, "", ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req, _ := http.NewRequest(tc.method, proxySrv.URL+tc.path, nil)
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			io.Copy(io.Discard, resp.Body) //nolint:errcheck
			resp.Body.Close()
			if resp.StatusCode != tc.wantStatus {
				t.Fatalf("status = %d, want %d", resp.StatusCode, tc.wantStatus)
			}
			if tc.wantPath == "" {
				select {
				case got := <-seen:
					t.Fatalf("expected no upstream hit, got %+v", got)
				default:
				}
				return
			}
			select {
			case got := <-seen:
				if got.path != tc.wantPath {
					t.Fatalf("upstream path = %q, want %q", got.path, tc.wantPath)
				}
				if got.query != tc.wantQuery {
					t.Fatalf("upstream query = %q, want %q", got.query, tc.wantQuery)
				}
			default:
				t.Fatal("expected an upstream hit, got none")
			}
		})
	}
}

// mintTestTicket builds a valid signed ticket for the proxy tests, matching the
// notifier's scheme (v1.<exp>.<nonce>.<mac>).
func mintTestTicket(secret string, exp int64) string {
	payload := "v1." + strconv.FormatInt(exp, 10) + ".deadbeef"
	return payload + "." + snoozeTicketMAC(secret, payload)
}

// TestServeSnoozeAction_TicketGate: the unauthenticated ntfy-button route
// requires a valid, unexpired signed ticket (?ticket=), is arm-only, injects the
// notifier token (never the ticket), and 404s when no action secret is set.
func TestServeSnoozeAction_TicketGate(t *testing.T) {
	seen := make(chan string, 2) // upstream query
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		seen <- r.URL.RawQuery
		w.WriteHeader(http.StatusOK)
	})

	const secret = "hmacsecret"
	future := time.Now().Add(10 * time.Minute).Unix()
	past := time.Now().Add(-time.Minute).Unix()

	// 1. No action secret configured ⇒ route disabled (404), even with a ticket.
	cfgOff := newTestConfig(t, "", "")
	cfgOff.notifierSnoozeURL = upstream.URL + "/api/snooze"
	cfgOff.snoozeToken = "notiftok"
	// snoozeActionSecret deliberately empty.
	pOff := newProxy(cfgOff)
	srvOff := httptest.NewServer(http.HandlerFunc(pOff.serveSnoozeAction))
	defer srvOff.Close()
	res := mustPostBody(t, srvOff.URL+"/api/snooze/action?ticket="+mintTestTicket(secret, future))
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("disabled action route status = %d, want 404", res.StatusCode)
	}
	_ = res.Body.Close()

	cfg := newTestConfig(t, "", "")
	cfg.notifierSnoozeURL = upstream.URL + "/api/snooze"
	cfg.snoozeToken = "notiftok"
	cfg.snoozeActionSecret = secret
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveSnoozeAction))
	defer srv.Close()

	// Missing / forged / expired tickets all 403.
	for _, tc := range []struct{ name, ticket string }{
		{"missing", ""},
		{"forged mac", "v1." + strconv.FormatInt(future, 10) + ".deadbeef.badmac"},
		{"wrong secret", mintTestTicket("othersecret", future)},
		{"expired", mintTestTicket(secret, past)},
	} {
		q := ""
		if tc.ticket != "" {
			q = "?ticket=" + tc.ticket
		}
		res = mustPostBody(t, srv.URL+"/api/snooze/action"+q)
		if res.StatusCode != http.StatusForbidden {
			t.Fatalf("%s ticket status = %d, want 403", tc.name, res.StatusCode)
		}
		_ = res.Body.Close()
	}

	// Valid ticket ⇒ 200 and the notifier token (never the ticket) is injected.
	res = mustPostBody(t, srv.URL+"/api/snooze/action?ticket="+mintTestTicket(secret, future)+"&duration=3h")
	if res.StatusCode != http.StatusOK {
		t.Fatalf("valid ticket status = %d, want 200", res.StatusCode)
	}
	_ = res.Body.Close()

	select {
	case q := <-seen:
		if !strings.Contains(q, "token=notiftok") || !strings.Contains(q, "duration=3h") {
			t.Fatalf("upstream query missing injected token/duration: %q", q)
		}
		if strings.Contains(q, "ticket=") {
			t.Fatalf("upstream query leaked the ticket: %q", q)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("upstream never hit on a valid ticket")
	}

	// GET on the action route is rejected (arm-only, POST).
	res, err := http.Get(srv.URL + "/api/snooze/action?ticket=" + mintTestTicket(secret, future))
	if err != nil {
		t.Fatal(err)
	}
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("GET action status = %d, want 404 (POST-only)", res.StatusCode)
	}
	_ = res.Body.Close()
}

func mustPostBody(t *testing.T, url string) *http.Response {
	t.Helper()
	res, err := http.Post(url, "application/json", nil)
	if err != nil {
		t.Fatal(err)
	}
	return res
}

// TestServeSnooze_UpstreamErrorDoesNotLeakToken: when the notifier upstream is
// unreachable, the token injected server-side must NOT appear in the 502 body
// (net/http's url.Error embeds the full request URL). See sanitizeUpstreamErr.
func TestServeSnooze_UpstreamErrorDoesNotLeakToken(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	// Point at an unroutable port so client.Do fails with a url.Error.
	cfg.notifierSnoozeURL = "http://127.0.0.1:0/api/snooze"
	cfg.snoozeToken = "supersecret"
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveSnooze))
	defer proxySrv.Close()

	resp, err := http.Post(proxySrv.URL+"/api/snooze", "application/json", nil)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", resp.StatusCode)
	}
	if strings.Contains(string(body), "supersecret") {
		t.Fatalf("502 body leaked the token: %q", string(body))
	}
}

func TestSanitizeUpstreamErr(t *testing.T) {
	// No query ⇒ error passes through.
	e := &net.OpError{Op: "dial", Err: errPlain("refused")}
	if got := sanitizeUpstreamErr(e, "http://h/api/snooze"); !strings.Contains(got, "refused") {
		t.Fatalf("no-query case dropped the error: %q", got)
	}
	// URL present in the error string ⇒ query redacted.
	full := "http://h/api/snooze?token=secret"
	wrapped := errPlain(`Post "` + full + `": dial tcp: refused`)
	got := sanitizeUpstreamErr(wrapped, full)
	if strings.Contains(got, "token=secret") {
		t.Fatalf("token leaked through sanitize: %q", got)
	}
	if !strings.Contains(got, "<redacted>") {
		t.Fatalf("expected a redacted marker: %q", got)
	}
	// URL not found in the error (unexpected form) ⇒ generic message, no leak.
	got = sanitizeUpstreamErr(errPlain("weird error with token=secret elsewhere"), full)
	if strings.Contains(got, "secret") {
		t.Fatalf("fail-safe path leaked: %q", got)
	}
}

type errPlain string

func (e errPlain) Error() string { return string(e) }

func TestVerifySnoozeTicket(t *testing.T) {
	const secret = "s3cr3t"
	now := time.Unix(2000, 0)
	valid := func(exp int64) string {
		p := "v1." + strconv.FormatInt(exp, 10) + ".abc123"
		return p + "." + snoozeTicketMAC(secret, p)
	}
	cases := []struct {
		name   string
		secret string
		ticket string
		ok     bool
	}{
		{"valid unexpired", secret, valid(now.Unix() + 60), true},
		{"expired", secret, valid(now.Unix() - 1), false},
		{"empty secret", "", valid(now.Unix() + 60), false},
		{"empty ticket", secret, "", false},
		{"wrong secret", secret, func() string { p := "v1.9999999999.abc"; return p + "." + snoozeTicketMAC("other", p) }(), false},
		{"tampered exp", secret, func() string {
			// Sign for one exp, then swap the exp field ⇒ MAC no longer matches.
			p := "v1." + strconv.FormatInt(now.Unix()+60, 10) + ".abc"
			mac := snoozeTicketMAC(secret, p)
			return "v1.9999999999.abc." + mac
		}(), false},
		{"missing mac", secret, "v1.9999999999.abc", false},
		{"bad version", secret, func() string { p := "v2.9999999999.abc"; return p + "." + snoozeTicketMAC(secret, p) }(), false},
		{"non-numeric exp", secret, func() string { p := "v1.notanumber.abc"; return p + "." + snoozeTicketMAC(secret, p) }(), false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := verifySnoozeTicket(tc.secret, tc.ticket, now); got != tc.ok {
				t.Fatalf("verifySnoozeTicket = %v, want %v", got, tc.ok)
			}
		})
	}
}
