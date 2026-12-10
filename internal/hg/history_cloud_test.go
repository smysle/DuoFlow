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
