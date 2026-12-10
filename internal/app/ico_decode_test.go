package app

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"image/png"
	"testing"

	"github.com/egoist/mygo/ui"
)

func buildTestICO(entries []struct {
	w, h     byte
	bitCount uint16
	payload  []byte
}) []byte {
	var out bytes.Buffer
	_ = binary.Write(&out, binary.LittleEndian, uint16(0))
	_ = binary.Write(&out, binary.LittleEndian, uint16(1))
	_ = binary.Write(&out, binary.LittleEndian, uint16(len(entries)))
	offset := uint32(6 + len(entries)*16)
	for _, e := range entries {
		out.WriteByte(e.w)
		out.WriteByte(e.h)
		out.WriteByte(0)
		out.WriteByte(0)
		_ = binary.Write(&out, binary.LittleEndian, uint16(1))
		_ = binary.Write(&out, binary.LittleEndian, e.bitCount)
		_ = binary.Write(&out, binary.LittleEndian, uint32(len(e.payload)))
		_ = binary.Write(&out, binary.LittleEndian, offset)
		offset += uint32(len(e.payload))
	}
	for _, e := range entries {
		out.Write(e.payload)
	}
	return out.Bytes()
}

func buildDIB24WithMask(w, h int, fill color.RGBA, transparentTopLeft bool) []byte {
	var buf bytes.Buffer
	_ = binary.Write(&buf, binary.LittleEndian, uint32(40))
	_ = binary.Write(&buf, binary.LittleEndian, int32(w))
	_ = binary.Write(&buf, binary.LittleEndian, int32(h*2))
	_ = binary.Write(&buf, binary.LittleEndian, uint16(1))
	_ = binary.Write(&buf, binary.LittleEndian, uint16(24))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))
	_ = binary.Write(&buf, binary.LittleEndian, int32(0))
	_ = binary.Write(&buf, binary.LittleEndian, int32(0))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))

	xorStride := ((w*24 + 31) / 32) * 4
	xorData := make([]byte, xorStride*h)
	for y := range h {
		for x := range w {
			o := y*xorStride + x*3
			xorData[o] = fill.B
			xorData[o+1] = fill.G
			xorData[o+2] = fill.R
		}
	}
	buf.Write(xorData)

	andStride := ((w + 31) / 32) * 4
	andData := make([]byte, andStride*h)
	if transparentTopLeft {
		// Bottom-up DIB: top-left pixel (0, 0) is at row h-1, x=0.
		andData[(h-1)*andStride] |= 0x80
	}
	buf.Write(andData)
	return buf.Bytes()
}

func buildDIB32(w, h int, px color.NRGBA) []byte {
	var buf bytes.Buffer
	_ = binary.Write(&buf, binary.LittleEndian, uint32(40))
	_ = binary.Write(&buf, binary.LittleEndian, int32(w))
	_ = binary.Write(&buf, binary.LittleEndian, int32(h*2))
	_ = binary.Write(&buf, binary.LittleEndian, uint16(1))
	_ = binary.Write(&buf, binary.LittleEndian, uint16(32))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))
	_ = binary.Write(&buf, binary.LittleEndian, int32(0))
	_ = binary.Write(&buf, binary.LittleEndian, int32(0))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0))

	rowStride := w * 4
	xorData := make([]byte, rowStride*h)
	for y := range h {
		for x := range w {
			o := y*rowStride + x*4
			xorData[o] = px.B
			xorData[o+1] = px.G
			xorData[o+2] = px.R
			xorData[o+3] = px.A
		}
	}
	buf.Write(xorData)
	andStride := ((w + 31) / 32) * 4
	buf.Write(make([]byte, andStride*h))
	return buf.Bytes()
}

func TestICODecodePNGAndMultiSizeSelection(t *testing.T) {
	t.Parallel()
	smallImg := image.NewNRGBA(image.Rect(0, 0, 16, 16))
	largeImg := image.NewNRGBA(image.Rect(0, 0, 48, 48))
	wantColor := color.NRGBA{R: 14, G: 165, B: 233, A: 255}
	for y := range 48 {
		for x := range 48 {
			largeImg.SetNRGBA(x, y, wantColor)
		}
	}
	var smallPNG, largePNG bytes.Buffer
	if err := png.Encode(&smallPNG, smallImg); err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(&largePNG, largeImg); err != nil {
		t.Fatal(err)
	}

	raw := buildTestICO([]struct {
		w, h     byte
		bitCount uint16
		payload  []byte
	}{
		{w: 16, h: 16, bitCount: 32, payload: smallPNG.Bytes()},
		{w: 48, h: 48, bitCount: 32, payload: largePNG.Bytes()},
	})

	cfg, format, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("DecodeConfig: %v", err)
	}
	if format != "ico" || cfg.Width != 48 || cfg.Height != 48 {
		t.Fatalf("DecodeConfig = (%dx%d, %q), want 48x48 ico", cfg.Width, cfg.Height, format)
	}
	img, format, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if format != "ico" || img.Bounds().Dx() != 48 || img.Bounds().Dy() != 48 {
		t.Fatalf("Decode bounds = %v, format = %q", img.Bounds(), format)
	}
	if got := color.NRGBAModel.Convert(img.At(10, 10)).(color.NRGBA); got != wantColor {
		t.Fatalf("pixel(10,10) = %+v, want %+v", got, wantColor)
	}
	if bmp, err := ui.DecodeBitmap(raw); err != nil || bmp == nil {
		t.Fatalf("ui.DecodeBitmap(ico) = (%v, %v)", bmp, err)
	}
}

func TestICODecodeDIB24And32AndMalformed(t *testing.T) {
	t.Parallel()
	// 24-bit BGR with AND mask transparency at top-left.
	dib24 := buildDIB24WithMask(16, 16, color.RGBA{R: 220, G: 80, B: 40, A: 255}, true)
	ico24 := buildTestICO([]struct {
		w, h     byte
		bitCount uint16
		payload  []byte
	}{{w: 16, h: 16, bitCount: 24, payload: dib24}})

	img, _, err := image.Decode(bytes.NewReader(ico24))
	if err != nil {
		t.Fatalf("Decode 24-bit DIB ICO: %v", err)
	}
	tl := color.NRGBAModel.Convert(img.At(0, 0)).(color.NRGBA)
	br := color.NRGBAModel.Convert(img.At(15, 15)).(color.NRGBA)
	if tl.A != 0 {
		t.Fatalf("top-left pixel alpha = %d, want 0 from AND mask", tl.A)
	}
	if br != (color.NRGBA{R: 220, G: 80, B: 40, A: 255}) {
		t.Fatalf("bottom-right pixel = %+v, want R=220 G=80 B=40 A=255", br)
	}

	// 32-bit BGRA with explicit alpha.
	dib32 := buildDIB32(20, 20, color.NRGBA{R: 30, G: 180, B: 90, A: 200})
	ico32 := buildTestICO([]struct {
		w, h     byte
		bitCount uint16
		payload  []byte
	}{{w: 20, h: 20, bitCount: 32, payload: dib32}})
	img32, _, err := image.Decode(bytes.NewReader(ico32))
	if err != nil {
		t.Fatalf("Decode 32-bit DIB ICO: %v", err)
	}
	if got := color.NRGBAModel.Convert(img32.At(5, 5)).(color.NRGBA); got != (color.NRGBA{R: 30, G: 180, B: 90, A: 200}) {
		t.Fatalf("32-bit pixel = %+v", got)
	}

	// Truncated / malformed ICO must fail cleanly without panicking.
	for _, bad := range [][]byte{
		{0, 0, 1, 0, 1, 0},
		{0, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0, 32, 0, 99, 0, 0, 0, 22, 0, 0, 0},
	} {
		if _, _, err := image.Decode(bytes.NewReader(bad)); err == nil {
			t.Fatalf("expected error decoding malformed ICO %x", bad)
		}
	}
}
