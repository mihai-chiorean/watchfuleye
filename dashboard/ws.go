// ws.go — WebSocket tunneling via http.Hijacker.
//
// We do NOT parse WebSocket frames. We only need to:
//  1. Detect a WS upgrade request.
//  2. Forward the upgrade handshake to the upstream.
//  3. Byte-splice both TCP connections bidirectionally.
//
// No third-party WebSocket library is required. The Hijacker pattern
// gives us the raw net.Conn so we can io.Copy in both directions.
package main

import (
	"bufio"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// isWSUpgrade returns true if the request is a WebSocket upgrade.
func isWSUpgrade(r *http.Request) bool {
	return strings.EqualFold(r.Header.Get("Upgrade"), "websocket") &&
		strings.Contains(strings.ToLower(r.Header.Get("Connection")), "upgrade")
}

// tunnelWebSocket upgrades the client connection, connects to the upstream,
// replays the HTTP handshake, and splices both connections until either closes.
//
// upPath is the upstream request target (path plus query), already rewritten
// and filtered by the caller. The viewer's Authorization and Cookie headers are
// never forwarded; upAuth, when non-empty, is sent as the upstream
// Authorization instead (go2rtc's API credentials). upAuth must never appear in
// a log line or an error returned to the client.
func tunnelWebSocket(w http.ResponseWriter, r *http.Request, upHost string, upPort int, upPath, upAuth string) {
	// The handshake is written to the upstream by hand, so nothing that
	// reaches the request line or a header line may carry a control
	// character (CR/LF would inject headers or a second request).
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if hasControlChar(upPath) || strings.ContainsAny(upPath, " ") {
		http.Error(w, "bad request target", http.StatusBadRequest)
		return
	}
	for key, vals := range r.Header {
		for _, v := range vals {
			if hasControlChar(key) || hasControlChar(v) {
				http.Error(w, "bad header", http.StatusBadRequest)
				return
			}
		}
	}
	upAddr := net.JoinHostPort(upHost, strconv.Itoa(upPort))
	upConn, err := net.DialTimeout("tcp", upAddr, 10*time.Second)
	if err != nil {
		slog.Warn("ws tunnel: cannot connect to upstream", "addr", upAddr, "err", err)
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	// If anything goes wrong before we start splicing, close the upstream conn.
	upConnClosed := false
	defer func() {
		if !upConnClosed {
			upConn.Close()
		}
	}()

	// Build the WS handshake request to forward.
	var sb strings.Builder
	fmt.Fprintf(&sb, "GET %s HTTP/1.1\r\n", upPath)
	fmt.Fprintf(&sb, "Host: %s\r\n", upAddr) //nolint:govet
	fmt.Fprintf(&sb, "Connection: Upgrade\r\n")
	fmt.Fprintf(&sb, "Upgrade: websocket\r\n")
	if upAuth != "" {
		fmt.Fprintf(&sb, "Authorization: %s\r\n", upAuth)
	}
	// Forward all other WS handshake headers (Sec-WebSocket-Key, Version, Protocol, …).
	skip := map[string]bool{"host": true, "connection": true, "upgrade": true, "authorization": true, "cookie": true}
	for key, vals := range r.Header {
		if skip[strings.ToLower(key)] {
			continue
		}
		for _, v := range vals {
			fmt.Fprintf(&sb, "%s: %s\r\n", key, v)
		}
	}
	sb.WriteString("\r\n")

	if _, err := io.WriteString(upConn, sb.String()); err != nil {
		slog.Warn("ws tunnel: send handshake failed", "err", err)
		http.Error(w, "upstream handshake write error", http.StatusBadGateway)
		return
	}

	// Read upstream response headers until we see the blank line. A silent
	// upstream must not hold the request forever.
	_ = upConn.SetReadDeadline(time.Now().Add(10 * time.Second))
	upReader := bufio.NewReader(upConn)
	statusLine, err := upReader.ReadString('\n')
	if err != nil {
		slog.Warn("ws tunnel: upstream did not respond", "err", err)
		http.Error(w, "upstream did not respond", http.StatusBadGateway)
		return
	}
	// Expect "HTTP/1.1 101 ..."
	if !strings.Contains(statusLine, "101") {
		slog.Warn("ws tunnel: upstream rejected upgrade", "status", strings.TrimSpace(statusLine))
		http.Error(w, "upstream rejected WebSocket upgrade", http.StatusBadGateway)
		return
	}
	// Collect remaining response headers.
	var respHeaders strings.Builder
	respHeaders.WriteString(statusLine)
	for {
		line, err := upReader.ReadString('\n')
		if err != nil {
			http.Error(w, "upstream header read error", http.StatusBadGateway)
			return
		}
		respHeaders.WriteString(line)
		if line == "\r\n" || line == "\n" {
			break
		}
	}

	_ = upConn.SetReadDeadline(time.Time{})

	// Hijack the client connection so we can write raw bytes.
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "server does not support hijacking", http.StatusInternalServerError)
		return
	}
	clientConn, _, err := hijacker.Hijack()
	if err != nil {
		slog.Error("ws tunnel: hijack failed", "err", err)
		return
	}

	// Forward the 101 response to the client.
	if _, err := io.WriteString(clientConn, respHeaders.String()); err != nil {
		clientConn.Close()
		return
	}

	// Drain anything already buffered from the upstream (WS frames that arrived
	// before we finished reading headers).
	buffered := upReader.Buffered()
	if buffered > 0 {
		peeked, _ := upReader.Peek(buffered)
		if _, err := clientConn.Write(peeked); err != nil {
			clientConn.Close()
			return
		}
	}

	// Splice both connections bidirectionally.
	upConnClosed = true // splice owns the lifecycle now
	go func() {
		defer clientConn.Close()
		defer upConn.Close()
		done := make(chan struct{}, 2)
		go func() {
			io.Copy(upConn, clientConn) //nolint:errcheck
			done <- struct{}{}
		}()
		go func() {
			io.Copy(clientConn, upConn) //nolint:errcheck
			done <- struct{}{}
		}()
		// Return when either direction closes.
		<-done
	}()
}

// hasControlChar reports whether s contains an ASCII control character
// (including CR, LF and NUL) or DEL.
func hasControlChar(s string) bool {
	for i := 0; i < len(s); i++ {
		if c := s[i]; c < 0x20 || c == 0x7f {
			return true
		}
	}
	return false
}
