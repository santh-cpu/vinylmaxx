package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

type server struct {
	pool    *pgxpool.Pool
	secret  []byte
	hub     *Hub
	limiter *limiter
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("POST /api/rooms", s.handleCreateRoom)
	mux.HandleFunc("GET /api/rooms/{id}/events", s.handleEvents)
	return mux
}

func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	if err := s.pool.Ping(ctx); err != nil {
		http.Error(w, "db down", http.StatusServiceUnavailable)
		return
	}
	w.Write([]byte("ok"))
}

// Room codes avoid look-alike characters (0/O, 1/I/L).
const codeAlphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"

func newRoomCode() (string, error) {
	b := make([]byte, 5)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	for i := range b {
		b[i] = codeAlphabet[int(b[i])%len(codeAlphabet)]
	}
	return string(b), nil
}

type createRoomReq struct {
	MaxPlayers int `json:"max_players"`
	MaxRounds  int `json:"max_rounds"`
}

const maxOpenRoomsPerHost = 3

func (s *server) handleCreateRoom(w http.ResponseWriter, r *http.Request) {
	uid, err := s.userFromRequest(r)
	if err != nil {
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	if !s.limiter.allow(uid) {
		writeErr(w, http.StatusTooManyRequests, "slow down")
		return
	}

	req := createRoomReq{MaxPlayers: 4, MaxRounds: 10}
	if r.Body != nil && r.ContentLength != 0 {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<10)).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad json")
			return
		}
	}
	if req.MaxPlayers < 2 || req.MaxPlayers > 8 || req.MaxRounds < 1 || req.MaxRounds > 30 {
		writeErr(w, http.StatusBadRequest, "max_players must be 2-8, max_rounds 1-30")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()

	var open int
	if err := s.pool.QueryRow(ctx,
		`select count(*) from rooms where host_id = $1 and status <> 'finished'`, uid).Scan(&open); err != nil {
		if isBadUUID(err) {
			writeErr(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		log.Printf("count rooms: %v", err)
		writeErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	if open >= maxOpenRoomsPerHost {
		writeErr(w, http.StatusTooManyRequests, "too many open rooms")
		return
	}

	for attempt := 0; attempt < 5; attempt++ {
		code, err := newRoomCode()
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "internal error")
			return
		}
		var id string
		err = s.pool.QueryRow(ctx,
			`insert into rooms (code, host_id, max_players, max_rounds)
			 values ($1, $2, $3, $4) returning id::text`,
			code, uid, req.MaxPlayers, req.MaxRounds).Scan(&id)
		if err == nil {
			writeJSON(w, http.StatusCreated, map[string]string{"id": id, "code": code})
			return
		}
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "23505" { // code collision, try again
			continue
		}
		if errors.As(err, &pgErr) && pgErr.Code == "23503" { // host has no players row
			writeErr(w, http.StatusUnauthorized, "unknown player")
			return
		}
		log.Printf("insert room: %v", err)
		writeErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeErr(w, http.StatusServiceUnavailable, "could not allocate a room code")
}

type event struct {
	Seq       int64           `json:"seq"`
	PlayerID  string          `json:"player_id,omitempty"`
	Type      string          `json:"type"`
	Payload   json.RawMessage `json:"payload"`
	CreatedAt time.Time       `json:"created_at"`
}

func (s *server) handleEvents(w http.ResponseWriter, r *http.Request) {
	uid, err := s.userFromRequest(r)
	if err != nil {
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	room := r.PathValue("id")

	var member bool
	err = s.pool.QueryRow(r.Context(),
		`select exists (select 1 from room_players where room_id = $1 and player_id = $2)`,
		room, uid).Scan(&member)
	if err != nil {
		if isBadUUID(err) {
			writeErr(w, http.StatusNotFound, "not found")
			return
		}
		log.Printf("membership: %v", err)
		writeErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	if !member {
		writeErr(w, http.StatusForbidden, "not in room")
		return
	}

	var last int64
	if v := r.Header.Get("Last-Event-ID"); v != "" {
		last, _ = strconv.ParseInt(v, 10, 64)
	} else if v := r.URL.Query().Get("after"); v != "" {
		last, _ = strconv.ParseInt(v, 10, 64)
	}

	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Time{}) // stream indefinitely
	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-cache")
	h.Set("X-Accel-Buffering", "no") // tells nginx not to buffer this response
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, "retry: 2000\n\n")
	_ = rc.Flush()

	wake, cancel := s.hub.subscribe(room)
	defer cancel()
	heartbeat := time.NewTicker(15 * time.Second)
	defer heartbeat.Stop()

	send := func() error {
		for {
			evs, err := s.eventsAfter(r.Context(), room, last)
			if err != nil {
				return err
			}
			for _, e := range evs {
				b, _ := json.Marshal(e)
				if _, err := fmt.Fprintf(w, "id: %d\nevent: action\ndata: %s\n\n", e.Seq, b); err != nil {
					return err
				}
				last = e.Seq
			}
			if len(evs) < 200 {
				return rc.Flush()
			}
		}
	}

	if err := send(); err != nil {
		return
	}
	for {
		select {
		case <-r.Context().Done():
			return
		case <-wake:
		case <-heartbeat.C:
			// Also a safety net: catches anything a dropped LISTEN connection missed.
			if _, err := fmt.Fprint(w, ": keepalive\n\n"); err != nil {
				return
			}
		}
		if err := send(); err != nil {
			return
		}
	}
}

func (s *server) eventsAfter(ctx context.Context, room string, after int64) ([]event, error) {
	rows, err := s.pool.Query(ctx,
		`select seq, coalesce(player_id::text, ''), type, payload, created_at
		   from actions where room_id = $1 and seq > $2 order by seq limit 200`, room, after)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []event
	for rows.Next() {
		var e event
		var payload []byte
		if err := rows.Scan(&e.Seq, &e.PlayerID, &e.Type, &payload, &e.CreatedAt); err != nil {
			return nil, err
		}
		e.Payload = payload
		out = append(out, e)
	}
	return out, rows.Err()
}

func isBadUUID(err error) bool {
	var pgErr *pgconn.PgError
	return errors.As(err, &pgErr) && pgErr.Code == "22P02" // invalid_text_representation
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}
