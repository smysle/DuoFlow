package media

import (
	"bytes"
	"context"
	"encoding/binary"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestDownloadDASHMuxesFMP4ResumesPartAndFailsOverCDN(t *testing.T) {
	t.Parallel()
	videoFile, audioFile, vInitR, vIdxR, aInitR, aIdxR := buildSynthDASHFiles()

	var (
		failSeg2    atomic.Bool
		seg1Fetches atomic.Int32
		deadHits    atomic.Int32
		gotReferers atomic.Int32
	)
	failSeg2.Store(true)

	deadCDN := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		deadHits.Add(1)
		http.Error(w, "mirror down", http.StatusBadGateway)
	}))
	defer deadCDN.Close()

	liveCDN := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Referer") == "https://www.bilibili.com/" {
			gotReferers.Add(1)
		}
		var data []byte
		switch r.URL.Path {
		case "/video.m4s":
			data = videoFile
			// Count fetches of the first media subsegment (past indexEnd) to verify .part resume skips it.
			if rng := r.Header.Get("Range"); strings.HasPrefix(rng, "bytes=") {
				if rs, _, ok := ParseByteRange(strings.TrimPrefix(rng, "bytes=")); ok && rs > 200 {
					if failSeg2.Load() && seg1Fetches.Load() >= 1 {
						http.Error(w, "simulated mid-download drop", http.StatusServiceUnavailable)
						return
					}
					seg1Fetches.Add(1)
				}
			}
		case "/audio.m4s":
			data = audioFile
		default:
			http.NotFound(w, r)
			return
		}
		http.ServeContent(w, r, filepath.Base(r.URL.Path), time.Time{}, bytes.NewReader(data))
	}))
	defer liveCDN.Close()

	src := DASHSource{
		Video: DASHTrack{
			URLs:       []string{deadCDN.URL + "/video.m4s", liveCDN.URL + "/video.m4s"},
			InitRange:  vInitR,
			IndexRange: vIdxR,
			Bandwidth:  1500000,
			Codecs:     "avc1.64001f",
			Width:      1280,
			Height:     720,
		},
		Audio: &DASHTrack{
			URLs:       []string{deadCDN.URL + "/audio.m4s", liveCDN.URL + "/audio.m4s"},
			InitRange:  aInitR,
			IndexRange: aIdxR,
			Bandwidth:  128000,
			Codecs:     "mp4a.40.2",
		},
		Duration: 2 * time.Second,
	}
	headers := map[string]string{"Referer": "https://www.bilibili.com/"}
	dst := filepath.Join(t.TempDir(), "sub", "test_bili.mp4")

	// First attempt fails after writing init + segment 0 into dst.part.
	var prog1 []time.Duration
	err := DownloadDASH(context.Background(), liveCDN.Client(), headers, src, dst, func(done, total time.Duration) {
		prog1 = append(prog1, done)
	})
	if err == nil {
		t.Fatalf("expected first attempt to fail on simulated segment 2 error")
	}
	if _, statErr := os.Stat(dst); !os.IsNotExist(statErr) {
		t.Fatalf("incomplete download must not publish final dst")
	}
	partPath := dst + ".part"
	partBytes, err := os.ReadFile(partPath)
	if err != nil || len(partBytes) == 0 {
		t.Fatalf("expected non-empty .part file after partial run: err=%v len=%d", err, len(partBytes))
	}
	if len(prog1) != 1 || prog1[0] <= 0 {
		t.Fatalf("expected 1 progress callback before failure, got %v", prog1)
	}
	if deadHits.Load() == 0 || gotReferers.Load() == 0 {
		t.Fatalf("expected CDN mirror failover and custom headers: deadHits=%d referers=%d", deadHits.Load(), gotReferers.Load())
	}

	// Append torn trailing moof bytes to simulate a crash mid-write; resume must truncate torn tail and finish.
	if err := os.WriteFile(partPath, append(partBytes, []byte{0, 0, 1, 0, 'm', 'o', 'o', 'f', 1, 2, 3}...), 0o600); err != nil {
		t.Fatal(err)
	}

	beforeVideoSegFetches := seg1Fetches.Load()
	failSeg2.Store(false)

	var (
		prog2     []time.Duration
		seenTotal time.Duration
	)
	if err := DownloadDASH(context.Background(), liveCDN.Client(), headers, src, dst, func(done, total time.Duration) {
		prog2 = append(prog2, done)
		seenTotal = total
	}); err != nil {
		t.Fatalf("resumed DownloadDASH failed: %v", err)
	}

	// Segment 0 was already in .part, so only segment 1 (1 extra video subsegment fetch) should be requested.
	if gotDelta := seg1Fetches.Load() - beforeVideoSegFetches; gotDelta != 1 {
		t.Fatalf("video subsegment fetches during resume = %d, want 1 (should skip completed segment 0)", gotDelta)
	}
	if _, statErr := os.Stat(partPath); !os.IsNotExist(statErr) {
		t.Fatalf(".part file should be renamed away after completion")
	}
	if len(prog2) < 2 || prog2[len(prog2)-1] != seenTotal || seenTotal <= 0 {
		t.Fatalf("unexpected resume progress callbacks: prog2=%v total=%v", prog2, seenTotal)
	}

	// Inspect the resulting fMP4 container structure: ftyp + moov (both video & audio tracks) + 2 (moof+mdat) pairs.
	finalBytes, err := os.ReadFile(dst)
	if err != nil {
		t.Fatalf("read final mp4: %v", err)
	}
	pos := 0
	var boxOrder []string
	var initEnd int
	for pos+8 <= len(finalBytes) {
		sz := int(binary.BigEndian.Uint32(finalBytes[pos : pos+4]))
		typ := string(finalBytes[pos+4 : pos+8])
		if sz < 8 || pos+sz > len(finalBytes) {
			t.Fatalf("corrupt MP4 box %q size=%d at pos=%d/%d", typ, sz, pos, len(finalBytes))
		}
		boxOrder = append(boxOrder, typ)
		pos += sz
		if typ == "moov" {
			initEnd = pos
		}
	}
	if pos != len(finalBytes) {
		t.Fatalf("trailing unparsed bytes: pos=%d len=%d", pos, len(finalBytes))
	}
	wantBoxes := []string{"ftyp", "moov", "moof", "mdat", "moof", "mdat"}
	if strings.Join(boxOrder, ",") != strings.Join(wantBoxes, ",") {
		t.Fatalf("MP4 box sequence = %v, want %v", boxOrder, wantBoxes)
	}
	tracks := parseMuxedInitTracks(t, finalBytes[:initEnd])
	if len(tracks) != 2 {
		t.Fatalf("expected 2 muxed tracks (video+audio) in moov, got %d", len(tracks))
	}
}
