// dashboard: the web dashboard and its backend (a backend-for-frontend).
//
// It serves the static dashboard from STATIC_ROOT and puts the stack's
// services behind one origin: the detector, the go2rtc relay (live video
// only), the notifier (events, history, snooze, zone acknowledgements), and the
// recorder's clip playback. It also serves the JSON API the iPhone app uses.
// README.md lists the environment variables.
//
// Fail-closed rule: binding any non-loopback LISTEN_ADDR requires either
// AUTH_MODE=token or a TRUSTED_CLIENT_CIDRS source allowlist.
package main

import (
	"context"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"
)

func main() {
	// Structured logger — level from LOG_LEVEL env (default info).
	logLevel := slog.LevelInfo
	if v := os.Getenv("LOG_LEVEL"); v != "" {
		var l slog.Level
		if err := l.UnmarshalText([]byte(v)); err == nil {
			logLevel = l
		}
	}
	logger := slog.New(slog.NewJSONHandler(os.Stderr, &slog.HandlerOptions{Level: logLevel}))
	slog.SetDefault(logger)

	cfg := loadConfig()

	// Fail-closed bind discipline. A misconfiguration here is a startup crash,
	// never a silent downgrade.
	if err := cfg.Validate(); err != nil {
		slog.Error("refusing to start: fail-closed bind check", "err", err)
		os.Exit(1)
	}
	if cfg.authMode == authModeNone && !isLoopbackHost(cfg.listenAddr) {
		slog.Warn("AUTH_MODE=none on a non-loopback address: any client in TRUSTED_CLIENT_CIDRS can view the camera and change settings",
			"listen_addr", cfg.listenAddr, "trusted_client_cidrs", cfg.trustedClientCIDRs)
	}
	networkMW, err := newNetworkAllowlist(cfg.trustedClientCIDRs)
	if err != nil {
		slog.Error("refusing to start: invalid network allowlist", "err", err)
		os.Exit(1)
	}

	slog.Info(
		"dashboard starting",
		"port", cfg.port,
		"listen_addr", cfg.listenAddr,
		"auth_mode", cfg.authMode,
		"detector", cfg.detectorBase,
		"go2rtc", cfg.webrtcBase,
		"recorder", cfg.clipPlaybackBase,
		"static_root", cfg.staticRoot,
		"zone_spec_path", cfg.zoneSpecPath,
		"notifier_events_url", cfg.notifierEventsURL,
		"mqtt_bridge_mode", cfg.effectiveMQTTBridgeMode(),
		"cors_origins", len(cfg.corsOrigins),
		"trusted_client_cidrs", len(cfg.trustedClientCIDRs),
		"go2rtc_api_auth", cfg.go2rtcAPIUsername != "",
	)

	appCtx, appCancel := context.WithCancel(context.Background())
	defer appCancel()
	mw := newAuthMiddleware(cfg)
	mux := buildMuxWithContext(appCtx, cfg, mw)

	srv := &http.Server{
		Addr:         net.JoinHostPort(cfg.listenAddr, strconv.Itoa(cfg.port)),
		Handler:      networkMW.Wrap(accessLogMiddleware(accessLogMode(os.Getenv("ACCESS_LOG")), newRequestGuard(cfg).Wrap(recoverMiddleware(mux)))),
		ReadTimeout:  30 * time.Second,
		WriteTimeout: 0, // streaming; per-handler deadline via context
		IdleTimeout:  120 * time.Second,
	}

	// Graceful shutdown on SIGTERM / SIGINT.
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		sig := <-sigCh
		slog.Info("received signal, shutting down", "signal", sig)
		appCancel()
		shutCtx, shutCancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer shutCancel()
		if err := srv.Shutdown(shutCtx); err != nil {
			slog.Error("shutdown error", "err", err)
		}
	}()

	slog.Info("listening", "addr", srv.Addr)
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		slog.Error("listen error", "err", err)
		os.Exit(1)
	}
}
