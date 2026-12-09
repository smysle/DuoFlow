package core

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"image/jpeg"
	"io"
	"net/http"
	"testing"

	"douyin/internal/hg"
	"github.com/gen2brain/h265/heic"
)

// heicCover is a Hongguo-style HEIF cover: ISO-BMFF with a HEIF brand.
func heicCover(t *testing.T) []byte {
	t.Helper()
	src := image.NewRGBA(image.Rect(0, 0, 32, 48))
	for y := 0; y < 48; y++ {
		for x := 0; x < 32; x++ {
			src.SetRGBA(x, y, color.RGBA{R: uint8(x * 8), G: uint8(y * 5), B: 120, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := heic.Encode(&buf, src, heic.EncodeOptions{}); err != nil {
		t.Fatalf("heic.Encode: %v", err)
	}
	return buf.Bytes()
}

// hgCoverCore serves one Hongguo card whose cover comes back as cover.
func hgCoverCore(t *testing.T, cover []byte) *Core {
	t.Helper()
	srv := fakeCDN(t)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) {
		return &fakeHGCover{fakeHG{cdn: srv.URL}, cover}, nil
	})
	return startCore(t, Config{})
}

type fakeHGCover struct {
	fakeHG
	cover []byte
}

func (f *fakeHGCover) Image(context.Context, string) ([]byte, error) { return f.cover, nil }

// coverBytes requests a cover route with the given Accept and reads the body.
func coverBytes(t *testing.T, c *Core, cover, accept string) (*http.Response, []byte) {
	t.Helper()
	req, _ := http.NewRequest("GET", cover, nil)
	req.Header.Set("Authorization", "Bearer "+c.Info().Token)
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body
}

func hongguoCardCover(t *testing.T, c *Core) string {
	t.Helper()
	var feed FeedPage
	call(t, c, "GET", "/api/v1/modes/hongguo/feed?channel=recommend", nil, &feed)
	if len(feed.Items) != 1 {
		t.Fatalf("feed = %+v", feed)
	}
	return feed.Items[0].Cover
}

// A decoder without HEIF (the TV app below Android 9) gets the cover as JPEG,
// so Hongguo's posters show instead of a blank box.
func TestHEIFCoverAsJPEGForOldBoxes(t *testing.T) {
	cover := heicCover(t)
	c := hgCoverCore(t, cover)
	url := hongguoCardCover(t, c)

	resp, body := coverBytes(t, c, url, "image/webp,image/jpeg,image/png;q=0.9")
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("cover: %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	if _, err := jpeg.Decode(bytes.NewReader(body)); err != nil {
		t.Fatalf("cover is not JPEG: %v", err)
	}

	// A decoder with HEIF (Android 9 and later) keeps the original bytes.
	resp, body = coverBytes(t, c, url, "image/avif,image/heic,image/heif,image/webp,image/jpeg,image/png,*/*;q=0.5")
	if resp.Header.Get("Content-Type") != "image/heic" || !bytes.Equal(body, cover) {
		t.Fatalf("cover for HEIF decoder: %q %d bytes", resp.Header.Get("Content-Type"), len(body))
	}
}

// A cover that is not HEIF is served as it is, even to a JPEG-only client.
func TestNonHEIFCoverUnchanged(t *testing.T) {
	var jpegIn bytes.Buffer
	if err := jpeg.Encode(&jpegIn, image.NewRGBA(image.Rect(0, 0, 4, 4)), nil); err != nil {
		t.Fatal(err)
	}
	c := hgCoverCore(t, jpegIn.Bytes())

	resp, body := coverBytes(t, c, hongguoCardCover(t, c), "image/webp,image/jpeg,image/png;q=0.9")
	if resp.Header.Get("Content-Type") != "image/jpeg" || !bytes.Equal(body, jpegIn.Bytes()) {
		t.Fatalf("cover: %q, %d bytes", resp.Header.Get("Content-Type"), len(body))
	}
}
