package main

import (
	"context"
	"log"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// Hub fans Postgres NOTIFY messages out to per-room SSE subscribers.
// log_action() in the schema emits NOTIFY room_events, '<room_id>:<seq>' on commit.
// Subscribers only get a wake-up; they read the actual rows from the actions table,
// so a missed or coalesced notification never loses data.
type Hub struct {
	mu   sync.Mutex
	subs map[string]map[chan struct{}]struct{}
}

func newHub() *Hub { return &Hub{subs: map[string]map[chan struct{}]struct{}{}} }

func (h *Hub) subscribe(room string) (<-chan struct{}, func()) {
	ch := make(chan struct{}, 1)
	h.mu.Lock()
	if h.subs[room] == nil {
		h.subs[room] = map[chan struct{}]struct{}{}
	}
	h.subs[room][ch] = struct{}{}
	h.mu.Unlock()
	return ch, func() {
		h.mu.Lock()
		delete(h.subs[room], ch)
		if len(h.subs[room]) == 0 {
			delete(h.subs, room)
		}
		h.mu.Unlock()
	}
}

func (h *Hub) wake(room string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for ch := range h.subs[room] {
		select {
		case ch <- struct{}{}:
		default: // already pending; coalesce
		}
	}
}

// listen holds one dedicated connection in LISTEN mode and reconnects with backoff.
func (h *Hub) listen(ctx context.Context, pool *pgxpool.Pool) {
	backoff := time.Second
	for ctx.Err() == nil {
		err := h.listenOnce(ctx, pool)
		if ctx.Err() != nil {
			return
		}
		log.Printf("listen: %v (retrying in %s)", err, backoff)
		select {
		case <-time.After(backoff):
		case <-ctx.Done():
			return
		}
		if backoff < 30*time.Second {
			backoff *= 2
		}
	}
}

func (h *Hub) listenOnce(ctx context.Context, pool *pgxpool.Pool) error {
	conn, err := pool.Acquire(ctx)
	if err != nil {
		return err
	}
	defer conn.Release()
	if _, err := conn.Exec(ctx, "LISTEN room_events"); err != nil {
		return err
	}
	log.Print("listening for room_events")
	// After a reconnect, notifications may have been missed: wake everyone to re-read.
	h.mu.Lock()
	rooms := make([]string, 0, len(h.subs))
	for r := range h.subs {
		rooms = append(rooms, r)
	}
	h.mu.Unlock()
	for _, r := range rooms {
		h.wake(r)
	}
	for {
		n, err := conn.Conn().WaitForNotification(ctx)
		if err != nil {
			return err
		}
		room, _, _ := strings.Cut(n.Payload, ":")
		h.wake(room)
	}
}
