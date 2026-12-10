package app

import (
	"bytes"
	"encoding/binary"
	"errors"
	"image"
	"image/color"
	"image/png"
	"io"
)

const (
	icoMaxBytes   = 16 << 20
	icoMaxEntries = 256
	icoMaxDim     = 4096
)

var pngMagic = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}

func init() {
	image.RegisterFormat("ico", "\x00\x00\x01\x00", decodeICO, decodeICOConfig)
}

type icoDirEntry struct {
	width    int
	height   int
	bitCount uint16
	payload  []byte
	isPNG    bool
}

func parseICOBestEntry(r io.Reader) (icoDirEntry, error) {
	data, err := io.ReadAll(io.LimitReader(r, icoMaxBytes+1))
	if err != nil {
		return icoDirEntry{}, err
	}
	if len(data) > icoMaxBytes {
		return icoDirEntry{}, errors.New("ico: image exceeds size limit")
	}
	if len(data) < 6 {
		return icoDirEntry{}, errors.New("ico: header too short")
	}
	reserved := binary.LittleEndian.Uint16(data[0:2])
	typ := binary.LittleEndian.Uint16(data[2:4])
	count := int(binary.LittleEndian.Uint16(data[4:6]))
	if reserved != 0 || typ != 1 || count <= 0 || count > icoMaxEntries {
		return icoDirEntry{}, errors.New("ico: invalid header")
	}
	dirEnd := 6 + count*16
	if len(data) < dirEnd {
		return icoDirEntry{}, errors.New("ico: truncated directory")
	}

	var (
		best    icoDirEntry
		hasBest bool
	)
	for i := range count {
		off := 6 + i*16
		w := int(data[off])
		if w == 0 {
			w = 256
		}
		h := int(data[off+1])
		if h == 0 {
			h = 256
		}
		bitCount := binary.LittleEndian.Uint16(data[off+6 : off+8])
		size := uint64(binary.LittleEndian.Uint32(data[off+8 : off+12]))
		imgOff := uint64(binary.LittleEndian.Uint32(data[off+12 : off+16]))
		if size == 0 || imgOff < uint64(dirEnd) || imgOff+size > uint64(len(data)) {
			continue
		}
		payload := data[imgOff : imgOff+size]
		cand := icoDirEntry{
			width:    w,
			height:   h,
			bitCount: bitCount,
			payload:  payload,
			isPNG:    bytes.HasPrefix(payload, pngMagic),
		}
		if !hasBest || icoEntryBetter(cand, best) {
			best = cand
			hasBest = true
		}
	}
	if !hasBest {
		return icoDirEntry{}, errors.New("ico: no valid icon entries")
	}
	return best, nil
}

func icoEntryBetter(a, b icoDirEntry) bool {
	areaA := a.width * a.height
	areaB := b.width * b.height
	if areaA != areaB {
		return areaA > areaB
	}
	if a.bitCount != b.bitCount {
		return a.bitCount > b.bitCount
	}
	if a.isPNG != b.isPNG {
		return a.isPNG
	}
	return len(a.payload) > len(b.payload)
}

func decodeICOConfig(r io.Reader) (image.Config, error) {
	entry, err := parseICOBestEntry(r)
	if err != nil {
		return image.Config{}, err
	}
	if entry.isPNG {
		return png.DecodeConfig(bytes.NewReader(entry.payload))
	}
	w, h, _, _, _, _, err := parseICODIBHeader(entry)
	if err != nil {
		return image.Config{}, err
	}
	return image.Config{
		ColorModel: color.NRGBAModel,
		Width:      w,
		Height:     h,
	}, nil
}

func decodeICO(r io.Reader) (image.Image, error) {
	entry, err := parseICOBestEntry(r)
	if err != nil {
		return nil, err
	}
	if entry.isPNG {
		return png.Decode(bytes.NewReader(entry.payload))
	}
	return decodeICODIB(entry)
}

func parseICODIBHeader(entry icoDirEntry) (w, h int, topDown bool, bpp int, hdrSize int, clrUsed int, err error) {
	p := entry.payload
	if len(p) < 40 {
		return 0, 0, false, 0, 0, 0, errors.New("ico: DIB header too short")
	}
	biSize := int(binary.LittleEndian.Uint32(p[0:4]))
	if biSize < 40 || biSize > len(p) {
		return 0, 0, false, 0, 0, 0, errors.New("ico: invalid DIB header size")
	}
	biWidth := int(int32(binary.LittleEndian.Uint32(p[4:8])))
	biHeightRaw := int(int32(binary.LittleEndian.Uint32(p[8:12])))
	biPlanes := binary.LittleEndian.Uint16(p[12:14])
	biBitCount := int(binary.LittleEndian.Uint16(p[14:16]))
	biCompression := binary.LittleEndian.Uint32(p[16:20])
	biClrUsed := int(binary.LittleEndian.Uint32(p[32:36]))

	if biPlanes != 1 {
		return 0, 0, false, 0, 0, 0, errors.New("ico: invalid DIB plane count")
	}
	if biCompression != 0 && !(biCompression == 3 && biBitCount == 32) {
		return 0, 0, false, 0, 0, 0, errors.New("ico: unsupported DIB compression")
	}
	if biHeightRaw < 0 {
		topDown = true
		biHeightRaw = -biHeightRaw
	}
	// ICO DIB height is doubled to include both XOR color and AND mask rows.
	h = biHeightRaw / 2
	if h <= 0 {
		h = entry.height
	}
	w = biWidth
	if w <= 0 {
		w = entry.width
	}
	if w <= 0 || h <= 0 || w > icoMaxDim || h > icoMaxDim {
		return 0, 0, false, 0, 0, 0, errors.New("ico: invalid DIB dimensions")
	}
	switch biBitCount {
	case 1, 4, 8, 24, 32:
	default:
		return 0, 0, false, 0, 0, 0, errors.New("ico: unsupported DIB bit depth")
	}
	return w, h, topDown, biBitCount, biSize, biClrUsed, nil
}

func decodeICODIB(entry icoDirEntry) (image.Image, error) {
	w, h, topDown, bpp, hdrSize, clrUsed, err := parseICODIBHeader(entry)
	if err != nil {
		return nil, err
	}
	p := entry.payload

	var palette []color.NRGBA
	pixOff := hdrSize
	if bpp <= 8 {
		nColors := clrUsed
		if nColors <= 0 || nColors > (1<<uint(bpp)) {
			nColors = 1 << uint(bpp)
		}
		palBytes := nColors * 4
		if pixOff+palBytes > len(p) {
			return nil, errors.New("ico: truncated DIB palette")
		}
		palette = make([]color.NRGBA, nColors)
		for i := range nColors {
			o := pixOff + i*4
			palette[i] = color.NRGBA{R: p[o+2], G: p[o+1], B: p[o], A: 255}
		}
		pixOff += palBytes
	}

	xorStride := ((w*bpp + 31) / 32) * 4
	xorBytes := xorStride * h
	if pixOff+xorBytes > len(p) {
		return nil, errors.New("ico: truncated DIB pixel data")
	}
	xorData := p[pixOff : pixOff+xorBytes]

	andOff := pixOff + xorBytes
	andStride := ((w + 31) / 32) * 4
	var andData []byte
	if andOff+andStride*h <= len(p) {
		andData = p[andOff : andOff+andStride*h]
	}

	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	hasNonZeroAlpha := false
	for row := range h {
		dstY := row
		if !topDown {
			dstY = h - 1 - row
		}
		srcRow := xorData[row*xorStride : (row+1)*xorStride]
		for x := range w {
			var c color.NRGBA
			switch bpp {
			case 32:
				o := x * 4
				c = color.NRGBA{R: srcRow[o+2], G: srcRow[o+1], B: srcRow[o], A: srcRow[o+3]}
				if c.A != 0 {
					hasNonZeroAlpha = true
				}
			case 24:
				o := x * 3
				c = color.NRGBA{R: srcRow[o+2], G: srcRow[o+1], B: srcRow[o], A: 255}
			case 8:
				idx := int(srcRow[x])
				if idx < len(palette) {
					c = palette[idx]
				}
			case 4:
				b := srcRow[x/2]
				idx := int((b >> 4) & 0x0f)
				if x%2 == 1 {
					idx = int(b & 0x0f)
				}
				if idx < len(palette) {
					c = palette[idx]
				}
			case 1:
				idx := int((srcRow[x/8] >> (7 - uint(x%8))) & 1)
				if idx < len(palette) {
					c = palette[idx]
				}
			}
			img.SetNRGBA(x, dstY, c)
		}
	}

	// Apply 1-bpp AND transparency mask for <32bpp DIBs, or for 32bpp DIBs
	// whose alpha channel is completely zeroed.
	if len(andData) > 0 && (bpp < 32 || !hasNonZeroAlpha) {
		for row := range h {
			dstY := row
			if !topDown {
				dstY = h - 1 - row
			}
			andRow := andData[row*andStride : (row+1)*andStride]
			for x := range w {
				transparent := ((andRow[x/8] >> (7 - uint(x%8))) & 1) != 0
				off := img.PixOffset(x, dstY)
				if transparent {
					img.Pix[off+3] = 0
				} else if bpp == 32 && !hasNonZeroAlpha {
					img.Pix[off+3] = 255
				}
			}
		}
	}
	return img, nil
}
