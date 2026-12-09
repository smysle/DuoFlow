package tiktok

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"douyin/internal/dy"
)

type testXORProtector struct {
	key                byte
	protectErr         error
	unprotectErr       error
	corruptOnUnprotect bool
}

var testSealedHeader = []byte("TTSEAL1:")

func (p *testXORProtector) Protect(plain []byte) ([]byte, error) {
	if p.protectErr != nil {
		return nil, p.protectErr
	}
	out := make([]byte, len(testSealedHeader)+len(plain))
	copy(out, testSealedHeader)
	for i, b := range plain {
		out[len(testSealedHeader)+i] = b ^ p.key
	}
	return out, nil
}

func (p *testXORProtector) Unprotect(sealed []byte) ([]byte, error) {
	if p.unprotectErr != nil {
		return nil, p.unprotectErr
	}
	if !bytes.HasPrefix(sealed, testSealedHeader) {
		return nil, errors.New("invalid sealed header")
	}
	body := sealed[len(testSealedHeader):]
	out := make([]byte, len(body))
	for i, b := range body {
		out[i] = b ^ p.key
	}
	if p.corruptOnUnprotect && len(out) > 0 {
		out[0] ^= 0xff
	}
	return out, nil
}

func isolateTikTokConfigDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("XDG_CONFIG_HOME", dir)
	t.Setenv("APPDATA", dir)
	root, err := os.UserConfigDir()
	if err != nil {
		t.Fatalf("UserConfigDir: %v", err)
	}
	return filepath.Join(root, "TikTok")
}

func mustNotExist(t *testing.T, path string) {
	t.Helper()
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected %s not to exist, stat err = %v", path, err)
	}
}

func TestProtectedCookieSaveAndReloadRoundTrip(t *testing.T) {
	ttDir := isolateTikTokConfigDir(t)
	restore := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x5A})
	defer restore()

	// Pre-plant stale plaintext files to ensure SaveCookies cleans them up.
	if err := os.MkdirAll(ttDir, 0o700); err != nil {
		t.Fatal(err)
	}
	legacyFile := filepath.Join(ttDir, "cookies.json")
	legacyTmp := filepath.Join(ttDir, "cookies.json.tmp")
	if err := os.WriteFile(legacyFile, []byte(`[{"name":"sessionid","value":"stale"}]`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(legacyTmp, []byte(`stale-tmp`), 0o600); err != nil {
		t.Fatal(err)
	}

	c, err := New()
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	cookies := []dy.Cookie{
		{Name: "sessionid", Value: "secret_sess_xyz", Domain: ".tiktok.com", Path: "/", HTTPOnly: true, Secure: true},
		{Name: "tt_chain_token", Value: "chain_secret_999", Domain: ".tiktok.com", Path: "/", HTTPOnly: true, Secure: true},
	}
	if err := c.SaveCookies(cookies); err != nil {
		t.Fatalf("SaveCookies: %v", err)
	}

	dpapiFile := filepath.Join(ttDir, "cookies.dpapi")
	sealed, err := os.ReadFile(dpapiFile)
	if err != nil {
		t.Fatalf("read cookies.dpapi: %v", err)
	}
	for _, secret := range []string{"secret_sess_xyz", "chain_secret_999", "sessionid"} {
		if bytes.Contains(sealed, []byte(secret)) {
			t.Fatalf("cookies.dpapi leaked plaintext token %q", secret)
		}
	}
	mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi.tmp"))
	mustNotExist(t, legacyFile)
	mustNotExist(t, legacyTmp)

	// Simulate app restart with a fresh Client.
	c2, err := New()
	if err != nil {
		t.Fatalf("restart New: %v", err)
	}
	if !c2.HasSession() {
		t.Fatal("restarted client did not restore TikTok session")
	}
	if got := c2.MediaHeaders(dy.Video{})["Cookie"]; !bytes.Contains([]byte(got), []byte("tt_chain_token=chain_secret_999")) {
		t.Fatalf("restarted MediaHeaders Cookie = %q, missing tt_chain_token", got)
	}

	// Companion export decrypts in memory without writing plaintext cookies.json.
	exported, err := ExportPersistedCookiesJSON()
	if err != nil {
		t.Fatalf("ExportPersistedCookiesJSON: %v", err)
	}
	var exportedCS []dy.Cookie
	if err := json.Unmarshal(exported, &exportedCS); err != nil {
		t.Fatalf("unmarshal exported cookies: %v", err)
	}
	if !LoggedIn(exportedCS) || len(exportedCS) != 2 {
		t.Fatalf("unexpected exported cookies: %+v", exportedCS)
	}
	mustNotExist(t, legacyFile)
}

func TestProtectedCookieLegacyMigrationSuccess(t *testing.T) {
	ttDir := isolateTikTokConfigDir(t)
	if err := os.MkdirAll(ttDir, 0o700); err != nil {
		t.Fatal(err)
	}
	legacyCookies := []dy.Cookie{
		{Name: "sessionid", Value: "legacy_sess_123", Domain: ".tiktok.com", Path: "/"},
		{Name: "tt_chain_token", Value: "legacy_chain_456", Domain: ".tiktok.com", Path: "/"},
	}
	pretty, err := json.MarshalIndent(legacyCookies, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	legacyFile := filepath.Join(ttDir, "cookies.json")
	legacyTmp := filepath.Join(ttDir, "cookies.json.tmp")
	if err := os.WriteFile(legacyFile, pretty, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(legacyTmp, []byte("leftover"), 0o600); err != nil {
		t.Fatal(err)
	}

	restore := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x3C})
	defer restore()

	c, err := New()
	if err != nil {
		t.Fatalf("New (migrate): %v", err)
	}
	if !c.HasSession() {
		t.Fatal("migrated client missing session")
	}
	dpapiFile := filepath.Join(ttDir, "cookies.dpapi")
	sealed, err := os.ReadFile(dpapiFile)
	if err != nil {
		t.Fatalf("missing cookies.dpapi after migration: %v", err)
	}
	if bytes.Contains(sealed, []byte("legacy_sess_123")) {
		t.Fatal("migrated cookies.dpapi contains plaintext sessionid")
	}
	mustNotExist(t, legacyFile)
	mustNotExist(t, legacyTmp)
	mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi.tmp"))

	// Idempotent restart: if an earlier crash left legacy cookies.json next to
	// a valid cookies.dpapi, the next ReloadCookies cleans up the leftover file.
	if err := os.WriteFile(legacyFile, pretty, 0o600); err != nil {
		t.Fatal(err)
	}
	c2, err := New()
	if err != nil {
		t.Fatalf("second New: %v", err)
	}
	if !c2.HasSession() {
		t.Fatal("second New missing session")
	}
	mustNotExist(t, legacyFile)
}

func TestProtectedCookieLegacyMigrationFailurePreservesLegacyFile(t *testing.T) {
	legacyBytes := []byte(`[{"name":"sessionid","value":"keep_me_safe","domain":".tiktok.com","path":"/"}]`)

	cases := []struct {
		name string
		prot *testXORProtector
	}{
		{"protect error", &testXORProtector{key: 0x22, protectErr: errors.New("dpapi unavailable")}},
		{"verify unprotect error", &testXORProtector{key: 0x22, unprotectErr: errors.New("unprotect verify boom")}},
		{"verify mismatch", &testXORProtector{key: 0x22, corruptOnUnprotect: true}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ttDir := isolateTikTokConfigDir(t)
			if err := os.MkdirAll(ttDir, 0o700); err != nil {
				t.Fatal(err)
			}
			legacyFile := filepath.Join(ttDir, "cookies.json")
			if err := os.WriteFile(legacyFile, legacyBytes, 0o600); err != nil {
				t.Fatal(err)
			}

			restore := SetDefaultCookieProtectorForTest(tc.prot)
			defer restore()

			c, err := New()
			if !errors.Is(err, ErrCookieStore) {
				t.Fatalf("New err = %v, want ErrCookieStore", err)
			}
			if c == nil || c.HasSession() {
				t.Fatalf("expected logged-out non-nil client on migration failure, got c=%v hasSession=%v", c, c != nil && c.HasSession())
			}
			gotLegacy, err := os.ReadFile(legacyFile)
			if err != nil || !bytes.Equal(gotLegacy, legacyBytes) {
				t.Fatalf("legacy cookies.json not preserved intact: err=%v data=%q", err, gotLegacy)
			}
			mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi"))
			mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi.tmp"))

			// Once protector recovers, retry succeeds and removes legacy file.
			restoreRetry := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x22})
			defer restoreRetry()
			cRetry, err := New()
			if err != nil || !cRetry.HasSession() {
				t.Fatalf("retry New failed: err=%v hasSession=%v", err, cRetry != nil && cRetry.HasSession())
			}
			mustNotExist(t, legacyFile)
		})
	}
}

func TestProtectedCookieFailureNeverFallsBackToPlaintext(t *testing.T) {
	t.Run("encrypt failure on save", func(t *testing.T) {
		ttDir := isolateTikTokConfigDir(t)
		restore := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x11, protectErr: errors.New("encrypt failed")})
		defer restore()

		c, err := New()
		if err != nil {
			t.Fatalf("New: %v", err)
		}
		err = c.SaveCookies([]dy.Cookie{{Name: "sessionid", Value: "never_plaintext", Domain: ".tiktok.com", Path: "/"}})
		if !errors.Is(err, ErrCookieStore) {
			t.Fatalf("SaveCookies err = %v, want ErrCookieStore", err)
		}
		if c.HasSession() {
			t.Fatal("failed SaveCookies should not mark session active")
		}
		mustNotExist(t, filepath.Join(ttDir, "cookies.json"))
		mustNotExist(t, filepath.Join(ttDir, "cookies.json.tmp"))
		mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi"))
		mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi.tmp"))
	})

	t.Run("tampered dpapi fails without plaintext fallback", func(t *testing.T) {
		ttDir := isolateTikTokConfigDir(t)
		if err := os.MkdirAll(ttDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(ttDir, "cookies.dpapi"), []byte("corrupted-bytes"), 0o600); err != nil {
			t.Fatal(err)
		}
		// Even if a stale cookies.json exists, tampered cookies.dpapi must error.
		if err := os.WriteFile(filepath.Join(ttDir, "cookies.json"), []byte(`[{"name":"sessionid","value":"fallback_nope"}]`), 0o600); err != nil {
			t.Fatal(err)
		}
		restore := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x11})
		defer restore()

		c, err := New()
		if !errors.Is(err, ErrCookieStore) {
			t.Fatalf("New err = %v, want ErrCookieStore", err)
		}
		if c == nil || c.HasSession() {
			t.Fatalf("expected non-nil anonymous client on tamper, got c=%v hasSession=%v", c, c != nil && c.HasSession())
		}
	})

	t.Run("read-only dir write failure", func(t *testing.T) {
		if runtime.GOOS == "windows" || os.Geteuid() == 0 {
			t.Skip("chmod read-only dir check is POSIX non-root only")
		}
		ttDir := isolateTikTokConfigDir(t)
		if err := os.MkdirAll(ttDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(ttDir, 0o500); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(ttDir, 0o700) })

		restore := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x11})
		defer restore()

		c, err := New()
		if err != nil {
			t.Fatalf("New: %v", err)
		}
		err = c.SaveCookies([]dy.Cookie{{Name: "sessionid", Value: "ro_secret", Domain: ".tiktok.com", Path: "/"}})
		if !errors.Is(err, ErrCookieStore) {
			t.Fatalf("SaveCookies err = %v, want ErrCookieStore", err)
		}
		mustNotExist(t, filepath.Join(ttDir, "cookies.json"))
		mustNotExist(t, filepath.Join(ttDir, "cookies.dpapi.tmp"))
	})
}

func TestProtectedCookieLogoutClearsAllArtifacts(t *testing.T) {
	ttDir := isolateTikTokConfigDir(t)
	restore := SetDefaultCookieProtectorForTest(&testXORProtector{key: 0x77})
	defer restore()

	c, err := New()
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	if err := c.SaveCookies([]dy.Cookie{{Name: "sessionid", Value: "logout_sess", Domain: ".tiktok.com", Path: "/"}}); err != nil {
		t.Fatalf("SaveCookies: %v", err)
	}
	// Plant every possible stray artifact file.
	for _, name := range []string{"cookies.dpapi.tmp", "cookies.json", "cookies.json.tmp"} {
		if err := os.WriteFile(filepath.Join(ttDir, name), []byte("stray"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	if err := c.Logout(); err != nil {
		t.Fatalf("Logout: %v", err)
	}
	if c.HasSession() || c.cookies().cookie != "" {
		t.Fatalf("in-memory session not cleared after Logout: %+v", c.cookies())
	}
	for _, name := range []string{"cookies.dpapi", "cookies.dpapi.tmp", "cookies.json", "cookies.json.tmp"} {
		mustNotExist(t, filepath.Join(ttDir, name))
	}

	c2, err := New()
	if err != nil {
		t.Fatalf("restart New after Logout: %v", err)
	}
	if c2.HasSession() {
		t.Fatal("restarted client still has session after Logout")
	}
}
