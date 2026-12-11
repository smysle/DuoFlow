package hg

import (
	"path/filepath"
	"testing"
	"time"
)

func TestHistoryStoreMergeCloudHistoryProgressAwareAndPersisted(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "hongguo-history.json")
	store, err := NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Flush() })
	base := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	store.now = func() time.Time { return base }

	// Local series "ahead" is at ep 30 @ 40s at base.
	if err := store.RecordProgress(
		Series{ID: "ahead", Title: "本地领先剧", EpisodeCount: 80},
		Episode{ID: "ep-30", Index: 30, Duration: 90 * time.Second},
		40*time.Second,
	); err != nil {
		t.Fatal(err)
	}
	// Local series "removed" was explicitly removed at base.
	if err := store.RecordProgress(
		Series{ID: "removed", Title: "已删除剧", EpisodeCount: 50},
		Episode{ID: "rem-1", Index: 1},
		15*time.Second,
	); err != nil {
		t.Fatal(err)
	}
	if err := store.RemoveHistory("removed"); err != nil {
		t.Fatal(err)
	}

	changed := store.MergeCloudHistory([]CloudProgress{
		// 1. Missing locally -> adopts ep 30 @ 55s from cloud.
		{
			Series:       Series{ID: "remote-only", Title: "手机看到30集", EpisodeCount: 80},
			EpisodeID:    "r-30",
			EpisodeIndex: 30,
			Position:     55 * time.Second,
			Duration:     90 * time.Second,
			UpdatedAt:    base.Add(-10 * time.Minute),
			EpisodeCount: 80,
		},
		// 2. Lower episode with slightly newer timestamp (30s < 2m grace) -> must NOT regress ep 30 back to ep 5.
		{
			Series:       Series{ID: "ahead", Title: "本地领先剧", EpisodeCount: 80},
			EpisodeID:    "ep-5",
			EpisodeIndex: 5,
			Position:     10 * time.Second,
			UpdatedAt:    base.Add(30 * time.Second),
			EpisodeCount: 80,
		},
		// 3. Removed locally with older cloud timestamp -> stays hidden (#348).
		{
			Series:       Series{ID: "removed", Title: "已删除剧", EpisodeCount: 50},
			EpisodeID:    "rem-2",
			EpisodeIndex: 2,
			Position:     20 * time.Second,
			UpdatedAt:    base.Add(-time.Minute),
		},
	})
	if changed != 1 {
		t.Fatalf("MergeCloudHistory changed = %d, want 1", changed)
	}
	if err := store.Flush(); err != nil {
		t.Fatal(err)
	}

	// Reopen from disk to prove cloud-synced record persisted.
	reopened, err := NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	gotRemote, ok := reopened.Get("remote-only")
	if !ok || gotRemote.EpisodeIndex != 30 || gotRemote.EpisodeID != "r-30" || gotRemote.Position != 55*time.Second {
		t.Fatalf("reopened remote-only = %+v, ok=%v", gotRemote, ok)
	}
	gotAhead, ok := reopened.Get("ahead")
	if !ok || gotAhead.EpisodeIndex != 30 || gotAhead.Position != 40*time.Second {
		t.Fatalf("ahead was regressed by stale lower-progress cloud entry: %+v", gotAhead)
	}
	if _, ok := reopened.Get("removed"); ok {
		t.Fatal("removed series reappeared from older cloud record")
	}

	// Genuine newer user rewatch on another device (>= 2m newer) DOES apply.
	if n := reopened.MergeCloudHistory([]CloudProgress{{
		Series:       Series{ID: "ahead", Title: "本地领先剧", EpisodeCount: 80},
		EpisodeID:    "ep-1",
		EpisodeIndex: 1,
		Position:     12 * time.Second,
		UpdatedAt:    base.Add(5 * time.Minute),
	}}); n != 1 {
		t.Fatalf("genuine newer rewatch changed = %d, want 1", n)
	}
	if err := reopened.Flush(); err != nil {
		t.Fatal(err)
	}
	gotAhead, _ = reopened.Get("ahead")
	if gotAhead.EpisodeIndex != 1 || gotAhead.Position != 12*time.Second {
		t.Fatalf("genuine newer rewatch not applied: %+v", gotAhead)
	}
}

func TestHistoryStoreToggleFavoriteDoesNotBlockCloudProgressAndZeroCloudTimeAdvances(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "hongguo-history.json")
	store, err := NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Flush() })
	base := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	now := base
	store.now = func() time.Time { return now }

	s4 := Series{ID: "7703120312447028248", Title: "天道余途：苍途问道4", EpisodeCount: 999}
	if err := store.RecordProgress(s4, Episode{ID: "ep-281", Index: 281, Duration: 90 * time.Second}, 37*time.Second); err != nil {
		t.Fatal(err)
	}

	// Toggling favorite hours later must not overwrite the watch timestamp and
	// block cloud progress watched in between.
	now = base.Add(2 * time.Hour)
	fav, err := store.ToggleFavorite(s4)
	if err != nil || !fav {
		t.Fatalf("ToggleFavorite(s4) = (%v, %v), want (true, nil)", fav, err)
	}
	local, _ := store.Get(s4.ID)
	if !local.UpdatedAt.Equal(base) {
		t.Fatalf("ToggleFavorite overwrote watch UpdatedAt: got %v, want %v", local.UpdatedAt, base)
	}

	// Unwatched favorites still receive a current timestamp.
	unwatched := Series{ID: "7703120312447028250", Title: "未看追剧", EpisodeCount: 80}
	if _, err := store.ToggleFavorite(unwatched); err != nil {
		t.Fatal(err)
	}
	if got, ok := store.Get(unwatched.ID); !ok || !got.UpdatedAt.Equal(now) {
		t.Fatalf("unwatched favorite UpdatedAt = %v (ok=%v), want %v", got.UpdatedAt, ok, now)
	}

	// Cloud ep 319 watched at base+1h (< toggle time base+2h) must now win.
	if n := store.MergeCloudHistory([]CloudProgress{{
		Series:       s4,
		EpisodeID:    "ep-319",
		EpisodeIndex: 319,
		Position:     15 * time.Second,
		UpdatedAt:    base.Add(time.Hour),
		EpisodeCount: 999,
	}}); n != 1 {
		t.Fatalf("MergeCloudHistory(ep 319) changed = %d, want 1", n)
	}
	got, _ := store.Get(s4.ID)
	if !got.Favorited || got.EpisodeIndex != 319 || got.Position != 15*time.Second {
		t.Fatalf("after cloud ep 319 merge = %+v", got)
	}

	// Cloud record without timestamp advances further-ahead ep 325 without
	// clearing UpdatedAt, and never regresses backward to ep 200.
	if n := store.MergeCloudHistory([]CloudProgress{{
		Series:       s4,
		EpisodeID:    "ep-200",
		EpisodeIndex: 200,
		Position:     50 * time.Second,
		EpisodeCount: 999,
	}}); n != 0 {
		t.Fatalf("zero-timestamp lower cloud ep regressed local: changed=%d", n)
	}
	if n := store.MergeCloudHistory([]CloudProgress{{
		Series:       s4,
		EpisodeID:    "ep-325",
		EpisodeIndex: 325,
		Position:     22 * time.Second,
		EpisodeCount: 999,
	}}); n != 1 {
		t.Fatalf("zero-timestamp higher cloud ep did not advance: changed=%d", n)
	}
	got, _ = store.Get(s4.ID)
	if got.EpisodeIndex != 325 || got.Position != 22*time.Second || !got.UpdatedAt.Equal(base.Add(time.Hour)) {
		t.Fatalf("after zero-timestamp ep 325 merge = %+v", got)
	}
}
