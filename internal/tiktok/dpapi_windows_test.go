//go:build windows

package tiktok

import (
	"bytes"
	"testing"
)

func TestDPAPIProtectorRoundTripAndTamper(t *testing.T) {
	p := dpapiProtector{}
	plain := []byte(`[{"name":"sessionid","value":"win_dpapi_secret","domain":".tiktok.com"}]`)
	sealed, err := p.Protect(plain)
	if err != nil {
		t.Fatalf("Protect: %v", err)
	}
	if bytes.Contains(sealed, []byte("win_dpapi_secret")) {
		t.Fatal("DPAPI output contains plaintext cookie value")
	}
	got, err := p.Unprotect(sealed)
	if err != nil {
		t.Fatalf("Unprotect: %v", err)
	}
	if !bytes.Equal(got, plain) {
		t.Fatalf("Unprotect mismatch: got %q, want %q", got, plain)
	}

	tampered := append([]byte(nil), sealed...)
	tampered[len(tampered)-1] ^= 0xff
	if _, err := p.Unprotect(tampered); err == nil {
		t.Fatal("expected Unprotect to reject tampered DPAPI blob")
	}
}
