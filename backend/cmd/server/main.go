// Vinyl Crate backend. Deliberately small: the game rules live in Postgres.
// This service does three things: creates rooms, streams room events over SSE
// (Postgres LISTEN/NOTIFY fan-out), and reaps inactive rooms.
package main

import (
	"context"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type config struct {
	databaseURL    string
	jwtSecret      []byte
	listenAddr     string
	roomTTL        time.Duration
	reaperInterval time.Duration
}

func loadConfig() (config, error) {
	c := config{
		databaseURL:    os.Getenv("DATABASE_URL"),
		jwtSecret:      []byte(os.Getenv("JWT_SECRET")),
		listenAddr:     envOr("LISTEN_ADDR", ":8080"),
		roomTTL:        envDuration("ROOM_TTL", 2*time.Hour),
		reaperInterval: envDuration("REAPER_INTERVAL", 5*time.Minute),
	}
	if c.databaseURL == "" {
		return c, errors.New("DATABASE_URL is required")
	}
	if len(c.jwtSecret) < 32 {
		return c, errors.New("JWT_SECRET must be at least 32 bytes")
	}
	return c, nil
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func envDuration(k string, d time.Duration) time.Duration {
	v := os.Getenv(k)
	if v == "" {
		return d
	}
	if dur, err := time.ParseDuration(v); err == nil {
		return dur
	}
	if secs, err := strconv.Atoi(v); err == nil {
		return time.Duration(secs) * time.Second
	}
	log.Printf("ignoring invalid %s=%q, using %s", k, v, d)
	return d
}

func main() {
	cfg, err := loadConfig()
	if err != nil {
		log.Fatal(err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	pool, err := pgxpool.New(ctx, cfg.databaseURL)
	if err != nil {
		log.Fatalf("db pool: %v", err)
	}
	defer pool.Close()

	hub := newHub()
	go hub.listen(ctx, pool)
	go runReaper(ctx, pool, cfg.roomTTL, cfg.reaperInterval)

	s := &server{pool: pool, secret: cfg.jwtSecret, hub: hub, limiter: newLimiter(5, time.Minute)}
	srv := &http.Server{
		Addr:              cfg.listenAddr,
		Handler:           s.routes(),
		ReadHeaderTimeout: 5 * time.Second,
		// No WriteTimeout: SSE responses are long-lived. Handlers set their own deadlines.
	}

	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()

	log.Printf("listening on %s (room TTL %s)", cfg.listenAddr, cfg.roomTTL)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}
