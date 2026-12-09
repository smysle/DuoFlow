//go:build windows

package tiktok

import (
	"errors"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var dpapiEntropy = []byte("MyDouyin.TikTok.Cookies.v1")

type dpapiProtector struct{}

func defaultCookieProtector() CookieProtector {
	return dpapiProtector{}
}

func makeDataBlob(b []byte) *windows.DataBlob {
	if len(b) == 0 {
		return &windows.DataBlob{}
	}
	return &windows.DataBlob{
		Size: uint32(len(b)),
		Data: &b[0],
	}
}

func (dpapiProtector) Protect(plaintext []byte) ([]byte, error) {
	if len(plaintext) == 0 {
		return nil, errors.New("empty cookie payload")
	}
	var out windows.DataBlob
	err := windows.CryptProtectData(
		makeDataBlob(plaintext),
		nil,
		makeDataBlob(dpapiEntropy),
		0,
		nil,
		windows.CRYPTPROTECT_UI_FORBIDDEN,
		&out,
	)
	if err != nil {
		return nil, fmt.Errorf("dpapi protect: %w", err)
	}
	defer func() {
		if out.Data != nil {
			_, _ = windows.LocalFree(windows.Handle(unsafe.Pointer(out.Data)))
		}
	}()
	if out.Size == 0 || out.Data == nil {
		return nil, errors.New("dpapi protect: empty output")
	}
	sealed := make([]byte, out.Size)
	copy(sealed, unsafe.Slice(out.Data, out.Size))
	return sealed, nil
}

func (dpapiProtector) Unprotect(ciphertext []byte) ([]byte, error) {
	if len(ciphertext) == 0 {
		return nil, errors.New("empty protected cookie payload")
	}
	var out windows.DataBlob
	err := windows.CryptUnprotectData(
		makeDataBlob(ciphertext),
		nil,
		makeDataBlob(dpapiEntropy),
		0,
		nil,
		windows.CRYPTPROTECT_UI_FORBIDDEN,
		&out,
	)
	if err != nil {
		return nil, fmt.Errorf("dpapi unprotect: %w", err)
	}
	defer func() {
		if out.Data != nil {
			clear(unsafe.Slice(out.Data, out.Size))
			_, _ = windows.LocalFree(windows.Handle(unsafe.Pointer(out.Data)))
		}
	}()
	if out.Size == 0 || out.Data == nil {
		return nil, errors.New("dpapi unprotect: empty output")
	}
	plain := make([]byte, out.Size)
	copy(plain, unsafe.Slice(out.Data, out.Size))
	return plain, nil
}
