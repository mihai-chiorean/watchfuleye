package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestNetworkAllowlist(t *testing.T) {
	allowlist, err := newNetworkAllowlist([]string{
		"10.0.0.0/8",
		"192.0.2.77/32",
		"127.0.0.0/8",
	})
	if err != nil {
		t.Fatal(err)
	}
	handler := allowlist.Wrap(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))

	tests := []struct {
		name       string
		remoteAddr string
		want       int
	}{
		{"private range", "10.1.2.3:1234", http.StatusNoContent},
		{"single host", "192.0.2.77:4321", http.StatusNoContent},
		{"loopback", "127.0.0.1:9876", http.StatusNoContent},
		{"untrusted address", "192.0.2.50:9999", http.StatusForbidden},
		{"malformed", "not-an-address", http.StatusForbidden},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, "http://proxy/", nil)
			req.RemoteAddr = test.remoteAddr
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			if rec.Code != test.want {
				t.Fatalf("status = %d, want %d", rec.Code, test.want)
			}
		})
	}
}

func TestNetworkAllowlistRejectsInvalidCIDR(t *testing.T) {
	if _, err := newNetworkAllowlist([]string{"not-a-cidr"}); err == nil {
		t.Fatal("expected invalid CIDR to fail")
	}
}
