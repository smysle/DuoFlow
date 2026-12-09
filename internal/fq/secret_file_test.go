// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

package fq

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
)

func TestFileSecretStore(t *testing.T) {
	t.Parallel()

	p := filepath.Join(t.TempDir(), "fanqie", "fanqie-session.json")
	st := NewFileSecretStore(p)

	if _, err := st.Get(AuthSecretKey); !errors.Is(err, ErrSecretNotFound) {
		t.Fatalf("empty Get = %v, want ErrSecretNotFound", err)
	}

	if err := st.Set(AuthSecretKey, `{"cookies":{"sessionid":"abc"}}`); err != nil {
		t.Fatalf("Set: %v", err)
	}
	info, err := os.Stat(p)
	if err != nil {
		t.Fatalf("Stat after Set: %v", err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("file perm = %04o, want 0600", info.Mode().Perm())
	}

	// Reload from a fresh instance to verify on-disk persistence.
	reopened := NewFileSecretStore(p)
	got, err := reopened.Get(AuthSecretKey)
	if err != nil || got != `{"cookies":{"sessionid":"abc"}}` {
		t.Fatalf("reopened Get = %q, %v", got, err)
	}

	// Concurrent reads and writes stay consistent without corruption.
	var wg sync.WaitGroup
	for i := range 12 {
		wg.Add(1)
		go func(n int) {
			defer wg.Done()
			val := fmt.Sprintf(`{"cookies":{"sessionid":"sess-%d"}}`, n)
			if err := st.Set(AuthSecretKey, val); err != nil {
				t.Errorf("concurrent Set(%d): %v", n, err)
			}
			if _, err := st.Get(AuthSecretKey); err != nil {
				t.Errorf("concurrent Get(%d): %v", n, err)
			}
		}(i)
	}
	wg.Wait()

	// Deleting the last key removes the file cleanly.
	if err := st.Delete(AuthSecretKey); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected file removed after deleting last key, stat err = %v", err)
	}
	if _, err := st.Get(AuthSecretKey); !errors.Is(err, ErrSecretNotFound) {
		t.Fatalf("Get after Delete = %v, want ErrSecretNotFound", err)
	}

	// EncodeFileSecret matches FileSecretStore's format.
	raw, err := EncodeFileSecret(AuthSecretKey, `{"cookies":{"sid_tt":"desk"}}`)
	if err != nil {
		t.Fatalf("EncodeFileSecret: %v", err)
	}
	if err := os.WriteFile(p, raw, 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	got, err = reopened.Get(AuthSecretKey)
	if err != nil || got != `{"cookies":{"sid_tt":"desk"}}` {
		t.Fatalf("Get after EncodeFileSecret = %q, %v", got, err)
	}
}
