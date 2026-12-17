package hg

import (
	"context"
	"slices"
)

// PreferCloudProgressRecord reports whether cand should replace cur when two
// cloud history rows refer to the same series across pages or book types.
func PreferCloudProgressRecord(cand, cur CloudProgress) bool {
	if (cand.EpisodeIndex > 0) != (cur.EpisodeIndex > 0) {
		return cand.EpisodeIndex > 0
	}
	if !cand.UpdatedAt.Equal(cur.UpdatedAt) {
		return cand.UpdatedAt.After(cur.UpdatedAt)
	}
	if cand.EpisodeIndex != cur.EpisodeIndex {
		return cand.EpisodeIndex > cur.EpisodeIndex
	}
	return cand.Position > cur.Position
}

// MergeCloudProgressRecords picks the better of two cloud rows for the same
// series and preserves any non-empty metadata from the other row.
func MergeCloudProgressRecords(cur, cand CloudProgress) CloudProgress {
	best, other := cur, cand
	if PreferCloudProgressRecord(cand, cur) {
		best, other = cand, cur
	}
	best.Series = fillSeries(best.Series, other.Series)
	if best.EpisodeCount == 0 {
		best.EpisodeCount = other.EpisodeCount
	}
	if best.Series.EpisodeCount == 0 {
		best.Series.EpisodeCount = best.EpisodeCount
	}
	if best.EpisodeID == "" && best.EpisodeIndex == other.EpisodeIndex {
		best.EpisodeID = other.EpisodeID
	}
	if best.Duration == 0 && best.EpisodeIndex == other.EpisodeIndex {
		best.Duration = other.Duration
	}
	if best.BookType == 0 {
		best.BookType = other.BookType
	}
	return best
}

// ReadCloudHistory pages through the account's history of series, long-form
// albums, and single videos; the newest row of a series wins. Albums and
// single videos are extra: when they fail to load, the series still count.
func ReadCloudHistory(ctx context.Context, api interface {
	CloudHistory(ctx context.Context, bookType, offset, limit int) (CloudHistoryPage, error)
}) ([]CloudProgress, error) {
	const (
		pageSize   = 100
		historyCap = 2000
	)
	var out []CloudProgress
	at := map[string]int{}
	for _, bookType := range []int{BookTypeSeries, BookTypeAlbum, BookTypeSingle} {
		read := 0
		// 过滤无效行后可能整页为空，仍要限制服务端翻页范围。
		for offset := 0; read < historyCap && offset < historyCap; {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			page, err := api.CloudHistory(ctx, bookType, offset, pageSize)
			if canceled := ctx.Err(); canceled != nil {
				return nil, canceled
			}
			if err != nil {
				if bookType == BookTypeSeries && read == 0 {
					return nil, err
				}
				break
			}
			items := page.Items[:min(len(page.Items), historyCap-read)]
			read += len(items)
			for _, p := range items {
				if i, ok := at[p.Series.ID]; !ok {
					at[p.Series.ID] = len(out)
					out = append(out, p)
				} else {
					out[i] = MergeCloudProgressRecords(out[i], p)
				}
			}
			if !page.HasMore || page.NextOffset <= offset {
				break
			}
			offset = page.NextOffset
		}
	}
	slices.SortStableFunc(out, func(x, y CloudProgress) int { return y.UpdatedAt.Compare(x.UpdatedAt) })
	return out, nil
}
