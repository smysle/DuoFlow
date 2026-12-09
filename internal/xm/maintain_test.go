package xm_test

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"douyin/internal/xm"
)

// maintainServer scripts the two endpoints the daily upkeep touches:
// quota config queries and listen-time reward claims.
type maintainServer struct {
	mu          sync.Mutex
	balance     int
	claimMode   string // "", "reject", "boom"
	claimCount  int
	configCount int
}

func (m *maintainServer) handler(t *testing.T) http.HandlerFunc {
	t.Helper()
	return func(w http.ResponseWriter, r *http.Request) {
		m.mu.Lock()
		defer m.mu.Unlock()
		switch {
		case r.URL.Path == "/revision/user/basic":
			_, _ = io.WriteString(w, `{"ret":200,"data":{"uid":112233,"nickName":"巡检用户"}}`)
		case r.URL.Path == "/lite-mobile/audi/func/v1/config":
			m.configCount++
			data := map[string]string{
				"newDevice":               encryptQuotaField(t, "false", time.Now()),
				"availableListenDuration": encryptQuotaField(t, strconv.Itoa(m.balance), time.Now()),
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ret": 0, "data": data})
		case r.Method == http.MethodPost && strings.HasPrefix(r.URL.Path, "/lite-earn/ting/welfare/rewardDuration/ts-"):
			m.claimCount++
			switch m.claimMode {
			case "reject":
				// Hard refusal: the server answers the envelope but declines the claim.
				_ = json.NewEncoder(w).Encode(map[string]any{"ret": 0, "data": map[string]any{"success": false}})
			case "boom":
				w.WriteHeader(http.StatusInternalServerError)
			default:
				m.balance += 600
				_ = json.NewEncoder(w).Encode(map[string]any{"ret": 0, "data": map[string]any{"success": true, "increaseDuration": 600}})
			}
		default:
			http.NotFound(w, r)
		}
	}
}

func newMaintainClient(t *testing.T, srv *httptest.Server, dir string) xm.Service {
	t.Helper()
	c := xm.New(xm.Config{
		ProfileDir: dir,
		Client:     srv.Client(),
		BaseURLs:   allHostsMap(srv.URL),
	})
	if _, err := c.ImportCookie(t.Context(), "1&_token=112233&mtok"); err != nil {
		t.Fatal(err)
	}
	return c
}

func TestMaintainTopsUpOncePerDayAndSkipsAfter(t *testing.T) {
	m := &maintainServer{balance: 100}
	srv := httptest.NewServer(m.handler(t))
	defer srv.Close()
	dir := t.TempDir()
	c := newMaintainClient(t, srv, dir)

	rep, err := c.Maintain(t.Context())
	if err != nil {
		t.Fatalf("Maintain: %v", err)
	}
	if rep.Skipped {
		t.Fatal("first Maintain of the day was skipped")
	}
	if !rep.ToppedUp || rep.BalanceAfter < 120 {
		t.Fatalf("rep = %+v, want topped-up balance", rep)
	}
	if m.claimCount == 0 {
		t.Fatal("no reward claim happened for a low balance")
	}

	// Second pass on the same day must skip without any network traffic.
	claimsBefore, configsBefore := m.claimCount, m.configCount
	rep, err = c.Maintain(t.Context())
	if err != nil {
		t.Fatalf("second Maintain: %v", err)
	}
	if !rep.Skipped {
		t.Fatal("second Maintain of the same day not skipped")
	}
	if m.claimCount != claimsBefore || m.configCount != configsBefore {
		t.Fatalf("skipped pass still hit the network: claims %d->%d configs %d->%d",
			claimsBefore, m.claimCount, configsBefore, m.configCount)
	}

	// A fresh client on the same profile dir must honor the marker too.
	c2 := newMaintainClient(t, srv, dir)
	if c2.MaintainDue() {
		t.Fatal("MaintainDue true across a client restart on the same day")
	}
}

func TestMaintainRewardRejectionMarksTheDay(t *testing.T) {
	m := &maintainServer{balance: 100, claimMode: "reject"}
	srv := httptest.NewServer(m.handler(t))
	defer srv.Close()
	dir := t.TempDir()
	c := newMaintainClient(t, srv, dir)

	_, err := c.Maintain(t.Context())
	if !errors.Is(err, xm.ErrRewardRejected) {
		t.Fatalf("Maintain err = %v, want ErrRewardRejected", err)
	}
	if c.MaintainDue() {
		t.Fatal("MaintainDue true after a hard rejection, want the day marked")
	}
	if _, statErr := os.Stat(filepath.Join(dir, "ximalaya-maintain.json")); statErr != nil {
		t.Fatalf("maintain marker missing after hard rejection: %v", statErr)
	}

	// The rejection marker must survive a client restart as well.
	c2 := newMaintainClient(t, srv, dir)
	if c2.MaintainDue() {
		t.Fatal("rejection marker lost across client restart")
	}
}

func TestMaintainTransientFailureRetriesNextTime(t *testing.T) {
	m := &maintainServer{balance: 100, claimMode: "boom"}
	srv := httptest.NewServer(m.handler(t))
	defer srv.Close()
	dir := t.TempDir()
	c := newMaintainClient(t, srv, dir)

	_, err := c.Maintain(t.Context())
	if err == nil {
		t.Fatal("Maintain with a 500ing reward endpoint returned nil error")
	}
	if errors.Is(err, xm.ErrRewardRejected) {
		t.Fatal("HTTP 500 mapped to ErrRewardRejected, want a transient error")
	}
	if !c.MaintainDue() {
		t.Fatal("MaintainDue false after transient failure, want retry owed")
	}
	if _, statErr := os.Stat(filepath.Join(dir, "ximalaya-maintain.json")); statErr == nil {
		t.Fatal("maintain marker written despite transient failure")
	}

	// Once the server recovers, the very next pass must succeed.
	m.mu.Lock()
	m.claimMode = ""
	m.mu.Unlock()
	rep, err := c.Maintain(t.Context())
	if err != nil {
		t.Fatalf("Maintain after recovery: %v", err)
	}
	if !rep.ToppedUp {
		t.Fatalf("rep = %+v, want topped-up after recovery", rep)
	}
}

func TestMaintainSkipsWhenBalanceAlreadyHigh(t *testing.T) {
	m := &maintainServer{balance: 7200}
	srv := httptest.NewServer(m.handler(t))
	defer srv.Close()
	dir := t.TempDir()
	c := newMaintainClient(t, srv, dir)

	rep, err := c.Maintain(t.Context())
	if err != nil {
		t.Fatalf("Maintain: %v", err)
	}
	if rep.Skipped {
		t.Fatal("first pass skipped even though the day was unmarked")
	}
	if m.claimCount != 0 {
		t.Fatalf("claims fired for a healthy balance: %d", m.claimCount)
	}
	if c.MaintainDue() {
		t.Fatal("healthy-balance pass did not mark the day")
	}
}
