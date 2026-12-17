// Command smoke verifies the two bandwidth-sensitive remote dashboard paths:
// clip playback and MSE-over-WebSocket live video.
//
// With AUTH_MODE=token on the dashboard, set DASHBOARD_TOKEN in the
// environment; it is sent as a bearer token.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/coder/websocket"
)

const codecOffer = "avc1.640032,avc1.640028,avc1.640020,avc1.64001f,avc1.42E01F"

var noRedirectClient = &http.Client{
	CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
		return http.ErrUseLastResponse
	},
}

// authToken is the dashboard token, sent as a bearer token when set.
var authToken = os.Getenv("DASHBOARD_TOKEN")

func authHeader() http.Header {
	h := http.Header{}
	if authToken != "" {
		h.Set("Authorization", "Bearer "+authToken)
	}
	return h
}

type historyEvent struct {
	Metadata map[string]string `json:"metadata"`
}

func main() {
	var (
		baseURL  = flag.String("base-url", "http://127.0.0.1:8080", "dashboard HTTP base URL")
		timeout  = flag.Duration("timeout", 10*time.Second, "deadline for each smoke check")
		skipClip = flag.Bool("skip-clip", false, "skip clip playback and test only live MSE")
		skipMSE  = flag.Bool("skip-mse", false, "skip live MSE and test only clip playback")
	)
	flag.Parse()

	if *skipClip && *skipMSE {
		fmt.Fprintln(os.Stderr, "at least one smoke check must remain enabled")
		os.Exit(2)
	}

	ctx := context.Background()
	if !*skipClip {
		if err := checkClip(ctx, *baseURL, *timeout); err != nil {
			fmt.Fprintf(os.Stderr, "clip smoke failed: %v\n", err)
			os.Exit(1)
		}
	}
	if !*skipMSE {
		if err := checkMSE(ctx, *baseURL, *timeout); err != nil {
			fmt.Fprintf(os.Stderr, "MSE smoke failed: %v\n", err)
			os.Exit(1)
		}
	}
}

func checkClip(parent context.Context, base string, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()

	historyURL := strings.TrimRight(base, "/") + "/api/events/history?limit=200"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, historyURL, nil)
	if err != nil {
		return err
	}
	req.Header = authHeader()
	resp, err := noRedirectClient.Do(req)
	if err != nil {
		return fmt.Errorf("list event history: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("event history returned %s", resp.Status)
	}
	var events []historyEvent
	if err := json.NewDecoder(resp.Body).Decode(&events); err != nil {
		return fmt.Errorf("decode event history: %w", err)
	}

	var clipStart time.Time
	var clipEnd time.Time
	var clipDuration time.Duration
	for _, event := range events {
		start, startErr := time.Parse(time.RFC3339, event.Metadata["clip.t1"])
		end, endErr := time.Parse(time.RFC3339, event.Metadata["clip.t2"])
		if startErr == nil && endErr == nil && end.After(start) && end.After(clipEnd) {
			clipStart = start
			clipEnd = end
			clipDuration = end.Sub(start)
		}
	}
	if clipStart.IsZero() {
		return errors.New("no event with a valid clip range in the latest 200 events")
	}

	// Five seconds is enough to prove sustained media transfer without
	// downloading the full alert clip.
	if clipDuration > 5*time.Second {
		clipDuration = 5 * time.Second
	}
	q := url.Values{
		"path":     {"camera"},
		"start":    {clipStart.Format(time.RFC3339Nano)},
		"duration": {fmt.Sprintf("%.3f", clipDuration.Seconds())},
	}
	clipURL := strings.TrimRight(base, "/") + "/clips/get?" + q.Encode()
	clipCtx, clipCancel := context.WithTimeout(parent, timeout)
	defer clipCancel()
	req, err = http.NewRequestWithContext(clipCtx, http.MethodGet, clipURL, nil)
	if err != nil {
		return err
	}
	req.Header = authHeader()
	started := time.Now()
	resp, err = noRedirectClient.Do(req)
	if err != nil {
		return fmt.Errorf("fetch clip: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("fetch clip returned %s", resp.Status)
	}
	mediaType, _, err := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if err != nil || mediaType != "video/mp4" {
		return fmt.Errorf("fetch clip returned content type %q, want video/mp4", resp.Header.Get("Content-Type"))
	}
	n, err := io.Copy(io.Discard, resp.Body)
	if err != nil {
		return fmt.Errorf("read clip: %w", err)
	}
	if n < 64*1024 {
		return fmt.Errorf("clip payload too small: %d bytes", n)
	}
	fmt.Printf("clip ok: %d bytes in %s\n", n, time.Since(started).Round(time.Millisecond))
	return nil
}

func checkMSE(parent context.Context, base string, timeout time.Duration) error {
	httpURL, err := url.Parse(base)
	if err != nil {
		return err
	}
	switch httpURL.Scheme {
	case "http":
		httpURL.Scheme = "ws"
	case "https":
		httpURL.Scheme = "wss"
	default:
		return fmt.Errorf("unsupported base URL scheme %q", httpURL.Scheme)
	}
	httpURL.Path = strings.TrimRight(httpURL.Path, "/") + "/webrtc/api/ws"
	httpURL.RawQuery = "src=camera"

	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, httpURL.String(), &websocket.DialOptions{HTTPHeader: authHeader()})
	if err != nil {
		return fmt.Errorf("dial live websocket: %w", err)
	}
	defer conn.CloseNow()
	conn.SetReadLimit(4 * 1024 * 1024)

	offer, _ := json.Marshal(map[string]string{"type": "mse", "value": codecOffer})
	if err := conn.Write(ctx, websocket.MessageText, offer); err != nil {
		return fmt.Errorf("send codec offer: %w", err)
	}

	_, negotiation, err := conn.Read(ctx)
	if err != nil {
		return fmt.Errorf("read codec negotiation: %w", err)
	}
	if !strings.Contains(string(negotiation), `"type":"mse"`) {
		return fmt.Errorf("unexpected codec negotiation: %q", negotiation)
	}

	var mediaBytes int
	for mediaBytes < 64*1024 {
		messageType, payload, err := conn.Read(ctx)
		if err != nil {
			if errors.Is(err, context.DeadlineExceeded) {
				return fmt.Errorf("received only %d media bytes before timeout", mediaBytes)
			}
			return fmt.Errorf("read live media: %w", err)
		}
		if messageType == websocket.MessageBinary {
			mediaBytes += len(payload)
		}
	}
	fmt.Printf("MSE ok: %d media bytes\n", mediaBytes)
	return nil
}
