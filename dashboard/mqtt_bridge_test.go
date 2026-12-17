package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func testMQTTBridge(t *testing.T) (*mqttBridge, time.Time) {
	t.Helper()
	now := time.Unix(1_800_000_000, 0)
	cfg := config{
		mqttBridgeMode:  mqttBridgeServe,
		mqttMaxFrameAge: 2 * time.Second,
		maxSSEConsumers: 2,
	}
	b := newMQTTBridge(cfg)
	b.now = func() time.Time { return now }
	b.connected = true
	return b, now
}

func detectionPayload(now time.Time, frame int) []byte {
	return []byte(fmt.Sprintf(`{"frameNum":%d,"timestampMs":%d,"detections":[]}`, frame, now.UnixMilli()))
}

func TestMQTTBridgeExactSSEFraming(t *testing.T) {
	sseConsumerCount.Store(0)
	b, now := testMQTTBridge(t)
	b.publish(detectionPayload(now, 1)) // establish readiness before EventSource dials
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b.serveSSE(w, r, 2)
	}))
	defer srv.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, srv.URL, nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	reader := bufio.NewReader(resp.Body)
	line, _ := reader.ReadString('\n')
	if line != ": connected\n" {
		t.Fatalf("connected frame = %q", line)
	}
	_, _ = reader.ReadString('\n')
	payload := detectionPayload(now, 2)
	b.publish(payload)
	line, err = reader.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	if line != "data: "+string(payload)+"\n" {
		t.Fatalf("data frame = %q", line)
	}
}

func TestMQTTBridgePreservesDetectionFrameV2Bytes(t *testing.T) {
	sseConsumerCount.Store(0)
	b, now := testMQTTBridge(t)
	b.publish(detectionPayload(now, 1))
	stream, stop, ok := b.subscribe(2)
	if !ok {
		t.Fatal("subscriber rejected")
	}
	defer stop()

	payload := []byte(fmt.Sprintf(
		`{"schema":"swift-edge-vision.detection-frame/v2","overlayIdentityStatus":"valid","streamEpoch":"3b12f1df-5232-4804-897e-917bf397618a","sourceRtpTimestamp90k":4294967295,"frameNum":2,"timestampMs":%d,"detections":[]}`,
		now.UnixMilli(),
	))
	b.publish(payload)
	if got := <-stream; string(got) != string(payload) {
		t.Fatalf("bridged payload changed bytes:\n got %q\nwant %q", got, payload)
	}
}

func TestMQTTBridgeNewestWinsAndIndependentSubscribers(t *testing.T) {
	b, now := testMQTTBridge(t)
	b.publish(detectionPayload(now, 0))
	first, stopFirst, ok := b.subscribe(2)
	if !ok {
		t.Fatal("first subscriber rejected")
	}
	defer stopFirst()
	second, stopSecond, ok := b.subscribe(2)
	if !ok {
		t.Fatal("second subscriber rejected")
	}
	defer stopSecond()
	if _, _, ok := b.subscribe(2); ok {
		t.Fatal("subscriber limit was ignored")
	}

	for frame := 1; frame <= 6; frame++ {
		b.publish(detectionPayload(now, frame))
	}
	for _, stream := range []<-chan []byte{first, second} {
		for want := 3; want <= 6; want++ {
			var envelope struct {
				FrameNum int `json:"frameNum"`
			}
			if err := json.Unmarshal(<-stream, &envelope); err != nil {
				t.Fatal(err)
			}
			if envelope.FrameNum != want {
				t.Fatalf("frame = %d, want %d", envelope.FrameNum, want)
			}
		}
	}
	if got := b.diagnostics()["subscriber_dropped_total"].(uint64); got != 4 {
		t.Fatalf("subscriber drops = %d, want 4", got)
	}
}

func TestMQTTBridgeRejectsInvalidStaleAndFuturePayloads(t *testing.T) {
	b, now := testMQTTBridge(t)
	b.publish([]byte("not json"))
	b.publish([]byte("{\"timestampMs\":1}\n"))
	b.publish(detectionPayload(now.Add(-3*time.Second), 1))
	b.publish(detectionPayload(now.Add(3*time.Second), 2))
	d := b.diagnostics()
	if d["invalid_dropped_total"] != uint64(2) || d["stale_dropped_total"] != uint64(2) {
		t.Fatalf("diagnostics = %#v", d)
	}
	if d["ready"] != false {
		t.Fatal("invalid/stale traffic made bridge ready")
	}
}

func TestMQTTDisconnectClosesSSEGeneration(t *testing.T) {
	b, now := testMQTTBridge(t)
	b.publish(detectionPayload(now, 1))
	stream, stop, ok := b.subscribe(1)
	if !ok {
		t.Fatal("subscriber rejected")
	}
	defer stop()
	b.disconnected()
	if _, open := <-stream; open {
		t.Fatal("subscriber remained open across disconnect")
	}
	if b.diagnostics()["ready"] != false {
		t.Fatal("disconnect retained ready state")
	}
}

func TestMQTTServeReturns503UntilFreshFrame(t *testing.T) {
	sseConsumerCount.Store(0)
	b, now := testMQTTBridge(t)
	recorder := httptest.NewRecorder()
	b.serveSSE(recorder, httptest.NewRequest(http.MethodGet, "/", nil), 1)
	if recorder.Code != http.StatusServiceUnavailable || recorder.Header().Get("Retry-After") != "1" {
		t.Fatalf("response = %d headers=%v", recorder.Code, recorder.Header())
	}

	b.publish(detectionPayload(now, 1))
	b.now = func() time.Time { return now.Add(3 * time.Second) }
	recorder = httptest.NewRecorder()
	b.serveSSE(recorder, httptest.NewRequest(http.MethodGet, "/", nil), 1)
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("stale readiness response = %d", recorder.Code)
	}
}

func TestMQTTServeClosesWhenPublisherStalls(t *testing.T) {
	sseConsumerCount.Store(0)
	b, _ := testMQTTBridge(t)
	b.cfg.mqttMaxFrameAge = 25 * time.Millisecond
	b.now = time.Now
	b.publish(detectionPayload(time.Now(), 1))

	done := make(chan struct{})
	go func() {
		defer close(done)
		b.serveSSE(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil), 1)
	}()
	select {
	case <-done:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("SSE stream remained open after MQTT publisher became stale")
	}

	recorder := httptest.NewRecorder()
	b.serveSSE(recorder, httptest.NewRequest(http.MethodGet, "/", nil), 1)
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("reconnect after publisher stall = %d, want 503", recorder.Code)
	}
}

func TestDetectionsTransportDiagnosticsOff(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	recorder := httptest.NewRecorder()
	p.serveDetectionsTransport(recorder, httptest.NewRequest(http.MethodGet, "/api/detections/transport", nil))
	body, _ := io.ReadAll(recorder.Result().Body)
	if !strings.Contains(string(body), `"mode":"off"`) {
		t.Fatalf("body = %s", body)
	}
}

func TestMQTTBridgeModeValidation(t *testing.T) {
	base := config{listenAddr: "127.0.0.1", authMode: authModeNone}
	base.mqttBridgeMode = "typo"
	if err := base.Validate(); err == nil {
		t.Fatal("invalid mode accepted")
	}
	base.mqttBridgeMode = mqttBridgeShadow
	base.mqttBrokerHost = "192.0.2.28"
	base.mqttBrokerPort = 1883
	base.mqttTopic = "sev/camera/detections"
	base.mqttClientID = "test"
	base.mqttMaxFrameAge = time.Second
	base.mqttUsername = "reader"
	base.mqttPassword = "secret"
	if err := base.Validate(); err != nil {
		t.Fatalf("valid shadow config rejected: %v", err)
	}
	base.mqttUsername = ""
	if err := base.Validate(); err == nil {
		t.Fatal("password without username accepted")
	}
}

// The compose stack's broker is anonymous and reachable only inside the
// compose network, so an anonymous non-loopback broker is accepted.
func TestMQTTBridgeAcceptsAnonymousBroker(t *testing.T) {
	base := config{
		listenAddr: "127.0.0.1", authMode: authModeNone,
		mqttBridgeMode: mqttBridgeShadow, mqttBrokerPort: 1883, mqttTopic: "sev/camera/detections",
		mqttClientID: "test", mqttMaxFrameAge: time.Second,
	}
	for _, host := range []string{"127.0.0.1", "mosquitto"} {
		base.mqttBrokerHost = host
		if err := base.Validate(); err != nil {
			t.Fatalf("anonymous broker %s rejected: %v", host, err)
		}
	}
}

func TestMQTTBridgeRejectsMalformedNumericEnvironment(t *testing.T) {
	t.Setenv("MQTT_BRIDGE_MODE", "shadow")
	t.Setenv("MQTT_BROKER_HOST", "127.0.0.1")
	t.Setenv("MQTT_BROKER_PORT", "eighteen-eighty-three")
	cfg := loadConfig()
	if err := cfg.Validate(); err == nil {
		t.Fatal("malformed MQTT_BROKER_PORT accepted")
	}

	t.Setenv("MQTT_BROKER_PORT", "1883")
	t.Setenv("MQTT_MAX_FRAME_AGE_MS", "two-seconds")
	cfg = loadConfig()
	if err := cfg.Validate(); err == nil {
		t.Fatal("malformed MQTT_MAX_FRAME_AGE_MS accepted")
	}
}

func TestMQTTBridgeGenerationRejectsLateCallbacks(t *testing.T) {
	b, now := testMQTTBridge(t)
	old := b.beginGeneration()
	if !b.markConnected(old) {
		t.Fatal("old generation did not connect")
	}
	current := b.beginGeneration()
	if !b.markConnected(current) {
		t.Fatal("current generation did not connect")
	}
	b.publishGeneration(old, detectionPayload(now, 1))
	if b.diagnostics()["ready"] != false {
		t.Fatal("late callback from old generation made bridge ready")
	}
	b.publishGeneration(current, detectionPayload(now, 2))
	if b.diagnostics()["ready"] != true {
		t.Fatal("current generation did not make bridge ready")
	}
	b.endGeneration(old)
	if b.diagnostics()["connected"] != true {
		t.Fatal("old generation teardown disconnected current generation")
	}
}

func TestMQTTBridgeDiagnosticsExpiresReadiness(t *testing.T) {
	b, now := testMQTTBridge(t)
	b.publish(detectionPayload(now, 1))
	b.now = func() time.Time { return now.Add(3 * time.Second) }
	if b.diagnostics()["ready"] != false {
		t.Fatal("diagnostics reported stale bridge as ready")
	}
}
