package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"sync"
	"time"

	mqtt "github.com/eclipse/paho.mqtt.golang"
)

const mqttSubscriberBuffer = 4

type mqttBridge struct {
	cfg config
	now func() time.Time

	mu          sync.Mutex
	generation  uint64
	connected   bool
	ready       bool
	lastMessage time.Time
	nextID      uint64
	subscribers map[uint64]chan []byte
	received    uint64
	invalid     uint64
	stale       uint64
	dropped     uint64
}

func waitMQTTToken(ctx context.Context, token mqtt.Token, timeout time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(timeout):
		return context.DeadlineExceeded
	case <-token.Done():
		return token.Error()
	}
}

func newMQTTBridge(cfg config) *mqttBridge {
	return &mqttBridge{cfg: cfg, now: time.Now, subscribers: make(map[uint64]chan []byte)}
}

func (b *mqttBridge) run(ctx context.Context) {
	backoff := time.Second
	for ctx.Err() == nil {
		wasConnected, err := b.runSession(ctx)
		if ctx.Err() != nil {
			return
		}
		slog.Warn("detection MQTT bridge reconnecting", "err", err, "backoff", backoff)
		if wasConnected {
			backoff = time.Second
		}
		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		if !wasConnected && backoff < 30*time.Second {
			backoff *= 2
			if backoff > 30*time.Second {
				backoff = 30 * time.Second
			}
		}
	}
}

func (b *mqttBridge) runSession(ctx context.Context) (bool, error) {
	broker := fmt.Sprintf("tcp://%s:%d", b.cfg.mqttBrokerHost, b.cfg.mqttBrokerPort)
	generation := b.beginGeneration()
	defer b.endGeneration(generation)
	lost := make(chan error, 1)
	opts := mqtt.NewClientOptions().
		AddBroker(broker).
		SetClientID(b.cfg.mqttClientID).
		SetCleanSession(true).
		// Keep Paho's own connect deadline below waitMQTTToken's 10-second
		// deadline. Otherwise our retry loop can abandon an in-flight Connect
		// that later succeeds and evicts the replacement session by client ID.
		SetConnectTimeout(8 * time.Second).
		SetAutoReconnect(false).
		SetConnectRetry(false).
		SetOrderMatters(true)
	if b.cfg.mqttUsername != "" {
		opts.SetUsername(b.cfg.mqttUsername).SetPassword(b.cfg.mqttPassword)
	}
	opts.SetConnectionLostHandler(func(_ mqtt.Client, err error) {
		select {
		case lost <- err:
		default:
		}
	})

	client := mqtt.NewClient(opts)
	defer func() {
		if client.IsConnected() {
			client.Disconnect(250)
		}
	}()
	if err := waitMQTTToken(ctx, client.Connect(), 10*time.Second); err != nil {
		return false, fmt.Errorf("connect %s: %w", broker, err)
	}
	token := client.Subscribe(b.cfg.mqttTopic, 0, func(_ mqtt.Client, message mqtt.Message) {
		b.publishGeneration(generation, message.Payload())
	})
	if err := waitMQTTToken(ctx, token, 10*time.Second); err != nil {
		return false, fmt.Errorf("subscribe %s: %w", b.cfg.mqttTopic, err)
	}
	if !b.markConnected(generation) {
		return false, fmt.Errorf("connection generation superseded")
	}
	slog.Info("detection MQTT bridge subscribed", "mode", b.cfg.effectiveMQTTBridgeMode(), "topic", b.cfg.mqttTopic)
	select {
	case <-ctx.Done():
		return true, ctx.Err()
	case err := <-lost:
		if err == nil {
			return true, fmt.Errorf("connection lost")
		}
		return true, fmt.Errorf("connection lost: %w", err)
	}
}

func (b *mqttBridge) beginGeneration() uint64 {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.generation++
	b.connected = false
	b.ready = false
	return b.generation
}

func (b *mqttBridge) markConnected(generation uint64) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.generation != generation {
		return false
	}
	b.connected = true
	b.ready = false
	return true
}

func (b *mqttBridge) publish(payload []byte) {
	b.mu.Lock()
	generation := b.generation
	b.mu.Unlock()
	b.publishGeneration(generation, payload)
}

func (b *mqttBridge) publishGeneration(generation uint64, payload []byte) {
	copyPayload := append([]byte(nil), payload...)
	if !json.Valid(copyPayload) || bytes.ContainsAny(copyPayload, "\r\n") {
		b.mu.Lock()
		b.invalid++
		b.mu.Unlock()
		return
	}
	var envelope struct {
		TimestampMs int64 `json:"timestampMs"`
	}
	if json.Unmarshal(copyPayload, &envelope) != nil || envelope.TimestampMs <= 0 {
		b.mu.Lock()
		b.invalid++
		b.mu.Unlock()
		return
	}
	now := b.now()
	emitted := time.UnixMilli(envelope.TimestampMs)
	if now.Sub(emitted) > b.cfg.mqttMaxFrameAge || emitted.Sub(now) > b.cfg.mqttMaxFrameAge {
		b.mu.Lock()
		b.stale++
		b.mu.Unlock()
		return
	}

	b.mu.Lock()
	if !b.connected || b.generation != generation {
		b.mu.Unlock()
		return
	}
	b.received++
	b.ready = true
	b.lastMessage = now
	for _, ch := range b.subscribers {
		select {
		case ch <- copyPayload:
		default:
			<-ch
			ch <- copyPayload
			b.dropped++
		}
	}
	b.mu.Unlock()
}

func (b *mqttBridge) disconnected() {
	b.mu.Lock()
	generation := b.generation
	b.mu.Unlock()
	b.endGeneration(generation)
}

func (b *mqttBridge) endGeneration(generation uint64) {
	b.mu.Lock()
	if b.generation != generation {
		b.mu.Unlock()
		return
	}
	b.connected = false
	b.ready = false
	for id, ch := range b.subscribers {
		close(ch)
		delete(b.subscribers, id)
	}
	b.mu.Unlock()
}

func (b *mqttBridge) subscribe(limit int) (<-chan []byte, func(), bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.refreshReadyLocked()
	if !b.ready || len(b.subscribers) >= limit {
		return nil, nil, false
	}
	b.nextID++
	id := b.nextID
	ch := make(chan []byte, mqttSubscriberBuffer)
	b.subscribers[id] = ch
	return ch, func() {
		b.mu.Lock()
		if current, ok := b.subscribers[id]; ok {
			delete(b.subscribers, id)
			close(current)
		}
		b.mu.Unlock()
	}, true
}

func (b *mqttBridge) serveSSE(w http.ResponseWriter, r *http.Request, limit int) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !sseSlotAcquire(limit) {
		http.Error(w, "too many streaming consumers", http.StatusServiceUnavailable)
		return
	}
	defer sseSlotRelease()
	frames, unsubscribe, ok := b.subscribe(limit)
	if !ok {
		w.Header().Set("Retry-After", "1")
		http.Error(w, "MQTT detection feed not ready", http.StatusServiceUnavailable)
		return
	}
	defer unsubscribe()
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(": connected\n\n"))
	flusher.Flush()
	staleTimer := time.NewTimer(b.timeUntilStale())
	defer staleTimer.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-staleTimer.C:
			// Broker connectivity is not detector liveness. Closing a quiet
			// generation makes EventSource reconnect; the fresh-readiness gate
			// then returns 503 until a current frame arrives.
			return
		case payload, open := <-frames:
			if !open {
				return
			}
			if _, err := w.Write(append(append([]byte("data: "), payload...), '\n', '\n')); err != nil {
				return
			}
			flusher.Flush()
			if !staleTimer.Stop() {
				select {
				case <-staleTimer.C:
				default:
				}
			}
			staleTimer.Reset(b.timeUntilStale())
		}
	}
}

func (b *mqttBridge) timeUntilStale() time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	remaining := b.lastMessage.Add(b.cfg.mqttMaxFrameAge).Sub(b.now())
	if remaining <= 0 {
		return time.Nanosecond
	}
	return remaining
}

func (b *mqttBridge) diagnostics() map[string]any {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.refreshReadyLocked()
	ageMs := int64(-1)
	if !b.lastMessage.IsZero() {
		ageMs = b.now().Sub(b.lastMessage).Milliseconds()
	}
	return map[string]any{
		"mode": b.cfg.effectiveMQTTBridgeMode(), "connected": b.connected, "ready": b.ready,
		"last_message_age_ms": ageMs, "received_total": b.received,
		"invalid_dropped_total": b.invalid, "stale_dropped_total": b.stale,
		"subscriber_dropped_total": b.dropped, "subscribers": len(b.subscribers),
	}
}

func (b *mqttBridge) refreshReadyLocked() {
	if b.ready && b.now().Sub(b.lastMessage) > b.cfg.mqttMaxFrameAge {
		b.ready = false
	}
}
