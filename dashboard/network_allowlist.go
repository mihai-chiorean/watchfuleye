package main

import (
	"fmt"
	"log/slog"
	"net"
	"net/http"
)

type networkAllowlist struct {
	networks []*net.IPNet
}

func parseTrustedNetworks(cidrs []string) ([]*net.IPNet, error) {
	networks := make([]*net.IPNet, 0, len(cidrs))
	for _, cidr := range cidrs {
		_, network, err := net.ParseCIDR(cidr)
		if err != nil {
			return nil, fmt.Errorf("invalid TRUSTED_CLIENT_CIDRS entry %q: %w", cidr, err)
		}
		networks = append(networks, network)
	}
	return networks, nil
}

func newNetworkAllowlist(cidrs []string) (*networkAllowlist, error) {
	networks, err := parseTrustedNetworks(cidrs)
	if err != nil {
		return nil, err
	}
	return &networkAllowlist{networks: networks}, nil
}

func (a *networkAllowlist) Wrap(next http.Handler) http.Handler {
	if len(a.networks) == 0 {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host, _, err := net.SplitHostPort(r.RemoteAddr)
		if err != nil {
			slog.Warn("network allowlist: malformed remote address", "remote_addr", r.RemoteAddr)
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		ip := net.ParseIP(host)
		for _, network := range a.networks {
			if ip != nil && network.Contains(ip) {
				next.ServeHTTP(w, r)
				return
			}
		}
		slog.Warn("network allowlist: rejected client", "remote_ip", host, "path", r.URL.Path)
		http.Error(w, "forbidden", http.StatusForbidden)
	})
}
