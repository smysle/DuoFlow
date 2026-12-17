package hg

import (
	"path/filepath"
	"testing"
	"time"
)

func TestFavoriteResumesAfterReloadAndCloudSync(t *testing.T) {
	path := filepath.Join(t.TempDir(), "history.json")
	s, err := NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	first := Series{ID: "one", Title: "长夜", AlbumID: "album"}
	second := Series{ID: "two", Title: "黎明", AlbumID: "album"}
	if _, err := s.ToggleFavorite(first); err != nil {
		t.Fatal(err)
	}
	if err := s.RecordProgress(first, Episode{ID: "last", Index: 30}, time.Minute); err != nil {
		t.Fatal(err)
	}
	if err := s.RecordProgress(second, Episode{ID: "five", Index: 5}, 17*time.Second); err != nil {
		t.Fatal(err)
	}
	s, err = NewHistoryStore(path)
	if err != nil {
		t.Fatal(err)
	}
	got := FavoriteResumes(s.Favorites(), s.Recent(), nil)[first.ID]
	if got.SeriesID != second.ID || got.EpisodeIndex != 5 || got.ResumePosition(Episode{ID: "five"}) != 17*time.Second {
		t.Fatalf("resume = %+v", got)
	}
	at := got.UpdatedAt.Add(time.Hour)
	s.MergeCloudHistory([]CloudProgress{{Series: Series{ID: "three", AlbumID: "album"}, EpisodeIndex: 2, Position: time.Second, UpdatedAt: at}})
	if err := s.Flush(); err != nil {
		t.Fatal(err)
	}
	got = FavoriteResumes(s.Favorites(), s.Recent(), nil)[first.ID]
	if got.SeriesID != "three" || got.EpisodeIndex != 2 || !got.UpdatedAt.Equal(at) {
		t.Fatalf("cloud resume = %+v", got)
	}
	if err := s.RemoveHistory("three"); err != nil {
		t.Fatal(err)
	}
	if got := FavoriteResumes(s.Favorites(), s.Recent(), nil)[first.ID]; got.SeriesID != second.ID {
		t.Fatalf("after removal = %+v", got)
	}
	if on, err := s.ToggleFavorite(first); on || err != nil || len(s.Recent()) != 2 {
		t.Fatalf("unfollow = %v, %v", on, err)
	}
}

func TestFavoriteResumesFromCloudAlbum(t *testing.T) {
	favs, err := parseCloudFavorites(map[string]any{"data": map[string]any{"video_shelf_info": []any{
		map[string]any{"series_id": "7300001", "related_album_id": "831", "video_data": map[string]any{"related_album_id": "0"}},
	}}})
	if err != nil || len(favs) != 1 {
		t.Fatalf("解析云端收藏失败 %v，条数 %d", err, len(favs))
	}
	p, ok := parseCloudProgress(map[string]any{"book_id_str": "7300002", "related_album_id": "831"})
	if !ok || p.Series.AlbumID != "831" || favs[0].Series.AlbumID != p.Series.AlbumID {
		t.Fatalf("收藏和历史未保留同一专辑 ID，分别为 %q 和 %q", favs[0].Series.AlbumID, p.Series.AlbumID)
	}
}

func TestFavoriteResumesSeasonEvidence(t *testing.T) {
	for _, tc := range []struct{ title, album, want string }{
		{"长夜第2季", "other", "one"},
		{"长夜归来第2季", "", "one"},
		{"长夜2", "", "one"},
		{"长夜", "", "one"},
		{"长夜（第二季）", "", "two"},
		{"黎明", "album", "two"},
	} {
		first := WatchEntry{SeriesID: "one", Title: "长夜", AlbumID: "album", EpisodeIndex: 30, UpdatedAt: time.Unix(10, 0)}
		second := WatchEntry{SeriesID: "two", Title: tc.title, AlbumID: tc.album, EpisodeIndex: 5, UpdatedAt: time.Unix(20, 0)}
		got := FavoriteResumes([]WatchEntry{first}, []WatchEntry{first, second}, nil)[first.SeriesID]
		if got.SeriesID != tc.want {
			t.Errorf("%+v selected %s", tc, got.SeriesID)
		}
	}
	first := WatchEntry{SeriesID: "one", Title: "长夜"}
	second := WatchEntry{SeriesID: "two", Title: "黎明", EpisodeIndex: 5}
	cached := func(id string) []Season {
		if id == "one" {
			return []Season{{SeriesID: "two"}}
		}
		return nil
	}
	if got := FavoriteResumes([]WatchEntry{first}, []WatchEntry{second}, cached)["one"]; got.SeriesID != "two" {
		t.Fatalf("cached seasons = %+v", got)
	}
}
