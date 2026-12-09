package media

import (
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// DownloadDASH saves a split-track DASH video (+ optional AAC audio) stream as
// a single muxed fMP4 file at dst, keeping complete fragments in dst.part so a
// later call with the same tracks resumes without re-downloading earlier segments.
func DownloadDASH(ctx context.Context, client *http.Client, headers map[string]string, src DASHSource, dst string, progress func(done, total time.Duration)) error {
	if strings.TrimSpace(dst) == "" {
		return errors.New("media: empty DASH download destination")
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	src.ForceMuxedFMP4 = true
	p, err := newDASHPlan(ctx, client, &src, headers, nil)
	if err != nil {
		return err
	}
	if p.video == nil || p.video.sidx == nil || len(p.video.sidx.Refs) == 0 || p.video.sidx.Timescale == 0 {
		return errors.New("media: DASH video track has no indexed segments")
	}

	n := len(p.video.sidx.Refs)
	scale := float64(p.video.sidx.Timescale)
	segDur := func(idx int) time.Duration {
		return time.Duration(float64(p.video.cumDur[idx]) / scale * float64(time.Second))
	}
	total := segDur(n)
	if total <= 0 && src.Duration > 0 {
		total = src.Duration
	}

	init, err := p.muxedInit(total)
	if err != nil {
		return err
	}

	part := dst + ".part"
	f, err := os.OpenFile(part, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()

	next, end, err := sabrDownloadCheckpoint(f, init, n)
	if err != nil {
		return err
	}
	if err := f.Truncate(end); err != nil {
		return err
	}
	if _, err := f.Seek(end, io.SeekStart); err != nil {
		return err
	}
	if end == 0 {
		if _, err := f.Write(init); err != nil {
			return err
		}
	}
	if progress != nil && next > 0 {
		progress(segDur(next), total)
	}
	for i := next; i < n; i++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		frag, err := p.muxedSegment(ctx, i)
		if err != nil {
			return err
		}
		if _, err := f.Write(frag); err != nil {
			return err
		}
		if progress != nil {
			progress(segDur(i+1), total)
		}
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(part, dst)
}
