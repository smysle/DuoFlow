package hg

import (
	"fmt"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

func TestHistoryStoreClearHistorySingleFlushPreservesFavorites(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "hongguo-history.json")
	store, err := NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Flush() })

	base := time.Date(2026, 12, 11, 12, 0, 0, 0, time.UTC)
	now := base
	store.now = func() time.Time { return now }

	var writes atomic.Int32
	origWrite := store.writeFn
	store.writeFn = func(p string, data []byte) error {
		writes.Add(1)
		return origWrite(p, data)
	}

	// Seed 10 non-favorite watched entries, 2 favorited+watched entries, and 1 unwatched favorite.
	for i := 1; i <= 10; i++ {
		id := fmt.Sprintf("hist-%d", i)
		if err := store.RecordProgress(
			Series{ID: id, Title: "历史剧" + id, EpisodeCount: 20},
			Episode{ID: id + "-ep1", Index: 1, Duration: 90 * time.Second},
			30*time.Second,
		); err != nil {
			t.Fatal(err)
		}
	}
	for _, id := range []string{"fav-watched-1", "fav-watched-2"} {
		s := Series{ID: id, Title: "追剧看过" + id, EpisodeCount: 50}
		if err := store.RecordProgress(s, Episode{ID: id + "-ep5", Index: 5, Duration: 80 * time.Second}, 45*time.Second); err != nil {
			t.Fatal(err)
		}
		if _, err := store.ToggleFavorite(s); err != nil {
			t.Fatal(err)
		}
	}
	unwatchedFav := Series{ID: "fav-unwatched", Title: "仅追剧未看", EpisodeCount: 30}
	if _, err := store.ToggleFavorite(unwatchedFav); err != nil {
		t.Fatal(err)
	}

	// Advance clock and batch-clear history.
	now = base.Add(time.Hour)
	writes.Store(0)
	if err := store.ClearHistory(); err != nil {
		t.Fatalf("ClearHistory() error = %v", err)
	}
	if got := writes.Load(); got != 1 {
		t.Fatalf("ClearHistory disk writes = %d, want 1", got)
	}

	// Verify in-memory state.
	if rec := store.Recent(); len(rec) != 0 {
		t.Fatalf("Recent() after ClearHistory = %+v, want empty", rec)
	}
	if favs := store.Favorites(); len(favs) != 3 {
		t.Fatalf("Favorites() len = %d, want 3: %+v", len(favs), favs)
	}
	for i := 1; i <= 10; i++ {
		id := fmt.Sprintf("hist-%d", i)
		if _, ok := store.Get(id); ok {
			t.Fatalf("non-favorite %s still present after ClearHistory", id)
		}
		if gone, ok := store.HiddenAt(id); !ok || !gone.Equal(now) {
			t.Fatalf("HiddenAt(%s) = (%v, %v), want (%v, true)", id, gone, ok, now)
		}
	}
	for _, id := range []string{"fav-watched-1", "fav-watched-2"} {
		e, ok := store.Get(id)
		if !ok || !e.Favorited || e.EpisodeID != "" || e.EpisodeIndex != 0 || e.Position != 0 || e.Finished || len(e.Positions) != 0 {
			t.Fatalf("favorited cleared entry %s = %+v (ok=%v)", id, e, ok)
		}
		if gone, ok := store.HiddenAt(id); !ok || !gone.Equal(now) {
			t.Fatalf("HiddenAt(%s) = (%v, %v), want (%v, true)", id, gone, ok, now)
		}
	}
	if !store.IsFavorited("fav-unwatched") {
		t.Fatal("unwatched favorite lost after ClearHistory")
	}
	if _, ok := store.HiddenAt("fav-unwatched"); ok {
		t.Fatal("unwatched favorite unexpectedly stamped with HiddenAt")
	}

	// Calling ClearHistory again when no watch history remains is a no-op with 0 writes.
	if err := store.ClearHistory(); err != nil {
		t.Fatalf("second ClearHistory() error = %v", err)
	}
	if got := writes.Load(); got != 1 {
		t.Fatalf("second ClearHistory disk writes = %d, want still 1", got)
	}

	// Verify persisted JSON on disk matches after reload.
	reloaded, err := NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if rec := reloaded.Recent(); len(rec) != 0 {
		t.Fatalf("reloaded Recent() = %+v, want empty", rec)
	}
	if favs := reloaded.Favorites(); len(favs) != 3 {
		t.Fatalf("reloaded Favorites() len = %d, want 3", len(favs))
	}
	if gone, ok := reloaded.HiddenAt("hist-1"); !ok || !gone.Equal(now) {
		t.Fatalf("reloaded HiddenAt(hist-1) = (%v, %v), want (%v, true)", gone, ok, now)
	}
	if gone, ok := reloaded.HiddenAt("fav-watched-1"); !ok || !gone.Equal(now) {
		t.Fatalf("reloaded HiddenAt(fav-watched-1) = (%v, %v), want (%v, true)", gone, ok, now)
	}
}
