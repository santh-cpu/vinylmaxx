package main

import (
	"context"
	"log"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// runReaper deletes rooms with no activity for ttl. Deleting a room cascades to its
// players, wallets, shop, inventory, goals and action log.
func runReaper(ctx context.Context, pool *pgxpool.Pool, ttl, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			tag, err := pool.Exec(ctx,
				`delete from rooms where last_activity_at < now() - make_interval(secs => $1)`,
				ttl.Seconds())
			if err != nil {
				log.Printf("reaper: %v", err)
				continue
			}
			if n := tag.RowsAffected(); n > 0 {
				log.Printf("reaper: deleted %d inactive room(s)", n)
			}
		}
	}
}
