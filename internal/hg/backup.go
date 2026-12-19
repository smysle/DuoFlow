package hg

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"time"
)

// BackupKind marks a MyHongguo 追剧 backup file (#1110). The desktop and the
// phones write and read the same file, so a signed-out user can carry 追剧
// and watch progress between devices by hand.
const BackupKind = "mydouyin-hongguo-history"

const (
	backupVersion  = 1
	MaxBackupBytes = 4 << 20
)

// ErrBadBackup is a file ImportBackup cannot read as a 追剧 backup.
var ErrBadBackup = errors.New("不是红果追剧备份")

type backupFile[T any] struct {
	Kind       string    `json:"kind"`
	Version    int       `json:"version"`
	ExportedAt time.Time `json:"exportedAt"`
	Entries    T         `json:"entries"`
}

// BackupResult counts what ImportBackup did with a backup's series.
type BackupResult struct {
	Added   int `json:"added"`
	Updated int `json:"updated"`
	Skipped int `json:"skipped"`
}

// ExportBackup is every followed or watched series here, newest first.
func (s *HistoryStore) ExportBackup() ([]byte, error) {
	s.mu.RLock()
	entries := make([]WatchEntry, 0, len(s.entries))
	for _, e := range s.entries {
		entries = append(entries, cloneWatchEntry(e))
	}
	s.mu.RUnlock()
	sortEntriesNewestFirst(entries)
	file := backupFile[[]WatchEntry]{Kind: BackupKind, Version: backupVersion, ExportedAt: s.now(), Entries: entries}
	data, err := json.Marshal(file)
	if len(data) > MaxBackupBytes {
		return nil, errors.New("追剧备份超过 4 MiB")
	}
	return data, err
}

func parseBackup(data []byte) ([]WatchEntry, int, error) {
	if len(data) > MaxBackupBytes {
		return nil, 0, fmt.Errorf("%w：文件太大", ErrBadBackup)
	}
	var f backupFile[json.RawMessage]
	if err := json.Unmarshal(data, &f); err != nil {
		return nil, 0, fmt.Errorf("%w：%v", ErrBadBackup, err)
	}
	if f.Kind != BackupKind || len(f.Entries) == 0 || f.Entries[0] != '[' {
		return nil, 0, ErrBadBackup
	}
	if f.Version > backupVersion {
		return nil, 0, fmt.Errorf("%w：它来自更新的版本，请先升级", ErrBadBackup)
	}

	// 逐项读取，避免大量空占位被展开为完整的剧集记录。全部解析成功后再写入。
	dec := json.NewDecoder(bytes.NewReader(f.Entries))
	if _, err := dec.Token(); err != nil {
		return nil, 0, ErrBadBackup
	}
	var entries []WatchEntry
	var entry WatchEntry
	skipped := 0
	for dec.More() {
		entry = WatchEntry{}
		if err := dec.Decode(&entry); err != nil {
			return nil, 0, fmt.Errorf("%w：%v", ErrBadBackup, err)
		}
		if entry.SeriesID == "" {
			skipped++
			continue
		}
		entries = append(entries, entry)
	}
	return entries, skipped, nil
}

// ImportBackup merges a backup into the store. 追剧 adds up and progress only
// moves forward (#1026): a series keeps whichever device got further, unless
// it was rewound here after the backup's record. A series removed from
// history here stays out unless the backup watched it since.
func (s *HistoryStore) ImportBackup(data []byte) (BackupResult, error) {
	entries, skipped, err := parseBackup(data)
	if err != nil {
		return BackupResult{}, err
	}
	res := BackupResult{Skipped: skipped}
	s.mu.Lock()
	for _, in := range entries {
		id := in.SeriesID
		if gone, hidden := s.hidden[id]; hidden && !in.UpdatedAt.After(gone) {
			if !in.Favorited {
				res.Skipped++
				continue
			}
			in = clearEntryProgress(in)
			in.RewoundAt = time.Time{}
		}
		local, ok := s.entries[id]
		if !ok {
			s.entries[id] = in
			if hasWatchHistory(in) {
				delete(s.hidden, id)
			}
			res.Added++
			continue
		}
		if !mergeBackupEntry(&local, in) {
			res.Skipped++
			continue
		}
		s.entries[id] = local
		if hasWatchHistory(local) {
			delete(s.hidden, id)
		}
		res.Updated++
	}
	if res.Added+res.Updated > 0 {
		s.pruneLocked()
		s.dirty = true
	}
	s.mu.Unlock()
	return res, s.Flush()
}

// 调用方持有历史锁，导入记录由本次解码独占，直接合并可避免反复复制整季进度。
func mergeBackupEntry(out *WatchEntry, in WatchEntry) bool {
	changed := false
	if in.Favorited && !out.Favorited {
		out.Favorited, out.FavoritedAt = true, in.FavoritedAt
		changed = true
	}
	if out.AlbumID == "" && in.AlbumID != "" {
		out.AlbumID = in.AlbumID
		changed = true
	}
	if out.Title == "" && in.Title != "" {
		out.Title = in.Title
		changed = true
	}
	if out.CoverURL == "" && in.CoverURL != "" {
		out.CoverURL = in.CoverURL
		changed = true
	}
	if out.EpisodeCount == 0 && in.EpisodeCount > 0 {
		out.EpisodeCount = in.EpisodeCount
		changed = true
	}
	if !hasWatchHistory(in) {
		return changed
	}
	hasLocal := hasWatchHistory(*out)
	explicit := func(e WatchEntry) bool { return e.Done != nil || e.Watched != nil }
	if hasLocal && explicit(*out) != explicit(in) {
		if out.Done == nil {
			out.recordLocally()
			changed = true
		}
		in.recordLocally()
	}
	if !hasLocal || Ahead(in.EpisodeIndex, in.Position, out.EpisodeIndex, out.Position) &&
		(out.RewoundAt.IsZero() || in.UpdatedAt.After(out.RewoundAt)) {
		out.Duration, out.Finished = in.Duration, in.Finished
		if in.UpdatedAt.After(out.UpdatedAt) {
			out.UpdatedAt = in.UpdatedAt
		}
		if len(in.Positions) > 0 {
			if out.Positions == nil {
				out.Positions = map[string]time.Duration{}
			}
			maps.Copy(out.Positions, in.Positions)
		}
		out.SetEpisodeProgress(in.EpisodeID, in.EpisodeIndex, in.Position)
		changed = true
	}
	if in.WatchedThrough > out.WatchedThrough {
		out.WatchedThrough = in.WatchedThrough
		changed = true
	}
	if mergeMarks(&out.Done, in.Done) {
		changed = true
	}
	return mergeMarks(&out.Watched, in.Watched) || changed
}

func mergeMarks(dst *map[int]bool, src map[int]bool) bool {
	if src == nil {
		return false
	}
	if *dst == nil {
		*dst = src
		return true
	}
	changed := false
	for index, watched := range src {
		if watched && !(*dst)[index] {
			(*dst)[index] = true
			changed = true
		}
	}
	return changed
}
